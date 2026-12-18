//! Input lease state and platform acknowledgements.

use super::{
    Command, Connection, Engine, Event, Failure, InputMode, Outcome, PlatformAction,
    PlatformResult, Ticket,
};
use crate::{
    input::{InputQueue, Pressed, RELIABLE_LIMIT, RELIABLE_MAX_AGE},
    wire::{self, Input, Message, Reason},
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
    adjacent: bool,
    edge_bands: Vec<crate::topology::EdgeBand>,
    phase: Phase,
    deadline: Instant,
    pressed: Pressed,
    outbound: InputQueue,
    incoming: VecDeque<(Instant, Input)>,
    inflight: Option<Injection>,
}

impl Lease {
    fn enqueue(&mut self, now: Instant, input: Input) -> Result<(), Failure> {
        // The injector is serial. Collapse only adjacent motion; never cross
        // a button, key or scroll boundary or extend a reliable event's age.
        if let Input::Move { dx, dy } = input
            && let Some((_, Input::Move { dx: x, dy: y })) = self.incoming.back_mut()
        {
            *x = x.saturating_add(dx);
            *y = y.saturating_add(dy);
            return Ok(());
        }
        if self.incoming.len() >= RELIABLE_LIMIT {
            return Err(Failure::Overload);
        }
        self.incoming.push_back((now, input));
        Ok(())
    }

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

pub(super) struct EpochRequest {
    conn: u64,
    token: u64,
    intent: SwitchRequest,
}

impl EpochRequest {
    pub(super) fn target(&self) -> Uuid {
        self.intent.target
    }
}

struct SwitchRequest {
    id: u64,
    target: Uuid,
    edge: u8,
    position: u16,
    deadline: Instant,
    adjacent: bool,
}

pub(super) struct Handoff {
    request: SwitchRequest,
    source: (u64, u32),
    destination: u64,
    released: bool,
}

impl Handoff {
    pub(super) fn target(&self) -> Uuid {
        self.request.target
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
    pub(super) fn receiver_input_pending(&self) -> bool {
        self.debt.is_some() || self.lease.as_ref().is_some_and(|lease| !lease.controller())
    }

    /// An injection failure or timeout invalidates the last platform report.
    /// Hosts must re-probe the injector even when the desktop hasn't changed.
    pub fn receiver_platform_ready(&self) -> bool {
        self.local_ready
    }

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
        if display_changed
            && self
                .local_screen
                .is_some_and(|info| info.screen_gen != screen_gen)
        {
            self.local_screen = None;
        }
        if display_changed || !can_capture {
            self.cancel_handoff(None, Outcome::Platform);
            self.cancel_epoch_request(None, Outcome::Platform);
        }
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

    pub fn screen_changed(&mut self, info: wire::ScreenInfo) {
        if !info.valid() || info.screen_gen != self.screen_gen {
            return;
        }
        self.local_screen = Some(info);
        for connection in &self.links {
            if connection.ready_since.is_some()
                && connection.supports(wire::SCREEN_INFO)
                && self.receive_allowed(connection)
            {
                let _ = connection.send(
                    0,
                    Message::ScreenInfo(info.for_peer(connection.supports(wire::SCREEN_NAME))),
                );
            }
        }
    }

    pub(super) fn send_readiness(&self, connection: &Connection) -> Result<(), Failure> {
        let can_receive = self.receive_allowed(connection);
        let available =
            can_receive && self.local_ready && self.debt.is_none() && self.restoring.is_none();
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
        )?;
        if can_receive
            && connection.supports(wire::SCREEN_INFO)
            && let Some(info) = self.local_screen
        {
            connection.send(
                0,
                Message::ScreenInfo(info.for_peer(connection.supports(wire::SCREEN_NAME))),
            )?;
        }
        Ok(())
    }

    pub(super) fn link_busy(&self, link: u64) -> bool {
        self.lease.as_ref().is_some_and(|lease| lease.conn == link)
            || self
                .epoch_request
                .as_ref()
                .is_some_and(|pending| pending.conn == link)
            || self.debt.as_ref().is_some_and(|debt| debt.conn == link)
            || self
                .handoff
                .as_ref()
                .is_some_and(|handoff| handoff.destination == link)
            || self.links.iter().any(|other| {
                other.id == link
                    && (other.granted_epoch.is_some() || other.awaiting_release.is_some())
            })
    }

