//! Input lease state and platform acknowledgements.

use super::{
    Command, Connection, Engine, Event, Failure, InputMode, Outcome, PlatformAction,
    PlatformResult, Ticket,
};
use crate::{
    config::Role,
    input::{InputQueue, Pressed, RELIABLE_LIMIT, RELIABLE_MAX_AGE},
    wire::{Input, Message, Reason},
};
use std::{
    collections::VecDeque,
    time::{Duration, Instant},
};
use uuid::Uuid;

const LEASE_TIMEOUT: Duration = Duration::from_millis(1500);
const PLATFORM_TIMEOUT: Duration = Duration::from_millis(100);
const RELEASE_RETRY: Duration = Duration::from_millis(250);
const MAX_WAITERS: usize = 16;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Phase {
    AwaitReady,
    Capturing(Ticket),
    AwaitAck,
    Preparing(Ticket),
    AwaitActivate,
    Remote,
    Receiving,
}

struct Injection {
    ticket: Ticket,
    input: Input,
    deadline: Instant,
}

pub(super) struct Lease {
    pub(super) peer: Uuid,
    pub(super) conn: u64,
    pub(super) generation: u64,
    pub(super) epoch: u32,
    edge: u8,
    pub(super) request: u64,
    phase: Phase,
    deadline: Instant,
    pressed: Pressed,
    outbound: InputQueue,
    incoming: VecDeque<(Instant, Input)>,
    inflight: Option<Injection>,
}

impl Lease {
    pub fn mode(&self) -> InputMode {
        let (peer, epoch) = (self.peer, self.epoch);
        match self.phase {
            Phase::Remote => InputMode::Remote { peer, epoch },
            Phase::Receiving => InputMode::Receiving { peer, epoch },
            _ => InputMode::Transitioning { peer, epoch },
        }
    }

    fn captures(&self) -> bool {
        matches!(
            self.phase,
            Phase::Capturing(_) | Phase::AwaitAck | Phase::Remote
        )
    }

    fn controller(&self) -> bool {
        matches!(
            self.phase,
            Phase::AwaitReady | Phase::Capturing(_) | Phase::AwaitAck | Phase::Remote
        )
    }
}

pub(super) struct Debt {
    conn: u64,
    generation: u64,
    epoch: u32,
    pressed: Pressed,
    inflight: Option<Injection>,
    retry: Instant,
    reported: bool,
}

impl Engine {
    pub fn platform_changed(
        &mut self,
        ready: bool,
        can_capture: bool,
        screen_gen: u32,
        now: Instant,
    ) {
        let display_changed = screen_gen != self.screen_gen;
        let should_return = self.lease.as_ref().is_some_and(|lease| {
            display_changed
                || if lease.controller() {
                    !can_capture
                } else {
                    !ready
                }
        });
        self.local_ready = ready;
        self.local_control = can_capture;
        self.screen_gen = screen_gen;
        if should_return {
            self.end_lease(
                if display_changed {
                    Reason::Display
                } else {
                    Reason::Desktop
                },
                now,
                true,
            );
        }
        for connection in &self.links {
            if connection.ready_since.is_some() {
                let _ = self.send_readiness(connection);
            }
        }
    }

    pub(super) fn send_readiness(&self, connection: &Connection) -> Result<(), Failure> {
        let available =
            self.config.role == Role::Receiver && self.local_ready && self.debt.is_none();
        connection.send(
            0,
            Message::ReadyState {
                state: u8::from(available),
                screen_gen: self.screen_gen,
                reason: if available {
                    Reason::Normal as u8
                } else {
                    Reason::Desktop as u8
                },
            },
        )
    }

