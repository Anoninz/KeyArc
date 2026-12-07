//! Socket owners run on their own workers. They accept one TLS ALPN and
//! exchange bounded frames with the session coordinator.

use crate::{
    identity::{Fingerprint, Identity, Peer, certificate_id},
    tls::{self, Channel},
    wire::{self, Frame, FrameReader, Message, Sequence},
};
use mio::{Events, Interest, Poll, Token, Waker, net::TcpStream};
use rustls::{
    AlertDescription, Connection, Error as TlsError, pki_types::UnixTime, server::Acceptor,
};
use std::{
    collections::BTreeMap,
    io::{self, Write},
    net::{SocketAddr, TcpStream as StdStream},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc::{Receiver, SyncSender, TryRecvError, sync_channel},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};
use uuid::Uuid;

const SOCKET: Token = Token(0);
const SIGNAL: Token = Token(1);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(2);
const TLS_TIMEOUT: Duration = Duration::from_secs(3);
const PARTIAL_TIMEOUT: Duration = Duration::from_secs(2);
const IO_TICK: Duration = Duration::from_millis(25);
const SEND_LIMIT: usize = 264;
const RECEIVE_LIMIT: usize = 256;
const TLS_BUFFER_LIMIT: usize = 16 * 1024;

pub(super) enum Open {
    Accept(StdStream),
    Dial {
        channel: Channel,
        expected: Option<Uuid>,
    },
}

pub(super) struct Authenticated {
    pub channel: Channel,
    pub id: Uuid,
    pub pin: Fingerprint,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Failure {
    Io,
    Timeout,
    Auth,
    PinChanged,
    Protocol,
    Overload,
    Stopped,
}

pub(super) enum Event {
    Authenticated(Authenticated),
    Frame(Frame),
    Closed(Failure),
}

struct Outgoing {
    epoch: u32,
    message: Message,
    queued: Instant,
}

pub(super) struct Link {
    pub address: SocketAddr,
    pub events: Receiver<Event>,
    tx: SyncSender<Outgoing>,
    stop: Arc<AtomicBool>,
    waker: Arc<Waker>,
    worker: Option<JoinHandle<()>>,
}

impl Link {
    pub fn start(
        address: SocketAddr,
        open: Open,
        identity: Arc<Identity>,
        pins: Arc<BTreeMap<Uuid, Peer>>,
    ) -> io::Result<Self> {
        let poll = Poll::new()?;
        let waker = Arc::new(Waker::new(poll.registry(), SIGNAL)?);
        let stop = Arc::new(AtomicBool::new(false));
        let (tx, outbound) = sync_channel(SEND_LIMIT);
        let (inbound, events) = sync_channel(RECEIVE_LIMIT);
        let worker_stop = Arc::clone(&stop);
        let worker = thread::Builder::new()
            .name("keyarc-tls".into())
            .spawn(move || {
                let mut worker = Worker {
                    poll,
                    ready: Events::with_capacity(8),
                    stop: worker_stop,
                    inbound,
                    outbound,
                };
                let result = worker.run(address, open, &identity, pins);
                // A disconnected or saturated coordinator observes the closed channel.
                let _ = worker
                    .inbound
                    .try_send(Event::Closed(result.err().unwrap_or(Failure::Stopped)));
            })?;
        Ok(Self {
            address,
            events,
            tx,
            stop,
            waker,
            worker: Some(worker),
        })
    }

    pub fn send(&self, epoch: u32, message: Message) -> Result<(), Failure> {
        self.tx
            .try_send(Outgoing {
                epoch,
                message,
                queued: Instant::now(),
            })
            .map_err(|_| Failure::Overload)?;
        self.waker.wake().map_err(|_| Failure::Io)
    }

    pub fn await_peer_close(&self, maximum: Duration) {
        let deadline = Instant::now() + maximum;
        while let Some(remaining) = deadline.checked_duration_since(Instant::now()) {
            match self.events.recv_timeout(remaining) {
                Ok(Event::Closed(_)) | Err(_) => break,
                Ok(_) => {}
            }
        }
    }