    pub(super) fn cancel_epoch_request(&mut self, id: Option<u64>, outcome: Outcome) {
        if let Some(pending) = self
            .epoch_request
            .take_if(|pending| id.is_none_or(|id| pending.intent.id == id))
        {
            self.complete(pending.intent.id, outcome);
        }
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
        if !self.config.role.controls() || !self.local_control || self.restoring.is_some() {
            return Outcome::Platform;
        }
        if self.handoff.is_some() || self.epoch_request.is_some() || self.debt.is_some() {
            return Outcome::Busy;
        }
        if let Some(lease) = &self.lease {
            if lease.phase != Phase::Remote {
                return Outcome::Busy;
            }
            if lease.peer == target {
                self.complete(request, Outcome::Ok);
                return Outcome::Ok;
            }
        }
        let (index, ready) = match self.switch_link(target, now) {
            Ok(link) => link,
            Err(outcome) => return outcome,
        };
        let intent = SwitchRequest {
            id: request,
            target,
            edge,
            position,
            deadline: now + LEASE_TIMEOUT,
            adjacent: false,
        };
        if let Some(source) = self.lease.as_ref().map(|lease| (lease.conn, lease.epoch)) {
            let destination = self.links[index].id;
            self.end_lease(Reason::User, now, true);
            self.handoff = Some(Handoff {
                request: intent,
                source,
                destination,
                released: false,
            });
            return Outcome::Ok;
        }
        if self
            .links
            .iter()
            .any(|link| link.awaiting_release.is_some())
        {
            return Outcome::Busy;
        }
        self.start_switch(intent, index, ready)
    }

    fn switch_link(
        &self,
        target: Uuid,
        now: Instant,
    ) -> Result<(usize, super::RemoteReady), Outcome> {
        if !self
            .pins
            .get(&target)
            .is_some_and(|peer| peer.outbound_control)
        {
            return Err(Outcome::Unauthorized);
        }
        let index = self
            .links
            .iter()
            .position(|link| link.peer() == Some(target) && link.ready_since.is_some())
            .ok_or(Outcome::Offline)?;
        let connection = &self.links[index];
        if !self.capture_allowed(connection) {
            return Err(Outcome::Unauthorized);
        }
        let ready = connection
            .ready
            .filter(|ready| ready.available)
            .ok_or(Outcome::Platform)?;
        if self.competing_link(connection.id, target)
            || connection.awaiting_release.is_some()
            || connection
                .granted_epoch
                .is_some_and(|(_, until)| now < until)
        {
            return Err(Outcome::Busy);
        }
        Ok((index, ready))
    }