    pub(super) fn switch(
        &mut self,
        request: u64,
        target: Uuid,
        edge: u8,
        position: u16,
        now: Instant,
    ) -> Outcome {
        if edge > 4 {
            return Outcome::Invalid;
        }
        if self.config.role != Role::Controller || !self.local_control || self.restoring.is_some() {
            return Outcome::Platform;
        }
        if let Some(lease) = &self.lease {
            return if lease.peer == target && lease.phase == Phase::Remote {
                self.complete(request, Outcome::Ok);
                Outcome::Ok
            } else {
                Outcome::Busy
            };
        }
        let Some(connection) = self
            .links
            .iter_mut()
            .find(|link| link.peer() == Some(target) && link.ready_since.is_some())
        else {
            return Outcome::Offline;
        };
        let Some(ready) = connection.ready.filter(|ready| ready.available) else {
            return Outcome::Platform;
        };
        if connection.awaiting_release.is_some() {
            return Outcome::Busy;
        }
        let Some(epoch) = connection.max_epoch.checked_add(1) else {
            connection.transport.cancel();
            return Outcome::Transport;
        };
        if connection
            .send(
                epoch,
                Message::Enter {
                    edge,
                    position,
                    screen_gen: ready.screen_gen,
                },
            )
            .is_err()
        {
            connection.transport.cancel();
            return Outcome::Transport;
        }
        connection.max_epoch = epoch;
        let conn = connection.id;
        let generation = self.id();
        self.remote_release = None;
        self.lease = Some(Lease {
            peer: target,
            conn,
            generation,
            epoch,
            edge,
            phase: Phase::AwaitReady,
            request,
            deadline: now + LEASE_TIMEOUT,
            pressed: Pressed::default(),
            outbound: InputQueue::default(),
            incoming: VecDeque::new(),
            inflight: None,
        });
        Outcome::Ok
    }

