//! Coordinator for one trusted peer and bounded provisional connections.
//! The host drives this module on a background thread. It owns platform actions
//! and deadlines; socket/TLS workers never call the platform.

mod lease;
mod transport;

pub use transport::Failure;

use crate::{
    config::Config,
    discovery::{Candidate, Candidates, Discovery, Endpoint},
    identity::{Fingerprint, Identity, Peer, TrustStore, random_bytes, random_id},
    tls::Channel,
    wire::{self, Frame, Hello, Input, Message, Negotiated, PairResult, Reason, Sequence},
};
use lease::{Debt, Lease};
use serde::Serialize;
use std::{
    collections::{BTreeMap, VecDeque},
    io,
    net::{Ipv6Addr, SocketAddr, TcpListener},
    path::PathBuf,
    sync::{
        Arc,
        mpsc::{Receiver, TryRecvError, sync_channel},
    },
    thread,
    time::{Duration, Instant},
};
use transport::{Authenticated, Event as TransportEvent, Link, Open};
use uuid::Uuid;

const HELLO_TIMEOUT: Duration = Duration::from_secs(2);
const PAIR_TIMEOUT: Duration = Duration::from_secs(60);
const MAX_ONLINE: usize = 8;
const MAX_PROVISIONAL: usize = 4;
const MAX_LINKS: usize = MAX_ONLINE + MAX_PROVISIONAL;
const RATE_LIMIT: Duration = Duration::from_secs(2);
const PING_EVERY: Duration = Duration::from_secs(1);
const PONG_DEADLINE: Duration = Duration::from_secs(3);
const BACKOFF_RESET: Duration = Duration::from_secs(10);
const MAX_EVENTS: usize = 256;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionState {
    Offline,
    Dialing,
    Tls,
    Pairing,
    Ready,
    Backoff,
    Suspended,
    Blocked,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "mode")]