    fn start_switch(
        &mut self,
        intent: SwitchRequest,
        index: usize,
        ready: super::RemoteReady,
    ) -> Outcome {
        let edge = intent.edge;
        let position = intent.position;
        let connection = &self.links[index];
        let conn = connection.id;
        if !connection.dialer() {
            let token = self.id();
            let connection = &self.links[index];
            if connection.send(0, Message::EpochRequest(token)).is_err() {
                connection.transport.cancel();
                return Outcome::Transport;
            }
            self.epoch_request = Some(EpochRequest {
                conn,
                token,
                intent,
            });
            return Outcome::Ok;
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
        self.links[index].max_epoch = epoch;
        self.begin_capture(conn, epoch, intent);
        Outcome::Ok
    }

    pub(super) fn cancel_handoff(&mut self, id: Option<u64>, outcome: Outcome) {
        if let Some(handoff) = self
            .handoff
            .take_if(|handoff| id.is_none_or(|id| id == handoff.request.id))
        {
            self.complete(handoff.request.id, outcome);
        }
    }

    pub(super) fn close_handoff_for(&mut self, connection: u64, outcome: Outcome) {
        if self.handoff.as_ref().is_some_and(|handoff| {
            handoff.destination == connection
                || (!handoff.released && handoff.source.0 == connection)
        }) {
            self.cancel_handoff(None, outcome);
        }
    }

    pub(super) fn tick_handoff(&mut self, now: Instant) {
        let Some(handoff) = &self.handoff else {
            return;
        };
        if now >= handoff.request.deadline {
            self.cancel_handoff(None, Outcome::TimedOut);
            return;
        }
        if !handoff.released || self.restoring.is_some() {
            return;
        }
        let Some(mut handoff) = self.handoff.take() else {
            return;
        };
        let request = handoff.request.id;
        handoff.request.deadline = now + LEASE_TIMEOUT;
        let outcome = match self.switch_link(handoff.request.target, now) {
            Ok((index, ready)) if self.links[index].id == handoff.destination => {
                self.start_switch(handoff.request, index, ready)
            }
            Ok(_) => Outcome::Offline,
            Err(outcome) => outcome,
        };
        if outcome != Outcome::Ok {
            self.complete(request, outcome);
        }
    }

    fn begin_capture(&mut self, conn: u64, epoch: u32, intent: SwitchRequest) {
        let generation = self.id();
        self.remote_release = None;
        self.lease = Some(Lease {
            peer: intent.target,
            conn,
            generation,
            epoch,
            edge: intent.edge,
            adjacent: intent.adjacent,
            edge_bands: Vec::new(),
            phase: Phase::AwaitReady,
            request: intent.id,
            deadline: intent.deadline,
            pressed: Pressed::default(),
            outbound: InputQueue::default(),
            incoming: VecDeque::new(),
            inflight: None,
        });
    }

    fn grant_epoch(
        &mut self,
        connection: &mut Connection,
        token: u64,
        now: Instant,
    ) -> Result<(), Failure> {
        if token == 0 || !connection.dialer() || !connection.supports(wire::NON_DIALER_EPOCH) {
            return Err(Failure::Protocol);
        }
        let peer = connection.peer().ok_or(Failure::Auth)?;
        let can_grant = self.receive_allowed(connection)
            && self.local_ready
            && self.lease.is_none()
            && self.restoring.is_none()
            && self.debt.is_none()
            && self.handoff.is_none()
            && self.epoch_request.is_none()
            && self.pending_pair.is_none()
            && connection.awaiting_release.is_none()
            && !connection
                .granted_epoch
                .is_some_and(|(_, until)| now < until)
            && !self.competing_link(connection.id, peer);
        let epoch = if can_grant {
            connection
                .max_epoch
                .checked_add(1)
                .ok_or(Failure::Protocol)?
        } else {
            0
        };
        connection.send(
            0,
            Message::EpochGrant {
                request_id: token,
                granted_epoch: epoch,
            },
        )?;
        if epoch != 0 {
            connection.max_epoch = epoch;
            connection.granted_epoch = Some((epoch, now + LEASE_TIMEOUT));
        }
        Ok(())
    }

    fn accept_grant(
        &mut self,
        connection: &mut Connection,
        token: u64,
        epoch: u32,
        now: Instant,
    ) -> Result<(), Failure> {
        if token == 0 || connection.dialer() || !connection.supports(wire::NON_DIALER_EPOCH) {
            return Err(Failure::Protocol);
        }
        if epoch != 0 {
            if connection.max_epoch.checked_add(1) != Some(epoch) {
                return Err(Failure::Protocol);
            }
            connection.max_epoch = epoch;
        }
        let Some(pending) = self
            .epoch_request
            .take_if(|p| p.token == token && p.conn == connection.id)
        else {
            return Ok(());
        };
        let peer = connection.peer().ok_or(Failure::Auth)?;
        let intent = pending.intent;
        if epoch == 0
            || self.lease.is_some()
            || self.debt.is_some()
            || self.restoring.is_some()
            || self.competing_link(connection.id, peer)
        {
            self.complete(intent.id, Outcome::Busy);
        } else if now >= intent.deadline {
            self.complete(intent.id, Outcome::TimedOut);
        } else if let Some(ready) = connection.ready.filter(|ready| ready.available)
            && self.local_control
            && self.capture_allowed(connection)
        {
            if let Err(error) = connection.send(
                epoch,
                Message::Enter {
                    edge: intent.edge,
                    position: intent.position,
                    screen_gen: ready.screen_gen,
                },
            ) {
                self.complete(intent.id, Outcome::Transport);
                return Err(error);
            }
            self.begin_capture(connection.id, epoch, intent);
        } else {
            self.complete(intent.id, Outcome::Platform);
        }
        Ok(())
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
        if matches!(message, Message::Input(Input::MouseWheel { .. }))
            && !connection.supports(wire::MOUSE_WHEEL)
        {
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
                if changed {
                    connection.peer_screen = None;
                }
                if (state != 1 || changed)
                    && self
                        .lease
                        .as_ref()
                        .is_some_and(|lease| lease.conn == connection.id && lease.controller())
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
            Message::EpochRequest(token) => return self.grant_epoch(connection, token, now),
            Message::EpochGrant {
                request_id,
                granted_epoch,
            } => return self.accept_grant(connection, request_id, granted_epoch, now),
            Message::ScreenInfo(info) => {
                if !connection.supports(wire::SCREEN_INFO)
                    || (info.display_name.is_some() && !connection.supports(wire::SCREEN_NAME))
                {
                    return Err(Failure::Protocol);
                }
                if self.capture_allowed(connection)
                    && connection
                        .ready
                        .is_some_and(|ready| ready.screen_gen == info.screen_gen)
                {
                    connection.peer_screen = Some(info);
                }
                return Ok(());
            }
            _ => {}
        }
        if epoch == 0 || epoch > connection.max_epoch {
            return Err(Failure::Protocol);
        }
        if let Message::Released(status) = message {
            if !self.capture_allowed(connection) {
                return Err(Failure::Protocol);
            }
            if connection
                .awaiting_release
                .is_some_and(|(wanted, _)| wanted == epoch)
            {
                // Status 1 is a paused remote, not permission for a fresh lease.
                if status == 0 {
                    connection.awaiting_release = None;
                    if self.remote_release == Some((connection.id, epoch, false)) {
                        self.remote_release = Some((connection.id, epoch, true));
                    }
                    if let Some(handoff) = self
                        .handoff
                        .as_mut()
                        .filter(|h| h.source == (connection.id, epoch))
                    {
                        handoff.released = true;
                    }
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
                Message::Leave(_)
                    if connection.supports(wire::RECEIVER_LEAVE)
                        && self.capture_allowed(connection)
                        && (!self.receive_allowed(connection)
                            || connection
                                .awaiting_release
                                .is_some_and(|(wanted, _)| wanted == epoch)) =>
                {
                    Ok(())
                }
                Message::Leave(_) | Message::ReleaseAll(_) if self.receive_allowed(connection) => {
                    if !self
                        .debt
                        .as_ref()
                        .is_some_and(|debt| debt.conn == connection.id && debt.epoch == epoch)
                    {
                        connection.send(epoch, Message::Released(0))?;
                    }
                    Ok(())
                }
                Message::Input(_) if self.receive_allowed(connection) => Ok(()),
                Message::EnterReady(_) | Message::ActiveAck | Message::EdgeReturn { .. }
                    if self.capture_allowed(connection) =>
                {
                    Ok(())
                }
                _ => Err(Failure::Protocol),
            };
        }
        let controller = self.lease.as_ref().is_some_and(Lease::controller);
        match message {
            Message::Leave(_) if controller && connection.supports(wire::RECEIVER_LEAVE) => {
                self.end_lease(Reason::User, now, false);
                connection.awaiting_release = Some((epoch, now + LEASE_TIMEOUT));
                Ok(())
            }
            Message::Leave(_) | Message::ReleaseAll(_) if !controller => {
                self.end_lease(Reason::User, now, false);
                // Keep the connection and emit RELEASED from the debt state,
                // after the platform has acknowledged each key/button up.
                Ok(())
            }
            Message::EdgeReturn { edge, position } if controller => {
                self.handle_edge_return(connection, epoch, edge, position, now)
            }
            Message::EdgeSetup(bands) if !controller && connection.supports(wire::EDGE_REPORT) => {
                let lease = self
                    .lease
                    .as_mut()
                    .filter(|lease| {
                        lease.phase == Phase::AwaitActivate && lease.edge_bands.is_empty()
                    })
                    .ok_or(Failure::Protocol)?;
                lease.edge_bands.clone_from(&bands);
                let generation = lease.generation;
                let ticket = self.ticket(generation, epoch);
                self.emit(Event::Platform {
                    ticket,
                    action: PlatformAction::ReceiveEdges(bands),
                })
            }
            Message::EnterReady(result) if controller => {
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
                let action = if lease.adjacent {
                    PlatformAction::AcquireAdjacent { peer: lease.peer }
                } else {
                    PlatformAction::AcquireCapture
                };
                let ticket = self.ticket(lease.generation, epoch);
                self.emit(Event::Platform { ticket, action })?;
                if let Some(lease) = &mut self.lease {
                    lease.phase = Phase::Capturing(ticket);
                }
                Ok(())
            }
            Message::Activate if !controller => {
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
            Message::ActiveAck if controller => {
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
            Message::Input(input) if !controller => {
                let lease = self
                    .lease
                    .as_mut()
                    .filter(|lease| lease.phase == Phase::Receiving)
                    .ok_or(Failure::Protocol)?;
                if !self.local_ready {
                    return Err(Failure::Stopped);
                }
                lease.enqueue(now, input)
            }
            _ => Err(Failure::Protocol),
        }
    }

    fn handle_edge_return(
        &mut self,
        connection: &mut Connection,
        epoch: u32,
        edge: u8,
        position: u16,
        now: Instant,
    ) -> Result<(), Failure> {
        use crate::{
            config::Side,
            topology::{PRIMARY_DISPLAY, peer_id, valid_display},
        };
        let lease = self
            .lease
            .as_ref()
            .filter(|lease| lease.phase == Phase::Remote)
            .ok_or(Failure::Protocol)?;
        let mut destination = None;
        let mut handoff = None;
        let legacy = lease.edge_bands.is_empty();
        if legacy {
            if lease.edge != 4 && lease.edge != edge {
                return Err(Failure::Protocol);
            }
            // Legacy receivers still return on their entry edge. If that
            // interval has a local destination, map it across the saved seam.
            if let Some(side) = Side::from_edge(edge)
                && let Some(mut mapped) =
                    self.config
                        .topology
                        .route(&format!("peer:{}", lease.peer), side, position)
                && valid_display(&mapped.node)
            {
                if mapped.node == PRIMARY_DISPLAY
                    && let Some(primary) = &self.primary_display
                {
                    mapped.node.clone_from(primary);
                }
                if self.displays.contains(&mapped.node) {
                    destination = Some(mapped);
                }
            }
        } else {
            let side = Side::from_edge(edge).ok_or(Failure::Protocol)?;
            let node = format!("peer:{}", lease.peer);
            let Some(mut mapped) = self.config.topology.route(&node, side, position) else {
                return Ok(()); // A sample outside a configured interval cannot change ownership.
            };
            if let Some(target) = peer_id(&mapped.node) {
                if let Ok((index, _)) = self.switch_link(target, now) {
                    handoff = Some(Handoff {
                        request: SwitchRequest {
                            id: 0,
                            target,
                            edge: mapped.side.edge(),
                            position: mapped.position,
                            deadline: now + LEASE_TIMEOUT,
                            adjacent: true,
                        },
                        source: (connection.id, epoch),
                        destination: self.links[index].id,
                        released: false,
                    });
                } else {
                    return Ok(());
                }
            } else if valid_display(&mapped.node) {
                if mapped.node == PRIMARY_DISPLAY
                    && let Some(primary) = &self.primary_display
                {
                    mapped.node.clone_from(primary);
                }
                if !self.displays.contains(&mapped.node) {
                    return Ok(());
                }
                destination = Some(mapped);
            }
        }
        self.end_lease_at(
            Reason::User,
            now,
            false,
            legacy.then_some(position),
            destination,
        );
        self.handoff = handoff;
        connection.awaiting_release = Some((epoch, now + LEASE_TIMEOUT));
        connection.send(epoch, Message::ReleaseAll(Reason::User as u8))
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
        if !self.receive_allowed(connection) {
            return Err(Failure::Auth);
        }
        if connection.dialer() {
            match connection.granted_epoch.take() {
                Some((granted, until)) if granted == epoch && now < until => {}
                Some((granted, _)) if granted == epoch => {
                    return connection.send(epoch, Message::EnterReady(1));
                }
                previous => {
                    connection.granted_epoch = previous;
                    if epoch <= connection.max_epoch {
                        return Ok(());
                    }
                    return Err(Failure::Protocol);
                }
            }
        } else {
            if connection.max_epoch.checked_add(1) != Some(epoch) {
                return Err(Failure::Protocol);
            }
            connection.max_epoch = epoch;
            if self
                .epoch_request
                .as_ref()
                .is_some_and(|pending| pending.conn == connection.id)
            {
                self.cancel_epoch_request(None, Outcome::Busy);
            }
        }
        let peer = connection.peer().ok_or(Failure::Auth)?;
        let result = if self.lease.is_some()
            || self.debt.is_some()
            || self.restoring.is_some()
            || self.handoff.is_some()
            || self.epoch_request.is_some()
            || self.pending_pair.is_some()
            || self.competing_link(connection.id, peer)
        {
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
            adjacent: false,
            edge_bands: Vec::new(),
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

    pub(crate) fn capture_deadline(&self, ticket: Ticket) -> Option<Instant> {
        self.lease
            .as_ref()
            .filter(|lease| lease.phase == Phase::Capturing(ticket))
            .map(|lease| lease.deadline)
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
                self.cancel_handoff(None, Outcome::Platform);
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
                    let enhanced = self
                        .links
                        .iter()
                        .any(|link| link.id == conn && link.supports(wire::EDGE_REPORT));
                    let bands = if enhanced {
                        self.config.topology.bands(&format!("peer:{}", lease.peer))
                    } else {
                        Vec::new()
                    };
                    lease.edge_bands.clone_from(&bands);
                    if bands.is_empty()
                        || self.send_or_close(conn, epoch, Message::EdgeSetup(bands))
                    {
                        self.send_or_close(conn, epoch, Message::Activate);
                    }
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
        if self
            .epoch_request
            .as_ref()
            .is_some_and(|pending| now >= pending.intent.deadline)
        {
            self.cancel_epoch_request(None, Outcome::TimedOut);
        }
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
                    action: self.restore_destination.clone().map_or(
                        PlatformAction::RestoreCapture {
                            position: self.restore_position,
                        },
                        PlatformAction::RestoreDisplay,
                    ),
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
            if reason == Reason::Injection {
                // Revoke stale input, but retain the authenticated transport.
                // READY(false) asks the controller to stop; RELEASED follows
                // only after every potentially injected press is balanced.
                self.end_lease(reason, now, true);
                return;
            }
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
            .epoch_request
            .as_ref()
            .is_some_and(|pending| pending.conn == connection)
        {
            self.cancel_epoch_request(None, Outcome::Transport);
        }
        if self
            .lease
            .as_ref()
            .is_some_and(|lease| lease.conn == connection)
        {
            self.end_lease(Reason::Io, now, false);
        }
    }

    pub(super) fn end_lease(&mut self, reason: Reason, now: Instant, notify: bool) {
        self.cancel_handoff(None, Outcome::Cancelled);
        self.cancel_epoch_request(None, Outcome::Cancelled);
        self.end_lease_at(reason, now, notify, None, None);
    }

    fn end_lease_at(
        &mut self,
        reason: Reason,
        now: Instant,
        notify: bool,
        position: Option<u16>,
        destination: Option<crate::topology::Destination>,
    ) {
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
            self.remote_release = Some((lease.conn, lease.epoch, false));
            if lease.captures() {
                let ticket = self.ticket(lease.generation, lease.epoch);
                self.restoring = Some(ticket);
                self.restore_position = position;
                self.restore_destination = destination;
                self.restore_retry = Some(now + LEASE_TIMEOUT);
                if self
                    .emit(Event::Platform {
                        ticket,
                        action: self.restore_destination.clone().map_or(
                            PlatformAction::RestoreCapture {
                                position: self.restore_position,
                            },
                            PlatformAction::RestoreDisplay,
                        ),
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

    /// Nonzero only for an activated receiver. Generations are unique within this engine.
    pub fn receiving_generation(&self) -> u64 {
        self.lease
            .as_ref()
            .filter(|l| l.phase == Phase::Receiving)
            .map_or(0, |l| l.generation)
    }

    pub fn local_yield(&mut self, generation: u64, now: Instant) -> bool {
        let Some(lease) = self
            .lease
            .as_ref()
            .filter(|l| l.phase == Phase::Receiving && l.generation == generation)
        else {
            return false;
        };
        let (conn, epoch) = (lease.conn, lease.epoch);
        if self
            .links
            .iter()
            .any(|l| l.id == conn && l.supports(wire::RECEIVER_LEAVE))
        {
            self.send_or_close(conn, epoch, Message::Leave(Reason::User as u8));
        }
        // READY(false) also makes legacy controllers release. RELEASED follows
        // only after the platform acknowledges every outstanding up.
        self.end_lease(Reason::User, now, true);
        true
    }

    pub fn edge_return_for(
        &mut self,
        generation: u64,
        epoch: u32,
        edge: u8,
        position: u16,
        now: Instant,
    ) -> Outcome {
        if !self
            .lease
            .as_ref()
            .is_some_and(|lease| lease.generation == generation && lease.epoch == epoch)
        {
            return Outcome::Offline;
        }
        self.edge_return(edge, position, now)
    }

    pub fn edge_return(&mut self, edge: u8, position: u16, now: Instant) -> Outcome {
        let Some(lease) = self
            .lease
            .as_ref()
            .filter(|lease| lease.phase == Phase::Receiving)
        else {
            return Outcome::Offline;
        };
        if edge > 3
            || if lease.edge_bands.is_empty() {
                lease.edge != 4 && lease.edge != edge
            } else {
                !lease.edge_bands.iter().any(|band| {
                    band.edge == edge && (band.span[0]..=band.span[1]).contains(&position)
                })
            }
        {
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