    pub(super) fn receive_session(
        &mut self,
        connection: &mut Connection,
        epoch: u32,
        message: Message,
        now: Instant,
    ) -> Result<(), Failure> {
        if connection.ready_since.is_none() {
            return Err(Failure::Protocol);
        }
        match message {
            Message::ReadyState {
                state, screen_gen, ..
            } => {
                let changed = connection
                    .ready
                    .is_some_and(|previous| previous.screen_gen != screen_gen);
                connection.ready = Some(super::RemoteReady {
                    available: state == 1,
                    screen_gen,
                });
                if self.config.role == Role::Controller
                    && (state != 1 || changed)
                    && self
                        .lease
                        .as_ref()
                        .is_some_and(|lease| lease.conn == connection.id)
                {
                    let reason = if changed {
                        Reason::Display
                    } else {
                        Reason::Desktop
                    };
                    let epoch = self.lease.as_ref().map_or(0, |lease| lease.epoch);
                    self.end_lease(reason, now, false);
                    connection.awaiting_release = Some((epoch, now + LEASE_TIMEOUT));
                    connection.send(epoch, Message::Leave(reason as u8))?;
                }
                return Ok(());
            }
            Message::Suspend(_) => return Err(Failure::Stopped),
            Message::Enter {
                edge,
                position,
                screen_gen,
            } => {
                return self.enter(connection, epoch, edge, position, screen_gen, now);
            }
            // M1 neither emits nor advertises non-dialer epochs.
            Message::EpochRequest(_) | Message::EpochGrant { .. } => return Err(Failure::Protocol),
            _ => {}
        }
        if epoch == 0 || epoch > connection.max_epoch {
            return Err(Failure::Protocol);
        }
        if let Message::Released(status) = message {
            if self.config.role != Role::Controller {
                return Err(Failure::Protocol);
            }
            if connection
                .awaiting_release
                .is_some_and(|(wanted, _)| wanted == epoch)
            {
                // Status 1 is a paused remote, not permission for a fresh lease.
                if status == 0 {
                    connection.awaiting_release = None;
                    self.remote_release = Some(true);
                } else if let Some(ready) = &mut connection.ready {
                    ready.available = false;
                }
            }
            return Ok(());
        }
        let active = self
            .lease
            .as_ref()
            .is_some_and(|lease| lease.conn == connection.id && lease.epoch == epoch);
        if !active {
            return match message {
                Message::Leave(_) | Message::ReleaseAll(_)
                    if self.config.role == Role::Receiver =>
                {
                    if !self
                        .debt
                        .as_ref()
                        .is_some_and(|debt| debt.conn == connection.id && debt.epoch == epoch)
                    {
                        connection.send(epoch, Message::Released(0))?;
                    }
                    Ok(())
                }
                Message::Input(_) if self.config.role == Role::Receiver => Ok(()),
                Message::EnterReady(_) | Message::ActiveAck | Message::EdgeReturn { .. }
                    if self.config.role == Role::Controller =>
                {
                    Ok(())
                }
                _ => Err(Failure::Protocol),
            };
        }
        match message {
            Message::Leave(_) | Message::ReleaseAll(_) if self.config.role == Role::Receiver => {
                self.end_lease(Reason::User, now, false);
                // Keep the connection and emit RELEASED from the debt state,
                // after the platform has acknowledged each key/button up.
                Ok(())
            }
            Message::EdgeReturn { edge, position } if self.config.role == Role::Controller => {
                let lease = self.lease.as_ref().ok_or(Failure::Protocol)?;
                if lease.phase != Phase::Remote || (lease.edge != 4 && lease.edge != edge) {
                    return Err(Failure::Protocol);
                }
                self.end_lease_at(Reason::User, now, false, Some(position));
                connection.awaiting_release = Some((epoch, now + LEASE_TIMEOUT));
                connection.send(epoch, Message::ReleaseAll(Reason::User as u8))
            }
            Message::EnterReady(result) if self.config.role == Role::Controller => {
                let lease = self
                    .lease
                    .as_ref()
                    .filter(|lease| lease.phase == Phase::AwaitReady)
                    .ok_or(Failure::Protocol)?;
                if result != 0 {
                    let request = lease.request;
                    self.lease = None;
                    self.complete(
                        request,
                        if result == 1 {
                            Outcome::Busy
                        } else {
                            Outcome::Platform
                        },
                    );
                    return Ok(());
                }
                let ticket = self.ticket(lease.generation, epoch);
                self.emit(Event::Platform {
                    ticket,
                    action: PlatformAction::AcquireCapture,
                })?;
                if let Some(lease) = &mut self.lease {
                    lease.phase = Phase::Capturing(ticket);
                }
                Ok(())
            }
            Message::Activate if self.config.role == Role::Receiver => {
                let lease = self
                    .lease
                    .as_mut()
                    .filter(|lease| lease.phase == Phase::AwaitActivate && now < lease.deadline)
                    .ok_or(Failure::Protocol)?;
                if !self.local_ready {
                    return Err(Failure::Stopped);
                }
                lease.phase = Phase::Receiving;
                connection.send(epoch, Message::ActiveAck)
            }
            Message::ActiveAck if self.config.role == Role::Controller => {
                let lease = self
                    .lease
                    .as_mut()
                    .filter(|lease| lease.phase == Phase::AwaitAck && now < lease.deadline)
                    .ok_or(Failure::Protocol)?;
                lease.phase = Phase::Remote;
                let request = std::mem::take(&mut lease.request);
                self.complete(request, Outcome::Ok);
                Ok(())
            }
            Message::Input(input) if self.config.role == Role::Receiver => {
                let lease = self
                    .lease
                    .as_mut()
                    .filter(|lease| lease.phase == Phase::Receiving)
                    .ok_or(Failure::Protocol)?;
                if !self.local_ready {
                    return Err(Failure::Stopped);
                }
                if lease.incoming.len() >= RELIABLE_LIMIT {
                    return Err(Failure::Overload);
                }
                lease.incoming.push_back((now, input));
                Ok(())
            }
            _ => Err(Failure::Protocol),
        }
    }

    fn enter(
        &mut self,
        connection: &mut Connection,
        epoch: u32,
        edge: u8,
        position: u16,
        screen_gen: u32,
        now: Instant,
    ) -> Result<(), Failure> {
        if self.config.role != Role::Receiver || connection.intent.is_some() {
            return Err(Failure::Protocol);
        }
        if connection.max_epoch.checked_add(1) != Some(epoch) {
            return Err(Failure::Protocol);
        }
        connection.max_epoch = epoch;
        let result = if self.lease.is_some() || self.debt.is_some() {
            1
        } else if !self.local_ready {
            2
        } else if self.screen_gen != screen_gen {
            3
        } else {
            0
        };
        if result != 0 {
            return connection.send(epoch, Message::EnterReady(result));
        }
        let generation = self.id();
        let ticket = self.ticket(generation, epoch);
        let peer = connection.peer().ok_or(Failure::Auth)?;
        self.emit(Event::Platform {
            ticket,
            action: PlatformAction::PrepareReceiver {
                edge,
                position,
                screen_gen,
            },
        })?;
        self.lease = Some(Lease {
            peer,
            conn: connection.id,
            generation,
            epoch,
            request: 0,
            edge,
            phase: Phase::Preparing(ticket),
            deadline: now + LEASE_TIMEOUT,
            pressed: Pressed::default(),
            outbound: InputQueue::default(),
            incoming: VecDeque::with_capacity(RELIABLE_LIMIT),
            inflight: None,
        });
        Ok(())
    }