    pub fn cancel(&self) {
        self.stop.store(true, Ordering::Release);
        let _ = self.waker.wake();
    }
}

impl Drop for Link {
    fn drop(&mut self) {
        self.cancel();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

struct Worker {
    poll: Poll,
    ready: Events,
    stop: Arc<AtomicBool>,
    inbound: SyncSender<Event>,
    outbound: Receiver<Outgoing>,
}

impl Worker {
    fn run(
        &mut self,
        address: SocketAddr,
        open: Open,
        identity: &Identity,
        pins: Arc<BTreeMap<Uuid, Peer>>,
    ) -> Result<(), Failure> {
        let (mut socket, mut tls, channel, tls_deadline) = match open {
            Open::Accept(socket) => {
                socket.set_nonblocking(true).map_err(|_| Failure::Io)?;
                let mut socket = TcpStream::from_std(socket);
                self.register(&mut socket)?;
                let tls_deadline = Instant::now() + TLS_TIMEOUT;
                let (tls, channel) = self.accept(&mut socket, identity, pins, tls_deadline)?;
                (socket, Connection::Server(tls), channel, tls_deadline)
            }
            Open::Dial { channel, expected } => {
                let mut socket = TcpStream::connect(address).map_err(|_| Failure::Io)?;
                self.register(&mut socket)?;
                let deadline = Instant::now() + CONNECT_TIMEOUT;
                while socket.peer_addr().is_err() {
                    self.wait(deadline)?;
                    if socket.take_error().map_err(|_| Failure::Io)?.is_some() {
                        return Err(Failure::Io);
                    }
                }
                let tls = tls::client(identity, pins, channel, expected).map_err(tls_failure)?;
                (
                    socket,
                    Connection::Client(tls),
                    channel,
                    Instant::now() + TLS_TIMEOUT,
                )
            }
        };
        socket.set_nodelay(true).map_err(|_| Failure::Io)?;
        let _ = socket2::SockRef::from(&socket).set_keepalive(true);
        tls.set_buffer_limit(Some(TLS_BUFFER_LIMIT));
        while tls.is_handshaking() {
            self.wait(tls_deadline)?;
            self.reregister(&mut socket, tls.wants_write())?;
            tls_write(&mut tls, &mut socket)?;
            if tls_read(&mut tls, &mut socket)? {
                return Err(Failure::Io);
            }
            tls_write(&mut tls, &mut socket)?;
            self.reregister(&mut socket, tls.wants_write())?;
        }
        let leaf = tls
            .peer_certificates()
            .and_then(|certs| certs.first())
            .ok_or(Failure::Auth)?;
        if tls.alpn_protocol() != Some(channel.alpn()) {
            return Err(Failure::Protocol);
        }
        let id = certificate_id(leaf, UnixTime::now()).map_err(|_| Failure::Auth)?;
        let pin = Fingerprint::of(leaf);
        self.report(Event::Authenticated(Authenticated { channel, id, pin }))?;
        self.exchange(&mut socket, &mut tls)
    }

    fn accept(
        &mut self,
        socket: &mut TcpStream,
        identity: &Identity,
        pins: Arc<BTreeMap<Uuid, Peer>>,
        deadline: Instant,
    ) -> Result<(rustls::ServerConnection, Channel), Failure> {
        self.reregister(socket, false)?;
        let mut acceptor = Acceptor::default();
        loop {
            self.wait(deadline)?;
            let mut reader = &mut *socket;
            match acceptor.read_tls(&mut reader) {
                Ok(0) => return Err(Failure::Io),
                Ok(_) => {}
                Err(error)
                    if matches!(
                        error.kind(),
                        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
                    ) =>
                {
                    continue;
                }
                Err(_) => return Err(Failure::Io),
            }
            match acceptor.accept() {
                Ok(Some(accepted)) => {
                    let protocols = accepted.client_hello().alpn().ok_or(Failure::Protocol)?;
                    let channel = Channel::from_offer(protocols).map_err(tls_failure)?;
                    let config = tls::server(identity, pins, channel).map_err(tls_failure)?;
                    return match accepted.into_connection(config) {
                        Ok(connection) => Ok((connection, channel)),
                        Err((error, mut alert)) => {
                            let _ = alert.write(socket);
                            Err(tls_failure(error))
                        }
                    };
                }
                Ok(None) => {}
                Err((error, mut alert)) => {
                    let _ = alert.write(socket);
                    return Err(tls_failure(error));
                }
            }
        }
    }

    fn exchange(&mut self, socket: &mut TcpStream, tls: &mut Connection) -> Result<(), Failure> {
        let mut buffer = FrameReader::default();
        let mut sequence = Sequence::default();
        let mut partial_since: Option<Instant> = None;
        let mut stalled_since: Option<Instant> = None;
        let mut pending: Option<(Vec<u8>, usize)> = None;
        loop {
            if self.stop.load(Ordering::Acquire) {
                return Err(Failure::Stopped);
            }
            let now = Instant::now();
            if partial_since.is_some_and(|since| now.duration_since(since) > PARTIAL_TIMEOUT) {
                return Err(Failure::Timeout);
            }
            let eof = tls_read(tls, socket)?;
            let mut batch = 0;
            for _ in 0..32 {
                match buffer.read(&mut tls.reader(), wire::MAX_FRAME as u16) {
                    Ok(Some(frame)) => {
                        partial_since = None;
                        self.report(Event::Frame(frame))?;
                        batch += 1;
                    }
                    Ok(None) => break,
                    Err(error) if error.kind() == io::ErrorKind::UnexpectedEof => {
                        return Err(Failure::Io);
                    }
                    Err(_) => return Err(Failure::Protocol),
                }
            }
            if eof && batch < 32 {
                return Err(Failure::Io);
            }
            if buffer.partial() {
                partial_since.get_or_insert(now);
            }
            let mut wrote = tls_write(tls, socket)?;
            for _ in 0..32 {
                // Keep at most one frame outside the bounded channel and do not
                // queue newer plaintext behind a blocked TLS/OS write.
                if tls.wants_write() {
                    break;
                }
                if pending.is_none() {
                    let outgoing = match self.outbound.try_recv() {
                        Ok(outgoing) => outgoing,
                        Err(TryRecvError::Empty) => break,
                        Err(TryRecvError::Disconnected) => return Err(Failure::Stopped),
                    };
                    let age = outgoing.queued.elapsed();
                    if age > crate::input::RELIABLE_MAX_AGE {
                        return Err(Failure::Overload);
                    }
                    pending = Some((
                        sequence
                            .next_frame(outgoing.epoch, outgoing.message)
                            .map_err(|_| Failure::Protocol)?,
                        0,
                    ));
                }
                if let Some((bytes, offset)) = &mut pending {
                    let count = tls
                        .writer()
                        .write(&bytes[*offset..])
                        .map_err(|_| Failure::Io)?;
                    if count == 0 {
                        break;
                    }
                    *offset += count;
                    if *offset == bytes.len() {
                        pending = None;
                    }
                    wrote += tls_write(tls, socket)?;
                }
            }
            let waiting = tls.wants_write() || pending.is_some();
            if waiting {
                if wrote > 0 {
                    stalled_since = Some(now);
                }
                let since = stalled_since.get_or_insert(now);
                if now.duration_since(*since) > crate::input::WRITE_STALL {
                    return Err(Failure::Overload);
                }
            } else {
                stalled_since = None;
            }
            self.reregister(socket, waiting)?;
            if batch == 32 {
                continue;
            }
            self.wait_until(Some(IO_TICK))?;
        }
    }

    fn register(&mut self, socket: &mut TcpStream) -> Result<(), Failure> {
        self.poll
            .registry()
            .register(socket, SOCKET, Interest::READABLE | Interest::WRITABLE)
            .map_err(|_| Failure::Io)
    }

    fn reregister(&mut self, socket: &mut TcpStream, write: bool) -> Result<(), Failure> {
        let interest = if write {
            Interest::READABLE | Interest::WRITABLE
        } else {
            Interest::READABLE
        };
        self.poll
            .registry()
            .reregister(socket, SOCKET, interest)
            .map_err(|_| Failure::Io)
    }

    fn wait(&mut self, deadline: Instant) -> Result<(), Failure> {
        let remaining = deadline
            .checked_duration_since(Instant::now())
            .ok_or(Failure::Timeout)?;
        self.wait_until(Some(remaining.min(IO_TICK)))
    }

    fn wait_until(&mut self, timeout: Option<Duration>) -> Result<(), Failure> {
        if self.stop.load(Ordering::Acquire) {
            return Err(Failure::Stopped);
        }
        match self.poll.poll(&mut self.ready, timeout) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == io::ErrorKind::Interrupted => Ok(()),
            Err(_) => Err(Failure::Io),
        }
    }

    fn report(&self, event: Event) -> Result<(), Failure> {
        self.inbound.try_send(event).map_err(|_| Failure::Overload)
    }
}

fn tls_read(tls: &mut Connection, socket: &mut TcpStream) -> Result<bool, Failure> {
    for _ in 0..8 {
        if !tls.wants_read() {
            break;
        }
        match tls.read_tls(socket) {
            Ok(0) => return Ok(true),
            Ok(_) => {
                if let Err(error) = tls.process_new_packets() {
                    let _ = tls.write_tls(socket);
                    return Err(tls_failure(error));
                }
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return Err(Failure::Io),
        }
    }
    Ok(false)
}

fn tls_write(tls: &mut Connection, socket: &mut TcpStream) -> Result<usize, Failure> {
    let mut total = 0;
    for _ in 0..8 {
        if !tls.wants_write() {
            break;
        }
        match tls.write_tls(socket) {
            Ok(0) => break,
            Ok(n) => total += n,
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return Err(Failure::Io),
        }
    }
    Ok(total)
}

fn tls_failure(error: TlsError) -> Failure {
    match error {
        TlsError::InvalidCertificate(rustls::CertificateError::Other(error))
            if error.0.is::<tls::PinMismatch>() =>
        {
            Failure::PinChanged
        }
        TlsError::InvalidCertificate(_)
        | TlsError::NoCertificatesPresented
        | TlsError::AlertReceived(
            AlertDescription::BadCertificate
            | AlertDescription::CertificateRequired
            | AlertDescription::UnknownCA
            | AlertDescription::CertificateUnknown,
        ) => Failure::Auth,
        _ => Failure::Protocol,
    }
}