pub enum InputMode {
    Local,
    Transitioning { peer: Uuid, epoch: u32 },
    Remote { peer: Uuid, epoch: u32 },
    Receiving { peer: Uuid, epoch: u32 },
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(C)]
pub struct Ticket {
    pub generation: u64,
    pub action_id: u64,
    pub epoch: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PlatformAction {
    PrepareReceiver {
        edge: u8,
        position: u16,
        screen_gen: u32,
    },
    AcquireCapture,
    AcquireAdjacent {
        peer: Uuid,
    },
    ReceiveEdges(Vec<crate::topology::EdgeBand>),
    RestoreDisplay(crate::topology::Destination),
    RestoreCapture {
        position: Option<u16>,
    },
    Inject(Input),
    Release(Input),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PlatformResult {
    pub ticket: Ticket,
    pub ok: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Outcome {
    Ok,
    Busy,
    Invalid,
    Offline,
    Unauthorized,
    PinChanged,
    TimedOut,
    Storage,
    Platform,
    Cancelled,
    Transport,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PairPrompt {
    pub id: Uuid,
    pub peer_id: Uuid,
    pub address: SocketAddr,
    pub peer_name: String,
    pub local_fingerprint: String,
    pub peer_fingerprint: String,
    pub direction: &'static str,
    pub incoming: bool,
}

#[derive(Debug)]
pub enum Event {
    Platform {
        ticket: Ticket,
        action: PlatformAction,
    },
    PairPrompt(PairPrompt),
    PairClosed(Uuid),
    Complete {
        request: u64,
        outcome: Outcome,
    },
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Snapshot {
    pub state: SessionState,
    #[serde(flatten)]
    pub input: InputMode,
    pub generation: u64,
    pub peer_ready: bool,
    pub peer_id: Option<Uuid>,
    pub local_ready: bool,
    pub screen_generation: u32,
    pub local_screen: Option<wire::ScreenInfo>,
    pub peer_screen: Option<wire::ScreenInfo>,
    pub release_pending: bool,
    pub remote_release: &'static str,
    pub enabled: bool,
    pub trust_error: bool,
    pub discovery_error: bool,
    pub listening: Option<SocketAddr>,
    pub rtt_ms: Option<u64>,
    pub devices: BTreeMap<Uuid, DeviceState>,
    pub edge_peer_id: Option<Uuid>,
    pub handoff_target: Option<Uuid>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceState {
    pub platform: Option<&'static str>,
    pub session: SessionState,
    pub peer_ready: bool,
    pub rtt_ms: Option<u64>,
    pub peer_screen: Option<wire::ScreenInfo>,
    pub active: bool,
}

pub enum Command {
    Connect {
        peer: Uuid,
        endpoint: Option<Endpoint>,
    },
    Pair {
        endpoint: Endpoint,
        expected: Option<Uuid>,
    },
    Approve {
        id: Uuid,
        allow: bool,
    },
    SetDeviceEnabled {
        peer: Uuid,
        enabled: bool,
    },
    Forget(Uuid),
    Switch {
        target: Uuid,
        edge: u8,
        position: u16,
    },
    Return,
    Cancel(u64),
    SetEnabled(bool),
    SaveSettings {
        revision: u64,
        patch: crate::config::SettingsPatch,
    },
    NetworkChanged,
    SaveLayout {
        config_revision: u64,
        topology: crate::topology::Topology,
    },
    Suspend,
    Resume,
}

#[derive(Clone)]
enum Intent {
    Trust {
        peer: Uuid,
    },
    Pair {
        id: Uuid,
        expected: Option<Uuid>,
        request: u64,
        retry_pin: Option<Fingerprint>,
    },
}

impl Intent {
    fn channel(&self) -> Channel {
        match self {
            Self::Trust { .. } => Channel::Session,
            Self::Pair { .. } => Channel::Pair,
        }
    }

    fn expected(&self) -> Option<Uuid> {
        match self {
            Self::Trust { peer } => Some(*peer),
            Self::Pair { expected, .. } => *expected,
        }
    }
}

struct Reconnect {
    explicit: Option<Endpoint>,
    sequence: usize,
    last_good: Option<SocketAddr>,
    address_hint: Option<SocketAddr>,
    next: Instant,
    backoff: Backoff,
    blocked: bool,
}

impl Reconnect {
    fn new(explicit: Option<Endpoint>, now: Instant) -> Self {
        Self {
            explicit,
            sequence: 0,
            last_good: None,
            address_hint: None,
            next: now,
            backoff: Backoff::default(),
            blocked: false,
        }
    }
}

#[derive(Default)]
struct Backoff(u32);

impl Backoff {
    fn advance(&mut self, variation: f64) -> Duration {
        let seconds = (0.5 * 2.0_f64.powi(self.0.min(6) as i32)).min(30.0);
        self.0 = self.0.saturating_add(1);
        Duration::from_secs_f64((seconds * (1.0 + variation.clamp(-0.2, 0.2))).min(30.0))
    }
}

#[derive(Clone, Copy)]
struct RemoteReady {
    available: bool,
    screen_gen: u32,
}

struct PairPending {
    link: u64,
    id: Uuid,
    prompt: PairPrompt,
    pin: Fingerprint,
    directions: (bool, bool),
    deadline: Instant,
}

struct PairRetry {
    intent: Intent,
    address: SocketAddr,
    at: Instant,
}

struct Resolving {
    intent: Intent,
    destination: Receiver<io::Result<Vec<SocketAddr>>>,
    deadline: Instant,
    cancelled: bool,
}

struct Connection {
    id: u64,
    transport: Link,
    intent: Option<Intent>,
    auth: Option<Authenticated>,
    invalidated: Vec<Uuid>,
    local_hello: Hello,
    remote_hello: Option<Hello>,
    negotiated: Option<Negotiated>,
    sequence: Sequence,
    ready: Option<RemoteReady>,
    peer_screen: Option<wire::ScreenInfo>,
    granted_epoch: Option<(u32, Instant)>,
    max_epoch: u32,
    heartbeat: Heartbeat,
    deadline: Instant,
    ready_since: Option<Instant>,
    superseded: bool,
    pair_replied: bool,
    awaiting_release: Option<(u32, Instant)>,
    closing_since: Option<Instant>,
}

impl Connection {
    fn matches_peer(&self, peer: Uuid) -> bool {
        !self.superseded
            && (self.peer() == Some(peer)
                || matches!(self.intent, Some(Intent::Trust { peer: expected }) if expected == peer))
    }

    fn channel(&self) -> Option<Channel> {
        self.auth.as_ref().map(|auth| auth.channel)
    }
    fn peer(&self) -> Option<Uuid> {
        self.auth.as_ref().map(|auth| auth.id)
    }

    fn dialer(&self) -> bool {
        self.intent.is_some()
    }
    fn supports(&self, capability: u64) -> bool {
        self.negotiated
            .is_some_and(|negotiated| negotiated.shared & capability != 0)
    }

    fn send(&self, epoch: u32, message: Message) -> Result<(), Failure> {
        let message = match message {
            Message::Input(Input::MouseWheel { x, y }) if !self.supports(wire::MOUSE_WHEEL) => {
                Message::Input(Input::Wheel { x, y })
            }
            message => message,
        };
        self.transport.send(epoch, message)
    }
}

struct Heartbeat {
    next: Instant,
    last_reply: Instant,
    challenge: u64,
    outstanding: VecDeque<(u64, Instant)>,
    rtt: Option<Duration>,
}

impl Heartbeat {
    fn new(now: Instant, seed: u64) -> Self {
        Self {
            next: now,
            last_reply: now,
            challenge: seed,
            outstanding: VecDeque::with_capacity(4),
            rtt: None,
        }
    }

    fn send(&mut self, now: Instant) -> Result<Option<Message>, Failure> {
        if now.duration_since(self.last_reply) >= PONG_DEADLINE {
            return Err(Failure::Timeout);
        }
        if now < self.next {
            return Ok(None);
        }
        self.challenge = self.challenge.wrapping_add(1);
        self.next = now + PING_EVERY;
        if self.outstanding.len() == 4 {
            self.outstanding.pop_front();
        }
        self.outstanding.push_back((self.challenge, now));
        Ok(Some(Message::Ping(self.challenge)))
    }

    fn received(&mut self, value: u64, now: Instant) {
        if let Some(index) = self
            .outstanding
            .iter()
            .position(|(token, _)| *token == value)
        {
            let (_, sent) = self.outstanding[index];
            self.outstanding.drain(..=index);
            self.last_reply = now;
            self.rtt = Some(now.duration_since(sent));
        }
    }
}

pub struct Engine {
    config: Config,
    config_path: Option<PathBuf>,
    trust: TrustStore,
    identity: Arc<Identity>,
    pins: Arc<BTreeMap<Uuid, Peer>>,
    trust_error: bool,
    discovery_error: bool,
    bind: SocketAddr,
    listener: Option<TcpListener>,
    discovery: Option<Discovery>,
    candidates: Candidates,
    links: Vec<Connection>,
    rate_limit: BTreeMap<std::net::IpAddr, (Instant, u8)>,
    pair_cooldown: BTreeMap<std::net::IpAddr, Instant>,
    pending_pair: Option<PairPending>,
    resolving: BTreeMap<Option<Uuid>, Resolving>,
    pair_retry: Option<PairRetry>,
    reconnect: BTreeMap<Uuid, Reconnect>,
    next_path_retry: Instant,
    suspended: bool,
    lease: Option<Lease>,
    epoch_request: Option<lease::EpochRequest>,
    handoff: Option<lease::Handoff>,
    debt: Option<Debt>,
    restoring: Option<Ticket>,
    restore_position: Option<u16>,
    restore_destination: Option<crate::topology::Destination>,
    displays: std::collections::BTreeSet<String>,
    primary_display: Option<String>,
    remote_release: Option<(u64, u32, bool)>,
    restore_retry: Option<Instant>,
    return_waiters: Vec<(u64, Instant)>,
    local_ready: bool,
    local_control: bool,
    screen_gen: u32,
    local_screen: Option<wire::ScreenInfo>,
    extensions: u64,
    next_id: u64,
    events: VecDeque<Event>,
    safety_events: VecDeque<Event>,
}

impl Engine {
    /// A configured port of zero is invalid. Passing a loopback *bind address*
    /// with port zero is supported for isolated tests.
    pub fn new(
        config: Config,
        identity: impl Into<Arc<Identity>>,
        trust: TrustStore,
        config_path: Option<PathBuf>,
        bind: Option<SocketAddr>,
    ) -> io::Result<Self> {
        config.validate()?;
        let bind = bind
            .unwrap_or_else(|| SocketAddr::new(Ipv6Addr::UNSPECIFIED.into(), config.listen_port));
        let pins = trust.load();
        let trust_error = pins.is_err();
        let mut engine = Self {
            config,
            config_path,
            trust,
            identity: identity.into(),
            pins: Arc::new(pins.unwrap_or_default()),
            trust_error,
            discovery_error: false,
            bind,
            listener: None,
            discovery: None,
            candidates: Candidates::default(),
            links: Vec::with_capacity(MAX_LINKS),
            rate_limit: BTreeMap::new(),
            pair_cooldown: BTreeMap::new(),
            pending_pair: None,
            resolving: BTreeMap::new(),
            pair_retry: None,
            reconnect: BTreeMap::new(),
            next_path_retry: Instant::now(),
            suspended: false,
            lease: None,
            epoch_request: None,
            handoff: None,
            debt: None,
            restoring: None,
            restore_position: None,
            restore_destination: None,
            displays: Default::default(),
            primary_display: None,
            remote_release: None,
            restore_retry: None,
            return_waiters: Vec::new(),
            local_ready: false,
            local_control: false,
            screen_gen: 0,
            local_screen: None,
            extensions: wire::NON_DIALER_EPOCH
                | wire::SCREEN_INFO
                | wire::SCREEN_NAME
                | wire::EDGE_REPORT
                | wire::RECEIVER_LEAVE
                | wire::MOUSE_WHEEL,
            next_id: (u64::from_le_bytes(random_bytes()?) & (u64::MAX >> 4)) + 1,
            events: VecDeque::new(),
            safety_events: VecDeque::new(),
        };
        if engine.config.enabled {
            engine.open_listener()?;
        }
        engine.select_configured_peer(Instant::now());
        Ok(engine)
    }

    pub fn listening(&self) -> Option<SocketAddr> {
        self.listener
            .as_ref()
            .and_then(|listener| listener.local_addr().ok())
    }

    pub fn snapshot(&self) -> Snapshot {
        let connection = self
            .lease
            .as_ref()
            .and_then(|lease| {
                self.links
                    .iter()
                    .find(|link| link.id == lease.conn && link.ready_since.is_some())
            })
            .or_else(|| {
                self.links
                    .iter()
                    .filter(|link| link.ready_since.is_some())
                    .min_by_key(|link| link.peer())
            });
        let provisional = self
            .links
            .iter()
            .any(|conn| conn.channel() == Some(Channel::Pair))
            || self
                .links
                .iter()
                .any(|conn| matches!(&conn.intent, Some(Intent::Pair { .. })));
        let state = if self.suspended {
            SessionState::Suspended
        } else if !self.config.enabled {
            SessionState::Offline
        } else if connection.is_some() {
            SessionState::Ready
        } else if self.trust_error
            || self
                .reconnect
                .iter()
                .any(|(id, target)| self.can_dial(id) && target.blocked)
        {
            SessionState::Blocked
        } else if provisional {
            SessionState::Pairing
        } else if !self.links.is_empty() {
            SessionState::Tls
        } else if self.resolving.values().any(|r| !r.cancelled) {
            SessionState::Dialing
        } else if self.reconnect.keys().any(|id| self.can_dial(id)) {
            SessionState::Backoff
        } else {
            SessionState::Offline
        };
        Snapshot {
            state,
            input: self.input_mode(),
            generation: self.input_generation(),
            peer_ready: connection
                .filter(|conn| self.capture_allowed(conn))
                .and_then(|conn| conn.ready)
                .is_some_and(|ready| ready.available),
            peer_id: connection.and_then(Connection::peer),
            local_ready: self.local_ready,
            screen_generation: self.screen_gen,
            local_screen: self.local_screen,
            peer_screen: connection.and_then(|link| link.peer_screen),
            release_pending: self.release_pending(),
            remote_release: match self.remote_release {
                None => "n/a",
                Some((_, _, true)) => "confirmed",
                Some((_, _, false)) => "pending",
            },
            trust_error: self.trust_error,
            discovery_error: self.discovery_error,
            enabled: self.config.enabled,
            listening: self.listening(),
            rtt_ms: connection
                .and_then(|conn| conn.heartbeat.rtt)
                .map(|rtt| rtt.as_millis() as u64),
            devices: self.device_states(),
            edge_peer_id: self.edge_peer(),
            handoff_target: self.handoff_target(),
        }
    }

    pub fn input_mode(&self) -> InputMode {
        self.lease.as_ref().map_or(InputMode::Local, Lease::mode)
    }

    pub fn input_generation(&self) -> u64 {
        self.lease.as_ref().map_or(0, |lease| lease.generation)
    }

    pub fn release_pending(&self) -> bool {
        self.debt.is_some() || self.restoring.is_some()
    }

    pub fn handoff_target(&self) -> Option<Uuid> {
        // Non-dialers can be waiting for EpochGrant without a lease or a
        // Handoff. Return still cancels that request on both platforms.
        self.handoff
            .as_ref()
            .map(lease::Handoff::target)
            .or_else(|| self.epoch_request.as_ref().map(lease::EpochRequest::target))
    }

    pub fn peer_ready(&self, peer: Uuid) -> bool {
        self.links.iter().any(|link| {
            link.ready_since.is_some()
                && link.peer() == Some(peer)
                && self.capture_allowed(link)
                && link.ready.is_some_and(|ready| ready.available)
        })
    }

    pub fn edge_peer(&self) -> Option<Uuid> {
        if !self.config.topology.uses_legacy_edge() {
            return None;
        }
        let mut peers = self
            .links
            .iter()
            .filter(|link| {
                link.ready_since.is_some()
                    && self.capture_allowed(link)
                    && link.ready.is_some_and(|ready| ready.available)
            })
            .filter_map(Connection::peer);
        let preferred = peers.next()?;
        peers.next().is_none().then_some(preferred)
    }

    pub fn device_states(&self) -> BTreeMap<Uuid, DeviceState> {
        let known: std::collections::BTreeSet<_> = self
            .pins
            .keys()
            .chain(self.config.devices.keys())
            .copied()
            .chain(self.candidates().into_iter().map(|peer| peer.id))
            .collect();
        known
            .into_iter()
            .map(|peer| {
                let link = self
                    .links
                    .iter()
                    .filter(|link| link.matches_peer(peer) && link.channel() != Some(Channel::Pair))
                    .max_by_key(|link| link.ready_since.is_some());
                let session = if !self.config.enabled || self.disabled(&peer) {
                    SessionState::Offline
                } else if self.suspended {
                    SessionState::Suspended
                } else if link.is_some_and(|link| link.ready_since.is_some()) {
                    SessionState::Ready
                } else if link.is_some() {
                    SessionState::Tls
                } else if self
                    .resolving
                    .get(&Some(peer))
                    .is_some_and(|r| !r.cancelled)
                {
                    SessionState::Dialing
                } else if self.can_dial(&peer)
                    && let Some(target) = self.reconnect.get(&peer)
                {
                    if target.blocked {
                        SessionState::Blocked
                    } else {
                        SessionState::Backoff
                    }
                } else {
                    SessionState::Offline
                };
                (
                    peer,
                    DeviceState {
                        platform: link
                            .filter(|link| link.ready_since.is_some())
                            .and_then(|link| link.remote_hello.as_ref())
                            .and_then(Hello::platform),
                        session,
                        peer_ready: link
                            .filter(|link| link.ready_since.is_some() && self.capture_allowed(link))
                            .and_then(|link| link.ready)
                            .is_some_and(|ready| ready.available),
                        rtt_ms: link
                            .and_then(|link| link.heartbeat.rtt)
                            .map(|rtt| rtt.as_millis() as u64),
                        peer_screen: link.and_then(|link| link.peer_screen),
                        active: self.lease.as_ref().is_some_and(|lease| {
                            lease.peer == peer
                                && matches!(
                                    lease.mode(),
                                    InputMode::Remote { .. } | InputMode::Receiving { .. }
                                )
                        }),
                    },
                )
            })
            .collect()
    }

    pub fn configuration(&self) -> &Config {
        &self.config
    }

    pub fn pending_pair(&self) -> Option<&PairPrompt> {
        self.pending_pair.as_ref().map(|pending| &pending.prompt)
    }

    pub fn candidates(&self) -> Vec<Candidate> {
        self.candidates.merged()
    }
    pub fn peers(&self) -> &BTreeMap<Uuid, Peer> {
        &self.pins
    }
    pub fn pop_event(&mut self) -> Option<Event> {
        self.safety_events
            .pop_front()
            .or_else(|| self.events.pop_front())
    }

    pub(crate) fn push_front_event(&mut self, event: Event) {
        self.event_queue(&event).push_front(event);
    }

    fn event_queue(&mut self, event: &Event) -> &mut VecDeque<Event> {
        match event {
            Event::Platform {
                action:
                    PlatformAction::RestoreCapture { .. }
                    | PlatformAction::RestoreDisplay(_)
                    | PlatformAction::Release(_),
                ..
            } => &mut self.safety_events,
            _ => &mut self.events,
        }
    }

    fn emit(&mut self, event: Event) -> Result<(), Failure> {
        let output = self.event_queue(&event);
        if output.len() >= MAX_EVENTS {
            return Err(Failure::Overload);
        }
        output.push_back(event);
        Ok(())
    }

    pub(crate) fn complete(&mut self, request: u64, outcome: Outcome) {
        // Command callers bound how many requests they submit concurrently.
        if request != 0 {
            let _ = self.emit(Event::Complete { request, outcome });
        }
    }

    fn ticket(&mut self, generation: u64, epoch: u32) -> Ticket {
        Ticket {
            generation,
            action_id: self.id(),
            epoch,
        }
    }

    fn id(&mut self) -> u64 {
        let id = self.next_id;
        self.next_id = self.next_id.saturating_add(1);
        id
    }

    fn hello(&self) -> io::Result<Hello> {
        let mut role = 0;
        if self.config.role.controls() {
            role |= wire::CAN_CONTROL;
        }
        if self.config.role.receives() {
            role |= wire::CAN_RECEIVE;
        }
        Ok(Hello {
            major: wire::MAJOR,
            minor: wire::MINOR,
            device_id: self.identity.id(),
            nonce: random_bytes()?,
            caps: wire::REQUIRED
                | role
                | self.extensions
                | match std::env::consts::OS {
                    "macos" => wire::HOST_MACOS,
                    "windows" => wire::HOST_WINDOWS,
                    _ => 0,
                },
            max_frame: wire::MAX_FRAME as u16,
            name: self.config.device_name.clone(),
        })
    }

    fn open_listener(&mut self) -> io::Result<()> {
        if self.listener.is_some() {
            return Ok(());
        }
        let domain = socket2::Domain::for_address(self.bind);
        let socket =
            socket2::Socket::new(domain, socket2::Type::STREAM, Some(socket2::Protocol::TCP))?;
        #[cfg(unix)]
        socket.set_reuse_address(true)?;
        if self.bind.ip() == Ipv6Addr::UNSPECIFIED {
            socket.set_only_v6(false)?;
        }
        socket.set_nonblocking(true)?;
        socket.bind(&self.bind.into())?;
        socket.listen(16)?;
        let listener = TcpListener::from(socket);
        self.listener = Some(listener);
        self.refresh_discovery();
        Ok(())
    }

    fn refresh_discovery(&mut self) {
        self.discovery = None;
        self.candidates = Candidates::default();
        self.discovery_error = false;
        if let Some(address) = self.listening().filter(|_| self.config.discovery.mdns) {
            match Discovery::start(
                self.identity.id(),
                &self.config.device_name,
                self.config.role,
                address.port(),
            ) {
                Ok(discovery) => self.discovery = Some(discovery),
                Err(_) => self.discovery_error = true,
            }
        }
    }

    fn refresh_pins(&mut self) -> bool {
        match self.trust.load() {
            Ok(pins) => {
                self.pins = Arc::new(pins);
                self.trust_error = false;
                true
            }
            Err(_) => {
                self.pins = Arc::new(BTreeMap::new());
                self.trust_error = true;
                false
            }
        }
    }

    fn disabled(&self, peer: &Uuid) -> bool {
        self.pins.get(peer).is_some_and(|pin| !pin.enabled)
    }

    // Keep explicit endpoints and the last successful address across role
    // changes and temporary disablement, without treating them as active.
    fn can_dial(&self, peer: &Uuid) -> bool {
        self.config.role.controls() && self.pins.get(peer).is_some_and(|pin| pin.enabled)
    }

    fn select_configured_peer(&mut self, now: Instant) {
        if !self.config.role.controls() {
            return;
        }
        for (&peer, _) in self.pins.iter().filter(|(_, pin)| pin.enabled) {
            self.reconnect
                .entry(peer)
                .or_insert_with(|| Reconnect::new(None, now));
        }
    }

    fn set_reconnect(&mut self, peer: Uuid, explicit: Option<Endpoint>, now: Instant) {
        let target = self
            .reconnect
            .entry(peer)
            .or_insert_with(|| Reconnect::new(None, now));
        if explicit.is_some() && target.explicit != explicit {
            target.explicit = explicit;
            target.last_good = None;
        }
        target.next = now;
        target.sequence = 0;
        target.blocked = false;
        target.backoff = Backoff::default();
    }

    fn connection(
        &mut self,
        address: SocketAddr,
        open: Open,
        intent: Option<Intent>,
        now: Instant,
    ) -> Result<(), Failure> {
        if !self.refresh_pins() {
            return Err(Failure::Auth);
        }
        if let Some(intent) = &intent
            && (intent.expected().is_some_and(|id| self.disabled(&id))
                || matches!(intent, Intent::Trust { peer } if !self.can_dial(peer)))
        {
            return Err(Failure::Auth);
        }
        let link = Link::start(
            address,
            open,
            Arc::clone(&self.identity),
            Arc::clone(&self.pins),
        )
        .map_err(|_| Failure::Io)?;
        let id = self.id();
        self.links.push(Connection {
            id,
            transport: link,
            intent,
            auth: None,
            invalidated: self
                .pins
                .iter()
                .filter_map(|(&id, pin)| (!pin.enabled).then_some(id))
                .collect(),
            local_hello: self.hello().map_err(|_| Failure::Io)?,
            remote_hello: None,
            negotiated: None,
            sequence: Sequence::default(),
            ready: None,
            peer_screen: None,
            granted_epoch: None,
            max_epoch: 0,
            heartbeat: Heartbeat::new(
                now,
                u64::from_le_bytes(random_bytes().map_err(|_| Failure::Io)?),
            ),
            deadline: now + Duration::from_secs(7),
            ready_since: None,
            superseded: false,
            pair_replied: false,
            closing_since: None,
            awaiting_release: None,
        });
        Ok(())
    }

    fn accept_links(&mut self, now: Instant) {
        self.rate_limit
            .retain(|_, (since, _)| now.duration_since(*since) < RATE_LIMIT);
        self.pair_cooldown.retain(|_, until| now < *until);
        let mut count = self
            .links
            .iter()
            .filter(|conn| conn.ready_since.is_none())
            .count();
        for _ in 0..8 {
            let Some(Ok((socket, address))) = self.listener.as_ref().map(TcpListener::accept)
            else {
                break;
            };
            if count >= MAX_PROVISIONAL || self.links.len() >= MAX_LINKS {
                continue;
            }
            let ip = address.ip().to_canonical();
            if self.rate_limit.len() >= 128 && !self.rate_limit.contains_key(&ip) {
                continue;
            }
            let (_, attempts) = self.rate_limit.entry(ip).or_insert((now, 0));
            if *attempts >= 8 {
                continue;
            }
            *attempts += 1;
            // Bound parallel TLS work even before application pairing authorization.
            if self
                .links
                .iter()
                .filter(|link| {
                    link.transport.address.ip().to_canonical() == ip && link.ready_since.is_none()
                })
                .count()
                >= 2
            {
                continue;
            }
            if self
                .connection(address, Open::Accept(socket), None, now)
                .is_ok()
            {
                count += 1;
            }
        }
    }

    fn start_dial(&mut self, endpoint: Endpoint, intent: Intent, now: Instant) -> Outcome {
        let slot = match &intent {
            Intent::Trust { peer } => Some(*peer),
            Intent::Pair { .. } => None,
        };
        if self.resolving.contains_key(&slot)
            || self.links.len() + self.resolving.len() >= MAX_LINKS
        {
            return Outcome::Busy;
        }
        if let Endpoint::Ip(address) = endpoint {
            return self.dial_address(address, intent, now);
        }
        let (send, destination) = sync_channel(1);
        let resolver = thread::Builder::new()
            .name("keyarc-resolver".into())
            .spawn(move || {
                let _ = send.send(endpoint.resolve());
            });
        if resolver.is_err() {
            return Outcome::Transport;
        }
        self.resolving.insert(
            slot,
            Resolving {
                intent,
                destination,
                deadline: now + Duration::from_secs(2),
                cancelled: false,
            },
        );
        Outcome::Ok
    }

    fn dial_address(&mut self, address: SocketAddr, intent: Intent, now: Instant) -> Outcome {
        if self.links.len() >= MAX_LINKS {
            return Outcome::Busy;
        }
        let open = Open::Dial {
            channel: intent.channel(),
            expected: intent.expected(),
        };
        match self.connection(address, open, Some(intent), now) {
            Ok(()) => Outcome::Ok,
            Err(Failure::Auth) => Outcome::Unauthorized,
            Err(Failure::PinChanged) => Outcome::PinChanged,
            Err(_) => Outcome::Transport,
        }
    }

    fn service_resolver(&mut self, now: Instant) {
        for (slot, mut resolving) in std::mem::take(&mut self.resolving) {
            match resolving.destination.try_recv() {
                Ok(result) if !resolving.cancelled => {
                    let address = result
                        .ok()
                        .and_then(|addresses| addresses.into_iter().next());
                    let outcome = address.map_or(Outcome::Offline, |address| {
                        self.dial_address(address, resolving.intent.clone(), now)
                    });
                    if outcome != Outcome::Ok {
                        self.dial_failed(&resolving.intent, outcome, now);
                    }
                }
                Err(TryRecvError::Empty) => {
                    if !resolving.cancelled && now >= resolving.deadline {
                        resolving.cancelled = true;
                        self.dial_failed(&resolving.intent, Outcome::TimedOut, now);
                    }
                    // Keep this peer’s resolver slot until getaddrinfo returns,
                    // even after cancellation. No unbounded thread spawning.
                    self.resolving.insert(slot, resolving);
                }
                Err(TryRecvError::Disconnected) if !resolving.cancelled => {
                    self.dial_failed(&resolving.intent, Outcome::Transport, now)
                }
                _ => {}
            }
        }
    }

    fn dial_failed(&mut self, intent: &Intent, outcome: Outcome, now: Instant) {
        match *intent {
            Intent::Pair { request, .. } => self.complete(request, outcome),
            Intent::Trust { peer } => {
                if outcome == Outcome::Unauthorized
                    && self
                        .links
                        .iter()
                        .any(|link| link.peer() == Some(peer) && link.ready_since.is_some())
                {
                    // A losing reverse dial can race the peer's trust write.
                    return;
                }
                if let Some(target) = self.reconnect.get_mut(&peer) {
                    if matches!(outcome, Outcome::Unauthorized | Outcome::PinChanged) {
                        target.blocked = true;
                    } else {
                        let jitter = (u16::from_le_bytes(random_bytes().unwrap_or([0x80; 2]))
                            as f64
                            / f64::from(u16::MAX)
                            - 0.5)
                            * 0.4;
                        target.next = now + target.backoff.advance(jitter);
                    }
                }
            }
        }
    }

    fn service_pair_retry(&mut self, now: Instant) {
        if let Some(retry) = self.pair_retry.take_if(|retry| now >= retry.at) {
            let outcome = self.dial_address(retry.address, retry.intent.clone(), now);
            if outcome != Outcome::Ok {
                if let Intent::Pair { id, .. } = retry.intent {
                    let _ = self.emit(Event::PairClosed(id));
                }
                self.dial_failed(&retry.intent, outcome, now);
            }
        }
    }

    fn service_reconnect(&mut self, now: Instant) {
        if !self.config.role.controls()
            || self
                .links
                .iter()
                .filter(|link| link.ready_since.is_some())
                .count()
                >= MAX_ONLINE
        {
            return;
        }
        let due: Vec<_> = self
            .reconnect
            .iter()
            .filter(|(peer, target)| {
                !target.blocked
                    && now >= target.next
                    && self.can_dial(peer)
                    && !self.resolving.contains_key(&Some(**peer))
                    && !self.links.iter().any(|link| {
                        link.matches_peer(**peer) && link.channel() != Some(Channel::Pair)
                    })
            })
            .map(|(&peer, target)| (target.next, peer))
            .collect();
        let mut due = due;
        due.sort_unstable();
        for (_, peer) in due {
            if self.links.len() + self.resolving.len() >= MAX_LINKS {
                break;
            }
            self.reconnect_peer(peer, now);
        }
    }

    fn reconnect_peer(&mut self, peer: Uuid, now: Instant) {
        let Some(target) = self.reconnect.get_mut(&peer) else {
            return;
        };
        let mut endpoints = Vec::new();
        if let Some(address) = target.last_good {
            endpoints.push(Endpoint::Ip(address));
        }
        if let Some(endpoint) = &target.explicit {
            endpoints.push(endpoint.clone());
        }
        if let Some(device) = self.config.devices.get(&peer) {
            endpoints.extend(
                device
                    .manual_endpoints
                    .iter()
                    .filter_map(|address| Endpoint::parse(address, self.config.listen_port).ok()),
            );
        }
        if let Some(candidate) = self
            .candidates
            .merged()
            .into_iter()
            .find(|candidate| candidate.id == peer && candidate.major == wire::MAJOR)
        {
            endpoints.extend(candidate.addresses.into_iter().map(Endpoint::Ip));
        }
        if let Some(address) = target.address_hint {
            endpoints.push(Endpoint::Ip(address));
        }
        let mut unique = Vec::new();
        for endpoint in endpoints {
            if !unique.contains(&endpoint) {
                unique.push(endpoint);
            }
        }
        let intent = Intent::Trust { peer };
        let Some(endpoint) = unique.get(target.sequence % unique.len().max(1)).cloned() else {
            self.dial_failed(&intent, Outcome::Offline, now);
            return;
        };
        target.sequence = target.sequence.wrapping_add(1);
        let result = self.start_dial(endpoint, intent.clone(), now);
        if result != Outcome::Ok {
            self.dial_failed(&intent, result, now);
        }
    }

    pub fn tick(&mut self, now: Instant) {
        if self.config.enabled && !self.suspended {
            if let Some(discovery) = &self.discovery {
                discovery.drain(&mut self.candidates, now);
            }
            self.accept_links(now);
            self.service_resolver(now);
            self.service_pair_retry(now);
            self.service_reconnect(now);
        }
        let mut index = 0;
        while index < self.links.len() {
            let mut connection = self.links.swap_remove(index);
            match self.tick_connection(&mut connection, now) {
                Ok(()) => {
                    self.links.push(connection);
                    let last = self.links.len() - 1;
                    self.links.swap(index, last);
                    index += 1;
                }
                Err(reason) => self.connection_closed(connection, now, reason),
            }
        }
        self.tick_lease(now);
        self.tick_handoff(now);
    }

    fn tick_connection(
        &mut self,
        connection: &mut Connection,
        now: Instant,
    ) -> Result<(), Failure> {
        if connection.superseded {
            return Err(Failure::Stopped);
        }
        for _ in 0..64 {
            match connection.transport.events.try_recv() {
                Ok(TransportEvent::Authenticated(auth)) => {
                    if matches!(&connection.intent, Some(Intent::Pair { retry_pin: Some(pin), .. }) if *pin != auth.pin)
                    {
                        return Err(Failure::Auth);
                    }
                    if let Some(intent) = &connection.intent
                        && (intent.channel() != auth.channel
                            || intent.expected().is_some_and(|id| id != auth.id))
                    {
                        return Err(Failure::Auth);
                    }
                    // TLS workers may hold an older pin snapshot. Reject before
                    // sending Hello on *either* channel, including address-only pairing.
                    if connection.invalidated.contains(&auth.id) || self.disabled(&auth.id) {
                        return Err(Failure::Auth);
                    }
                    connection.auth = Some(auth);
                    connection.deadline = now + HELLO_TIMEOUT;
                    connection.send(0, Message::Hello(connection.local_hello.clone()))?;
                }
                Ok(TransportEvent::Frame(frame)) => self.receive(connection, frame, now)?,
                Ok(TransportEvent::Closed(reason)) => return Err(reason),
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => return Err(Failure::Io),
            }
        }
        if connection
            .granted_epoch
            .is_some_and(|(_, deadline)| now >= deadline)
        {
            connection.granted_epoch = None;
        }
        if let Some(since) = connection.closing_since {
            return if now.duration_since(since) >= Duration::from_millis(100) {
                Err(Failure::Stopped)
            } else {
                Ok(())
            };
        }
        if connection
            .awaiting_release
            .is_some_and(|(_, deadline)| now >= deadline)
        {
            return Err(Failure::Timeout);
        }
        if connection.remote_hello.is_none() && now >= connection.deadline {
            return Err(Failure::Timeout);
        }
        if let Some(since) = connection.ready_since
            && now.duration_since(since) >= BACKOFF_RESET
            && let Some(peer) = connection.peer()
            && let Some(target) = self.reconnect.get_mut(&peer)
        {
            target.backoff = Backoff::default();
        }
        if connection.remote_hello.is_some() {
            if let Some(ping) = connection.heartbeat.send(now)? {
                connection.send(0, ping)?;
            }
            if connection.channel() == Some(Channel::Pair) && now >= connection.deadline {
                if let Some(pending) = self
                    .pending_pair
                    .take_if(|pending| pending.link == connection.id)
                {
                    connection.send(
                        0,
                        Message::PairResult {
                            id: pending.id,
                            result: PairResult::TimedOut,
                        },
                    )?;
                    let _ = self.emit(Event::PairClosed(pending.id));
                    connection.closing_since = Some(now);
                } else {
                    return Err(Failure::Timeout);
                }
            }
        }
        Ok(())
    }

    fn receive(
        &mut self,
        connection: &mut Connection,
        frame: Frame,
        now: Instant,
    ) -> Result<(), Failure> {
        connection
            .sequence
            .accept(frame.seq)
            .map_err(|_| Failure::Protocol)?;
        if let Message::Hello(hello) = frame.message {
            return self.receive_hello(connection, hello, now);
        }
        if connection.remote_hello.is_none() {
            return Err(Failure::Protocol);
        }
        match frame.message {
            Message::Ping(token) => return connection.send(0, Message::Pong(token)),
            Message::Pong(token) => {
                connection.heartbeat.received(token, now);
                return Ok(());
            }
            Message::Error(_) => return Err(Failure::Protocol),
            _ => {}
        }
        if connection.closing_since.is_some() {
            return Err(Failure::Protocol);
        }
        match connection.channel() {
            Some(Channel::Pair) => self.receive_pair(connection, frame.message, now),
            Some(Channel::Session) => {
                self.receive_session(connection, frame.epoch, frame.message, now)
            }
            None => Err(Failure::Protocol),
        }
    }

    fn receive_hello(
        &mut self,
        connection: &mut Connection,
        hello: Hello,
        now: Instant,
    ) -> Result<(), Failure> {
        let auth = connection
            .auth
            .as_ref()
            .filter(|auth| auth.id == hello.device_id)
            .ok_or(Failure::Auth)?;
        if connection.remote_hello.is_some() || hello.nonce == connection.local_hello.nonce {
            return Err(Failure::Protocol);
        }
        let negotiated = connection
            .local_hello
            .negotiate(&hello)
            .map_err(|_| Failure::Protocol)?;
        if negotiated.shared & wire::REQUIRED != wire::REQUIRED {
            return Err(Failure::Protocol);
        }
        let compatible = (self.config.role.controls() && hello.caps & wire::CAN_RECEIVE != 0)
            || (self.config.role.receives() && hello.caps & wire::CAN_CONTROL != 0);
        if hello.caps & (wire::CAN_CONTROL | wire::CAN_RECEIVE) == 0 {
            return Err(Failure::Protocol);
        }
        // A valid role mismatch is temporary. Pair identities anyway, but
        // never establish a session or permanently block retries for it.
        if auth.channel == Channel::Session && !compatible {
            return Err(Failure::Stopped);
        }
        connection.remote_hello = Some(hello);
        connection.negotiated = Some(negotiated);
        connection.heartbeat.next = now;
        connection.heartbeat.last_reply = now;
        connection.deadline = now + HELLO_TIMEOUT;
        match auth.channel {
            Channel::Pair => {
                if !self.refresh_pins() {
                    return Err(Failure::Auth);
                }
                if self.disabled(&auth.id) {
                    return Err(Failure::Auth);
                }
                if self
                    .pins
                    .get(&auth.id)
                    .is_some_and(|peer| peer.leaf_sha256 != auth.pin)
                {
                    if let Some(Intent::Pair { request, .. }) = connection.intent {
                        connection.pair_replied = true;
                        self.complete(request, Outcome::PinChanged);
                    }
                    return Err(Failure::Auth);
                }
                if let Some(Intent::Pair { id, .. }) = connection.intent {
                    let prompt = self.prompt(connection, id, false)?;
                    self.emit(Event::PairPrompt(prompt))?;
                    connection.deadline = now + PAIR_TIMEOUT + Duration::from_secs(2);
                    connection.send(0, Message::PairRequest(id))?;
                }
            }
            Channel::Session => {
                self.authorize_session(connection)?;
                let peer = connection.peer().ok_or(Failure::Auth)?;
                if let Some(index) = self
                    .links
                    .iter()
                    .position(|other| other.ready_since.is_some() && other.peer() == Some(peer))
                {
                    let other = &self.links[index];
                    if self.link_busy(other.id)
                        || self.link_rank(other) <= self.link_rank(connection)
                    {
                        return Err(Failure::Stopped);
                    }
                    // This callback runs inside indexed connection polling.
                    // Leave the slot in place until the poller retires it.
                    let loser = &mut self.links[index];
                    loser.superseded = true;
                    loser.ready_since = None;
                    loser.transport.cancel();
                } else if self
                    .links
                    .iter()
                    .filter(|link| link.ready_since.is_some())
                    .count()
                    >= MAX_ONLINE
                {
                    return Err(Failure::Stopped);
                }
                connection.ready_since = Some(now);
                let target = self
                    .reconnect
                    .entry(peer)
                    .or_insert_with(|| Reconnect::new(None, now));
                target.backoff = Backoff::default();
                target.sequence = 0;
                let mut address = connection.transport.address;
                if connection.dialer() {
                    target.last_good = Some(address);
                } else {
                    // Remember the pinned peer now, even if a local disable
                    // immediately stops this link. Its source port is ephemeral.
                    address.set_port(crate::config::DEFAULT_PORT);
                    target.address_hint = Some(address);
                }
                self.send_readiness(connection)?;
            }
        }
        Ok(())
    }

    fn pair_directions(&self, connection: &Connection) -> (bool, bool) {
        let caps = connection
            .remote_hello
            .as_ref()
            .map_or(0, |hello| hello.caps);
        (
            self.config.role.controls() && caps & wire::CAN_RECEIVE != 0,
            self.config.role.receives() && caps & wire::CAN_CONTROL != 0,
        )
    }

    fn capture_allowed(&self, connection: &Connection) -> bool {
        let (outbound, _) = self.pair_directions(connection);
        outbound
            && (connection.dialer() || connection.supports(wire::NON_DIALER_EPOCH))
            && self.trusted_connection(connection)
    }

    fn receive_allowed(&self, connection: &Connection) -> bool {
        let (_, inbound) = self.pair_directions(connection);
        inbound
            && (!connection.dialer() || connection.supports(wire::NON_DIALER_EPOCH))
            && self.trusted_connection(connection)
    }

    fn trusted_connection(&self, connection: &Connection) -> bool {
        connection.auth.as_ref().is_some_and(|auth| {
            self.pins
                .get(&auth.id)
                .is_some_and(|peer| peer.enabled && peer.leaf_sha256 == auth.pin)
        })
    }

    fn authorize_session(&self, connection: &Connection) -> Result<(), Failure> {
        if self.capture_allowed(connection) || self.receive_allowed(connection) {
            Ok(())
        } else {
            Err(Failure::Auth)
        }
    }

    fn link_rank(&self, link: &Connection) -> (Uuid, [u8; 16]) {
        let dialer = if link.dialer() {
            &link.local_hello
        } else {
            link.remote_hello.as_ref().unwrap_or(&link.local_hello)
        };
        (dialer.device_id, dialer.nonce)
    }

    fn competing_link(&self, link_id: u64, peer: Uuid) -> bool {
        self.links.iter().any(|other| other.id != link_id && !other.superseded
            && (other.peer() == Some(peer) || matches!(other.intent, Some(Intent::Trust { peer: target }) if target == peer))
            && other.channel() != Some(Channel::Pair))
    }

    fn receive_pair(
        &mut self,
        connection: &mut Connection,
        message: Message,
        now: Instant,
    ) -> Result<(), Failure> {
        match message {
            Message::PairRequest(id) if connection.intent.is_none() && !connection.pair_replied => {
                if self
                    .pending_pair
                    .as_ref()
                    .is_some_and(|pending| pending.link == connection.id)
                {
                    return Err(Failure::Protocol);
                }
                let auth = connection.auth.as_ref().ok_or(Failure::Auth)?;
                let directions = self.pair_directions(connection);
                let receiving = self.receiver_input_pending();
                if !self.refresh_pins() || self.disabled(&auth.id) {
                    return Err(Failure::Auth);
                }
                if !receiving && self.trusted_connection(connection) {
                    connection.pair_replied = true;
                    connection.closing_since = Some(now);
                    return connection.send(
                        0,
                        Message::PairResult {
                            id,
                            result: PairResult::Allowed,
                        },
                    );
                }
                // Never offer or expand trust while injected input can reach the UI.
                if receiving
                    || self.pending_pair.is_some()
                    || self
                        .pair_cooldown
                        .contains_key(&connection.transport.address.ip().to_canonical())
                {
                    connection.pair_replied = true;
                    connection.closing_since = Some(now);
                    return connection.send(
                        0,
                        Message::PairResult {
                            id,
                            result: PairResult::Busy,
                        },
                    );
                }
                let prompt = self.prompt(connection, id, true)?;
                let deadline = now + PAIR_TIMEOUT;
                self.emit(Event::PairPrompt(prompt.clone()))?;
                self.pending_pair = Some(PairPending {
                    link: connection.id,
                    id,
                    prompt,
                    pin: auth.pin,
                    directions,
                    deadline,
                });
                connection.deadline = deadline;
                Ok(())
            }
            Message::PairResult { id, result } if !connection.pair_replied => {
                let Some(Intent::Pair {
                    id: expected,
                    request,
                    ..
                }) = connection.intent
                else {
                    return Err(Failure::Protocol);
                };
                if id != expected {
                    return Err(Failure::Protocol);
                }
                connection.pair_replied = true;
                connection.closing_since = Some(now);
                let _ = self.emit(Event::PairClosed(id));
                let outcome = if result == PairResult::Allowed {
                    let hello = connection.remote_hello.as_ref().ok_or(Failure::Protocol)?;
                    let auth = connection.auth.as_ref().ok_or(Failure::Auth)?;
                    let directions = self.pair_directions(connection);
                    let outcome =
                        self.commit_pair(hello.device_id, hello.name.clone(), auth.pin, directions);
                    if outcome == Outcome::Ok {
                        self.set_reconnect(
                            auth.id,
                            Some(Endpoint::Ip(connection.transport.address)),
                            now,
                        );
                    }
                    outcome
                } else {
                    pair_outcome(result)
                };
                self.complete(request, outcome);
                Ok(())
            }
            _ => Err(Failure::Protocol),
        }
    }

    fn prompt(
        &self,
        connection: &Connection,
        id: Uuid,
        incoming: bool,
    ) -> Result<PairPrompt, Failure> {
        let auth = connection.auth.as_ref().ok_or(Failure::Auth)?;
        let remote = connection.remote_hello.as_ref().ok_or(Failure::Protocol)?;
        Ok(PairPrompt {
            id,
            peer_id: auth.id,
            address: connection.transport.address,
            peer_name: remote.name.clone(),
            local_fingerprint: self.identity.fingerprint().short(),
            peer_fingerprint: auth.pin.short(),
            // Approval trusts the identity for either future role.
            direction: "both",
            incoming,
        })
    }

    fn commit_pair(
        &mut self,
        peer: Uuid,
        name: String,
        pin: Fingerprint,
        directions: (bool, bool),
    ) -> Outcome {
        if self.disabled(&peer) {
            return Outcome::Unauthorized;
        }
        let result = Peer::paired(name, pin, directions.0, directions.1)
            .and_then(|peer_record| self.trust.allow(peer, peer_record));
        if result.is_ok() && self.refresh_pins() {
            if self.disabled(&peer) {
                return Outcome::Unauthorized;
            }
            Outcome::Ok
        } else if result.is_err_and(|err| err.kind() == io::ErrorKind::PermissionDenied) {
            Outcome::PinChanged
        } else {
            Outcome::Storage
        }
    }

    fn approve(&mut self, id: Uuid, allow: bool, now: Instant) -> Outcome {
        if allow && self.receiver_input_pending() {
            return Outcome::Busy;
        }
        let Some(pending) = self
            .pending_pair
            .take_if(|pending| pending.id == id && pending.deadline > now)
        else {
            return Outcome::Invalid;
        };
        let outcome = if allow {
            self.commit_pair(
                pending.prompt.peer_id,
                pending.prompt.peer_name,
                pending.pin,
                pending.directions,
            )
        } else {
            Outcome::Ok
        };
        if !allow && self.pair_cooldown.len() < 128 {
            self.pair_cooldown
                .insert(pending.prompt.address.ip().to_canonical(), now + RATE_LIMIT);
        }
        let result = if !allow {
            PairResult::Denied
        } else if outcome == Outcome::Ok {
            PairResult::Allowed
        } else {
            PairResult::Storage
        };
        if result == PairResult::Allowed {
            // TCP source port is ephemeral. Prefer discovered/configured
            // endpoints, using the protocol default only as an address hint.
            self.set_reconnect(pending.prompt.peer_id, None, now);
            if let Some(target) = self.reconnect.get_mut(&pending.prompt.peer_id) {
                // Let the initiator persist PAIR_RESULT before attempting mutual TLS.
                target.next = now + Duration::from_millis(500);
                let mut address = pending.prompt.address;
                address.set_port(crate::config::DEFAULT_PORT);
                target.address_hint = Some(address);
            }
        }
        let _ = self.emit(Event::PairClosed(id));
        let Some(connection) = self.links.iter_mut().find(|conn| conn.id == pending.link) else {
            return Outcome::Offline;
        };
        connection.pair_replied = true;
        connection.closing_since = Some(now);
        if connection
            .send(0, Message::PairResult { id, result })
            .is_err()
        {
            Outcome::Transport
        } else {
            outcome
        }
    }

    fn connection_closed(&mut self, connection: Connection, now: Instant, reason: Failure) {
        if connection.superseded {
            return;
        }
        let outcome = match reason {
            Failure::Auth | Failure::Protocol => Outcome::Unauthorized,
            Failure::PinChanged => Outcome::PinChanged,
            Failure::Timeout => Outcome::TimedOut,
            Failure::Stopped => Outcome::Cancelled,
            _ => Outcome::Transport,
        };
        self.close_handoff_for(connection.id, outcome);
        self.close_lease_for(connection.id, now);
        if connection.intent.is_none()
            && connection.channel() == Some(Channel::Session)
            && let Some(peer) = connection.peer()
        {
            self.dial_failed(&Intent::Trust { peer }, outcome, now);
        }
        if let Some(pending) = self
            .pending_pair
            .take_if(|pending| pending.link == connection.id)
        {
            let _ = self.emit(Event::PairClosed(pending.id));
        }
        if !connection.pair_replied
            && let Some(intent) = &connection.intent
        {
            if let Intent::Pair {
                id,
                request,
                retry_pin,
                ..
            } = intent
            {
                if retry_pin.is_none()
                    && self.config.enabled
                    && !self.suspended
                    && reason == Failure::Io
                    && self.pair_retry.is_none()
                    && connection.remote_hello.is_some()
                    && let Some(peer) = connection.auth
                {
                    // Recover a lost PAIR_RESULT once. The new handshake must
                    // prove possession of precisely the same certificate.
                    self.pair_retry = Some(PairRetry {
                        intent: Intent::Pair {
                            id: *id,
                            expected: Some(peer.id),
                            request: *request,
                            retry_pin: Some(peer.pin),
                        },
                        address: connection.transport.address,
                        at: now + Duration::from_millis(250),
                    });
                    return;
                }
                let _ = self.emit(Event::PairClosed(*id));
            }
            self.dial_failed(intent, outcome, now);
        }
    }

    pub fn command(&mut self, request: u64, command: Command, now: Instant) {
        let outcome = match command {
            Command::Connect { peer, endpoint } => {
                if !self.config.enabled || self.suspended {
                    Outcome::Offline
                } else if !self.config.role.controls() {
                    Outcome::Platform
                } else if !self.refresh_pins()
                    || !self.pins.get(&peer).is_some_and(|pin| pin.enabled)
                {
                    Outcome::Unauthorized
                } else {
                    self.set_reconnect(peer, endpoint, now);
                    Outcome::Ok
                }
            }
            Command::Pair { endpoint, expected } => {
                if !self.config.enabled || self.suspended {
                    Outcome::Offline
                } else if expected.is_some_and(|id| self.disabled(&id)) {
                    Outcome::Unauthorized
                } else if self.receiver_input_pending()
                    || self.pending_pair.is_some()
                    || self.pair_retry.is_some()
                    || self
                        .links
                        .iter()
                        .any(|conn| conn.channel() == Some(Channel::Pair))
                {
                    Outcome::Busy
                } else {
                    let Ok(id) = random_id() else {
                        self.complete(request, Outcome::Transport);
                        return;
                    };
                    let intent = Intent::Pair {
                        id,
                        expected,
                        request,
                        retry_pin: None,
                    };
                    let started = self.start_dial(endpoint, intent, now);
                    if started == Outcome::Ok {
                        return;
                    }
                    started
                }
            }
            Command::Approve { id, allow } => self.approve(id, allow, now),
            Command::SetDeviceEnabled { peer, enabled } => {
                self.set_device_enabled(peer, enabled, now)
            }
            Command::Forget(peer) => match self.trust.revoke(peer) {
                Ok(existed) => {
                    self.refresh_pins();
                    self.reconnect.remove(&peer);
                    self.stop_peer(peer, existed, now);
                    Outcome::Ok
                }
                Err(_) => Outcome::Storage,
            },
            Command::Switch {
                target,
                edge,
                position,
            } => {
                let outcome = self.switch(request, target, edge, position, now);
                if outcome == Outcome::Ok {
                    return;
                }
                outcome
            }
            Command::Cancel(id) => {
                self.cancel_handoff(Some(id), Outcome::TimedOut);
                self.cancel_epoch_request(Some(id), Outcome::TimedOut);
                if self.lease.as_ref().is_some_and(|lease| lease.request == id)
                    && !matches!(self.input_mode(), InputMode::Remote { .. })
                {
                    self.end_lease(Reason::Timeout, now, true);
                }
                let matches_request = |intent: &Intent| matches!(intent, Intent::Pair { request, .. } if *request == id);
                if let Some(resolving) = self
                    .resolving
                    .get_mut(&None)
                    .filter(|r| matches_request(&r.intent))
                {
                    resolving.cancelled = true;
                }
                if let Some(retry) = self
                    .pair_retry
                    .take_if(|retry| matches_request(&retry.intent))
                    && let Intent::Pair { id, .. } = retry.intent
                {
                    let _ = self.emit(Event::PairClosed(id));
                }
                if let Some(index) = self
                    .links
                    .iter()
                    .position(|link| link.intent.as_ref().is_some_and(matches_request))
                {
                    let link = self.links.swap_remove(index);
                    self.connection_closed(link, now, Failure::Stopped);
                }
                Outcome::Ok
            }
            Command::Return => {
                self.end_lease(Reason::User, now, true);
                if self.restoring.is_some() {
                    self.return_pending(request, now);
                    return;
                }
                Outcome::Ok
            }
            Command::SetEnabled(value) => self.set_enabled(value, now),
            Command::SaveSettings { revision, patch } => self.apply_settings(revision, patch, now),
            Command::SaveLayout {
                config_revision,
                topology,
            } => self.save_layout(config_revision, topology, now),
            Command::Suspend => {
                self.suspended = true;
                self.disconnect(Reason::Sleep, now);
                Outcome::Ok
            }
            Command::Resume => {
                self.suspended = false;
                self.network_changed(now);
                if !self.config.enabled || self.open_listener().is_ok() {
                    Outcome::Ok
                } else {
                    Outcome::Transport
                }
            }
            Command::NetworkChanged => {
                self.network_changed(now);
                Outcome::Ok
            }
        };
        self.complete(request, outcome);
    }

    pub fn platform_displays(&mut self, ids: Vec<String>, primary: Option<String>) {
        let ids: std::collections::BTreeSet<_> = ids
            .into_iter()
            .filter(|id| {
                crate::topology::valid_display(id) && id != crate::topology::PRIMARY_DISPLAY
            })
            .take(256)
            .collect();
        self.primary_display = primary.filter(|id| ids.contains(id));
        self.displays = ids;
        let Some(primary) = &self.primary_display else {
            return;
        };
        let legacy = crate::topology::PRIMARY_DISPLAY;
        if !self
            .config
            .topology
            .links
            .iter()
            .any(|link| link.from == legacy || link.to == legacy)
        {
            return;
        }
        // v1 knew only the side of its primary display. Bind the migrated
        // seam once so that a later primary-display change cannot move it.
        let mut next = self.config.clone();
        for link in &mut next.topology.links {
            if link.from == legacy {
                link.from.clone_from(primary);
            }
            if link.to == legacy {
                link.to.clone_from(primary);
            }
        }
        next.revision = next.revision.saturating_add(1);
        if next.validate().is_ok()
            && self
                .config_path
                .as_ref()
                .is_none_or(|path| next.save(path).is_ok())
        {
            self.end_lease(Reason::Display, Instant::now(), true);
            self.config = next;
        }
    }

    fn save_layout(
        &mut self,
        revision: u64,
        layout: crate::topology::Topology,
        now: Instant,
    ) -> Outcome {
        use crate::topology::{peer_id, valid_display};
        if revision != self.config.revision {
            return Outcome::Busy;
        }
        let current = &self.config.topology;
        let previously_known = |id: &str| {
            current
                .links
                .iter()
                .any(|link| link.from == id || link.to == id)
        };
        if layout.validate().is_err()
            || layout
                .remote_nodes
                .iter()
                .any(|node| !peer_id(&node.id).is_some_and(|peer| self.pins.contains_key(&peer)))
            || layout
                .links
                .iter()
                .flat_map(|link| [&link.from, &link.to])
                .any(|id| valid_display(id) && !self.displays.contains(id) && !previously_known(id))
        {
            return Outcome::Invalid;
        }
        if layout == *current {
            return Outcome::Ok;
        }
        let mut next = self.config.clone();
        next.topology = layout;
        next.revision = next.revision.saturating_add(1);
        if self
            .config_path
            .as_ref()
            .is_some_and(|path| next.save(path).is_err())
        {
            return Outcome::Storage;
        }
        self.end_lease(Reason::Display, now, true);
        self.config = next;
        Outcome::Ok
    }

    fn apply_settings(
        &mut self,
        revision: u64,
        patch: crate::config::SettingsPatch,
        now: Instant,
    ) -> Outcome {
        if self.config.revision != revision {
            return Outcome::Busy;
        }
        let mut next = self.config.clone();
        if let Some(role) = patch.role {
            next.role = role;
        }
        if let Some(name) = patch.device_name {
            if name == "KeyArc" || name.trim() != name {
                return Outcome::Invalid;
            }
            next.device_name = name;
        }
        if let Some(display) = patch.preferred_receive_display_id {
            next.preferred_receive_display_id = (!display.is_empty()).then_some(display);
        }
        if let Some(edge) = patch.edge {
            next.edge = edge;
        }
        if let Some(alias) = patch.alias {
            if !self.pins.contains_key(&alias.id) {
                return Outcome::Unauthorized;
            }
            next.devices.entry(alias.id).or_default().alias = alias.value;
        }
        if let Some(hotkeys) = patch.hotkeys {
            for target in hotkeys.switch.keys() {
                if target == "local" {
                    continue;
                }
                let Ok(peer) = target.parse::<Uuid>() else {
                    return Outcome::Invalid;
                };
                if !next.devices.contains_key(&peer) && !self.pins.contains_key(&peer) {
                    return Outcome::Unauthorized;
                }
                next.devices.entry(peer).or_default();
            }
            next.hotkeys = hotkeys;
        }
        if next == self.config {
            return Outcome::Ok;
        }
        next.revision = next.revision.saturating_add(1);
        if next.validate().is_err() {
            return Outcome::Invalid;
        }
        if self
            .config_path
            .as_ref()
            .is_some_and(|path| next.save(path).is_err())
        {
            return Outcome::Storage;
        }
        let role_changed = self.config.role != next.role;
        let renamed = self.config.device_name != next.device_name;
        self.config = next;
        if role_changed {
            // Renegotiate capabilities without dropping the listening socket or browse cache.
            self.disconnect_links(Reason::User, now);
            if self.config.enabled
                && !self.suspended
                && let Some(addr) = self.listening()
                && (renamed
                    || !self.discovery.as_ref().is_some_and(|d| {
                        d.advertise(&self.config.device_name, self.config.role, addr.port())
                            .is_ok()
                    }))
            {
                self.refresh_discovery();
            }
            if self.config.role.controls() {
                for target in self.reconnect.values_mut() {
                    target.next = now;
                    target.sequence = 0;
                }
                self.select_configured_peer(now);
            }
            if self.config.enabled && !self.suspended && self.open_listener().is_err() {
                return Outcome::Transport;
            }
        } else {
            self.end_lease(Reason::User, now, true);
            if renamed {
                self.refresh_discovery();
            }
        }
        Outcome::Ok
    }

    fn set_device_enabled(&mut self, peer: Uuid, enabled: bool, now: Instant) -> Outcome {
        if enabled && self.receiver_input_pending() {
            return Outcome::Busy;
        }
        match self.trust.set_enabled(peer, enabled) {
            Ok(Some(pins)) => {
                self.pins = Arc::new(pins);
                self.trust_error = false;
            }
            Ok(None) => return Outcome::Unauthorized,
            Err(_) => return Outcome::Storage,
        }
        if enabled {
            if self.can_dial(&peer) {
                let target = self
                    .reconnect
                    .entry(peer)
                    .or_insert_with(|| Reconnect::new(None, now));
                target.next = now;
                target.sequence = 0;
                target.backoff = Backoff::default();
            }
        } else {
            self.stop_peer(peer, true, now);
        }
        Outcome::Ok
    }

    fn stop_peer(&mut self, peer: Uuid, invalidate_pending: bool, now: Instant) {
        if self.lease.as_ref().is_some_and(|lease| lease.peer == peer) {
            self.end_lease(Reason::User, now, false);
        }
        // A hostname-only pair has no identity yet. Cancel that pending
        // lookup as well, so it cannot recreate a forgotten trust record.
        let mut cancelled_pair = None;
        for resolver in self.resolving.values_mut() {
            if !resolver.cancelled
                && (resolver.intent.expected() == Some(peer)
                    || (invalidate_pending && resolver.intent.expected().is_none()))
            {
                resolver.cancelled = true;
                if let Intent::Pair { request, .. } = resolver.intent {
                    cancelled_pair = Some(request);
                }
            }
        }
        if let Some(request) = cancelled_pair {
            self.complete(request, Outcome::Cancelled);
        }
        if let Some(retry) = self
            .pair_retry
            .take_if(|retry| retry.intent.expected() == Some(peer))
            && let Intent::Pair { id, request, .. } = retry.intent
        {
            let _ = self.emit(Event::PairClosed(id));
            self.complete(request, Outcome::Cancelled);
        }
        for mut link in std::mem::take(&mut self.links) {
            let expected = link.intent.as_ref().and_then(Intent::expected);
            if link.peer() == Some(peer) || expected == Some(peer) {
                link.transport.cancel();
                self.connection_closed(link, now, Failure::Stopped);
            } else {
                if invalidate_pending
                    && link.auth.is_none()
                    && expected.is_none()
                    && !link.invalidated.contains(&peer)
                {
                    // An inbound handshake can finish after disable, re-enable
                    // or forget. Its identity is not known at cancellation time.
                    link.invalidated.push(peer);
                }
                self.links.push(link);
            }
        }
    }

    fn set_enabled(&mut self, value: bool, now: Instant) -> Outcome {
        if self.config.enabled == value {
            return Outcome::Ok;
        }
        let mut next = self.config.clone();
        next.enabled = value;
        next.revision = next.revision.saturating_add(1);
        if value && !self.suspended && self.open_listener().is_err() {
            return Outcome::Transport;
        }
        if self
            .config_path
            .as_ref()
            .is_some_and(|path| next.save(path).is_err())
        {
            if value {
                self.disconnect(Reason::Io, now);
            }
            return Outcome::Storage;
        }
        self.config = next;
        if value {
            self.select_configured_peer(now);
        } else {
            self.disconnect(Reason::User, now);
        }
        Outcome::Ok
    }

    fn network_changed(&mut self, now: Instant) {
        if now < self.next_path_retry {
            return;
        }
        self.next_path_retry = now + RATE_LIMIT;
        self.end_lease(Reason::Io, now, false);
        let connections = std::mem::take(&mut self.links);
        for connection in connections {
            self.connection_closed(connection, now, Failure::Io);
        }
        self.refresh_discovery();
        for target in self.reconnect.values_mut().filter(|target| !target.blocked) {
            target.next = now;
            target.sequence = 0;
        }
    }

    fn disconnect(&mut self, reason: Reason, now: Instant) {
        self.listener = None;
        self.discovery = None;
        self.candidates = Candidates::default();
        self.disconnect_links(reason, now);
    }

    fn disconnect_links(&mut self, reason: Reason, now: Instant) {
        self.end_lease(reason, now, false);
        for (slot, mut resolving) in std::mem::take(&mut self.resolving) {
            if !resolving.cancelled {
                self.dial_failed(&resolving.intent, Outcome::Cancelled, now);
            }
            resolving.cancelled = true;
            self.resolving.insert(slot, resolving);
        }
        if let Some(retry) = self.pair_retry.take() {
            if let Intent::Pair { id, .. } = retry.intent {
                let _ = self.emit(Event::PairClosed(id));
            }
            self.dial_failed(&retry.intent, Outcome::Cancelled, now);
        }
        let connections = std::mem::take(&mut self.links);
        for connection in connections {
            if reason == Reason::Sleep
                && connection.ready_since.is_some()
                && connection.send(0, Message::Suspend(reason as u8)).is_ok()
            {
                // Give this worker one short chance to deliver SUSPEND before
                // closing the socket. The local lease has already been revoked.
                connection
                    .transport
                    .await_peer_close(Duration::from_millis(40));
            }
            self.connection_closed(connection, now, Failure::Stopped);
        }
    }

    pub fn shut_down(&mut self, now: Instant) {
        self.suspended = true;
        self.disconnect(Reason::User, now);
    }
}

fn pair_outcome(result: PairResult) -> Outcome {
    match result {
        PairResult::Allowed => Outcome::Ok,
        PairResult::Denied => Outcome::Unauthorized,
        PairResult::TimedOut => Outcome::TimedOut,
        PairResult::Busy => Outcome::Busy,
        PairResult::Storage => Outcome::Storage,
    }
}

#[cfg(test)]
mod tests;