    pub fn accept_input(&mut self, generation: u64, epoch: u32, input: Input, now: Instant) {
        let Some(lease) = self
            .lease
            .as_mut()
            .filter(|lease| lease.generation == generation && lease.epoch == epoch)
        else {
            return;
        };
        if !lease.controller() {
            return;
        }
        if lease.phase != Phase::Remote {
            if matches!(input, Input::Key { .. } | Input::Button { .. }) {
                self.end_lease(Reason::User, now, true);
            }
            return;
        }
        if lease.outbound.push(now, input).is_err() {
            self.fail_input(now);
        }
    }

    pub(crate) fn capture_generation(&self) -> u64 {
        self.lease
            .as_ref()
            .filter(|lease| lease.controller())
            .map_or(0, |lease| lease.generation)
    }

    pub fn fail_input(&mut self, now: Instant) {
        let connection = self.lease.as_ref().map(|lease| lease.conn);
        self.end_lease(Reason::Io, now, false);
        if let Some(link) = self.links.iter().find(|conn| Some(conn.id) == connection) {
            link.transport.cancel();
        }
    }

    pub fn platform_result(&mut self, result: PlatformResult, now: Instant) {
        if self.restoring == Some(result.ticket) {
            if result.ok {
                self.restoring = None;
            } else {
                self.restore_retry = Some(now + RELEASE_RETRY);
            }
            let waiters = std::mem::take(&mut self.return_waiters);
            for (request, _) in waiters {
                self.complete(
                    request,
                    if result.ok {
                        Outcome::Ok
                    } else {
                        Outcome::Platform
                    },
                );
            }
            return;
        }
        if let Some(debt) = &mut self.debt
            && debt
                .inflight
                .as_ref()
                .is_some_and(|item| item.ticket == result.ticket)
        {
            if let Some(input) = debt.inflight.take().map(|item| item.input) {
                if result.ok {
                    debt.pressed.record(input);
                } else {
                    debt.retry = now + RELEASE_RETRY;
                }
            }
            return;
        }
        let Some(lease) = &mut self.lease else {
            return;
        };
        if lease.epoch != result.ticket.epoch || lease.generation != result.ticket.generation {
            return;
        }
        let epoch = lease.epoch;
        let conn = lease.conn;
        match lease.phase {
            Phase::Capturing(ticket) if ticket == result.ticket => {
                if !result.ok || now >= lease.deadline || !self.local_control {
                    self.end_lease(Reason::Permission, now, true);
                } else {
                    lease.phase = Phase::AwaitAck;
                    self.send_or_close(conn, epoch, Message::Activate);
                }
            }
            Phase::Preparing(ticket) if ticket == result.ticket => {
                if !result.ok || now >= lease.deadline || !self.local_ready {
                    self.lease = None;
                    self.send_or_close(conn, epoch, Message::EnterReady(2));
                } else {
                    lease.phase = Phase::AwaitActivate;
                    self.send_or_close(conn, epoch, Message::EnterReady(0));
                }
            }
            Phase::Receiving
                if lease
                    .inflight
                    .as_ref()
                    .is_some_and(|item| item.ticket == result.ticket) =>
            {
                if result.ok {
                    if let Some(item) = lease.inflight.take() {
                        lease.pressed.record(item.input);
                    }
                } else {
                    self.local_ready = false;
                    self.end_lease(Reason::Injection, now, true);
                }
            }
            _ => {}
        }
    }

    pub(super) fn tick_lease(&mut self, now: Instant) {
        let waiters = std::mem::take(&mut self.return_waiters);
        for (request, deadline) in waiters {
            if now >= deadline {
                self.complete(request, Outcome::TimedOut);
            } else {
                self.return_waiters.push((request, deadline));
            }
        }
        if let Some(ticket) = self.restoring
            && self.restore_retry.is_some_and(|retry| now >= retry)
        {
            let next = self.ticket(ticket.generation, ticket.epoch);
            if self
                .emit(Event::Platform {
                    ticket: next,
                    action: PlatformAction::RestoreCapture {
                        position: self.restore_position,
                    },
                })
                .is_ok()
            {
                self.restoring = Some(next);
                self.restore_retry = Some(now + LEASE_TIMEOUT);
            }
        }
        let Some(mut lease) = self.lease.take() else {
            self.tick_debt(now);
            return;
        };
        let mut failure = None;
        match lease.phase {
            Phase::Remote => {
                for _ in 0..32 {
                    match lease.outbound.pop(now) {
                        Ok(Some(input)) if lease.pressed.permits(input) => {
                            if !self.send_or_close(lease.conn, lease.epoch, Message::Input(input)) {
                                failure = Some(Reason::Io);
                                break;
                            }
                            lease.pressed.record(input);
                        }
                        Ok(Some(_)) => {}
                        Ok(None) => break,
                        Err(_) => {
                            failure = Some(Reason::Io);
                            break;
                        }
                    }
                }
            }
            Phase::Receiving => {
                if lease
                    .inflight
                    .as_ref()
                    .is_some_and(|item| now >= item.deadline)
                    || lease
                        .incoming
                        .front()
                        .is_some_and(|(at, _)| now.duration_since(*at) > RELIABLE_MAX_AGE)
                {
                    self.local_ready = false;
                    failure = Some(Reason::Injection);
                } else if lease.inflight.is_none() {
                    while let Some((_, input)) = lease.incoming.pop_front() {
                        if !lease.pressed.permits(input) {
                            continue;
                        }
                        let ticket = self.ticket(lease.generation, lease.epoch);
                        if self
                            .emit(Event::Platform {
                                ticket,
                                action: PlatformAction::Inject(input),
                            })
                            .is_err()
                        {
                            self.local_ready = false;
                            failure = Some(Reason::Injection);
                        } else {
                            lease.inflight = Some(Injection {
                                ticket,
                                input,
                                deadline: now + PLATFORM_TIMEOUT,
                            });
                        }
                        break;
                    }
                }
            }
            _ if now >= lease.deadline => failure = Some(Reason::Timeout),
            _ => {}
        }
        let failed = lease.conn;
        self.lease = Some(lease);
        if let Some(reason) = failure {
            self.end_lease(reason, now, false);
            if let Some(link) = self.links.iter().find(|link| link.id == failed) {
                link.transport.cancel();
            }
        }
    }

    fn tick_debt(&mut self, now: Instant) {
        let Some(mut debt) = self.debt.take() else {
            return;
        };
        if debt
            .inflight
            .as_ref()
            .is_some_and(|item| now >= item.deadline)
        {
            debt.inflight = None;
            debt.retry = now + RELEASE_RETRY;
            self.local_ready = false;
        }
        if debt.inflight.is_some() {
            self.debt = Some(debt);
            return;
        }
        let next = debt.pressed.releases().next();
        if let Some(input) = next {
            if now >= debt.retry && self.local_ready {
                let ticket = self.ticket(debt.generation, debt.epoch);
                if self
                    .emit(Event::Platform {
                        ticket,
                        action: PlatformAction::Release(input),
                    })
                    .is_ok()
                {
                    debt.inflight = Some(Injection {
                        ticket,
                        input,
                        deadline: now + PLATFORM_TIMEOUT,
                    });
                }
            } else if !debt.reported {
                self.send_or_close(debt.conn, debt.epoch, Message::Released(1));
                debt.reported = true;
            }
            self.debt = Some(debt);
        } else {
            self.send_or_close(debt.conn, debt.epoch, Message::Released(0));
            for link in &self.links {
                if link.ready_since.is_some() {
                    let _ = self.send_readiness(link);
                }
            }
        }
    }

    pub(super) fn return_pending(&mut self, request: u64, now: Instant) {
        if request == 0 {
            return;
        }
        if self.return_waiters.len() >= MAX_WAITERS {
            self.complete(request, Outcome::Busy);
        } else {
            self.return_waiters.push((request, now + LEASE_TIMEOUT));
        }
    }

    pub(super) fn close_lease_for(&mut self, connection: u64, now: Instant) {
        if self
            .lease
            .as_ref()
            .is_some_and(|lease| lease.conn == connection)
        {
            self.end_lease(Reason::Io, now, false);
        }
    }

    pub(super) fn end_lease(&mut self, reason: Reason, now: Instant, notify: bool) {
        self.end_lease_at(reason, now, notify, None);
    }

    fn end_lease_at(&mut self, reason: Reason, now: Instant, notify: bool, position: Option<u16>) {
        let Some(mut lease) = self.lease.take() else {
            return;
        };
        let outcome = match reason {
            Reason::Timeout => Outcome::TimedOut,
            Reason::Permission | Reason::Desktop | Reason::Display | Reason::Injection => {
                Outcome::Platform
            }
            Reason::Io => Outcome::Transport,
            _ => Outcome::Cancelled,
        };
        self.complete(lease.request, outcome);
        if lease.controller() {
            self.remote_release = Some(false);
            if lease.captures() {
                let ticket = self.ticket(lease.generation, lease.epoch);
                self.restoring = Some(ticket);
                self.restore_position = position;
                self.restore_retry = Some(now + LEASE_TIMEOUT);
                if self
                    .emit(Event::Platform {
                        ticket,
                        action: PlatformAction::RestoreCapture {
                            position: self.restore_position,
                        },
                    })
                    .is_err()
                {
                    self.restore_retry = Some(now);
                }
            }
            lease.pressed.clear();
            if notify && let Some(link) = self.links.iter_mut().find(|link| link.id == lease.conn) {
                link.awaiting_release = Some((lease.epoch, now + LEASE_TIMEOUT));
                let release = if reason == Reason::User {
                    Message::ReleaseAll(reason as u8)
                } else {
                    Message::Leave(reason as u8)
                };
                if link.send(lease.epoch, release).is_err() {
                    link.transport.cancel();
                }
            }
        } else {
            if let Some(item) = lease.inflight {
                // The host may have injected the down just before revocation.
                // Unacknowledged ups never remove a debt.
                if matches!(
                    item.input,
                    Input::Key {
                        action: crate::wire::KeyAction::Down,
                        ..
                    } | Input::Button { down: true, .. }
                ) {
                    lease.pressed.record(item.input);
                }
            }
            self.debt = Some(Debt {
                conn: lease.conn,
                generation: lease.generation,
                epoch: lease.epoch,
                pressed: lease.pressed,
                inflight: None,
                retry: now,
                reported: false,
            });
            if notify {
                for link in &self.links {
                    if link.ready_since.is_some() {
                        let _ = self.send_readiness(link);
                    }
                }
            }
        }
    }

    pub fn edge_return(&mut self, edge: u8, position: u16, now: Instant) -> Outcome {
        let Some(lease) = self
            .lease
            .as_ref()
            .filter(|lease| lease.phase == Phase::Receiving)
        else {
            return Outcome::Offline;
        };
        if edge > 3 || (lease.edge != 4 && lease.edge != edge) {
            return Outcome::Invalid;
        }
        if self.send_or_close(
            lease.conn,
            lease.epoch,
            Message::EdgeReturn { edge, position },
        ) {
            Outcome::Ok
        } else {
            self.end_lease(Reason::Io, now, false);
            Outcome::Transport
        }
    }

    fn send_or_close(&self, conn: u64, epoch: u32, message: Message) -> bool {
        self.links
            .iter()
            .find(|link| link.id == conn)
            .is_some_and(|link| {
                if link.send(epoch, message).is_ok() {
                    true
                } else {
                    link.transport.cancel();
                    false
                }
            })
    }

    /// Delivers an emergency return even when ordinary command/input queues are full.
    pub fn emergency_return(&mut self, now: Instant) {
        self.command(0, Command::Return, now);
    }
}
