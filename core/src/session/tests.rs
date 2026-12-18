use super::*;
use crate::config::Role;

struct TestMachine {
    engine: Engine,
    id: Uuid,
    pin: Fingerprint,
    trust: PathBuf,
    events: Vec<Event>,
    injected: Vec<Input>,
    released: Vec<Input>,
    _dir: tempfile::TempDir,
}

impl TestMachine {
    fn new(role: Role) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let trust = dir.path().join("trust.json");
        let identity = Identity::generate().unwrap();
        let id = identity.id();
        let pin = identity.fingerprint();
        let config = Config {
            enabled: true,
            role,
            device_name: role.name().into(),
            discovery: crate::config::DiscoverySettings { mdns: false },
            ..Config::default()
        };
        let mut engine = Engine::new(
            config,
            identity,
            TrustStore::new(trust.clone()),
            None,
            Some("127.0.0.1:0".parse().unwrap()),
        )
        .unwrap();
        engine.platform_changed(role.receives(), role.controls(), 1, Instant::now());
        Self {
            engine,
            id,
            pin,
            trust,
            events: Vec::new(),
            injected: Vec::new(),
            released: Vec::new(),
            _dir: dir,
        }
    }

    fn endpoint(&self) -> Endpoint {
        Endpoint::Ip(self.engine.listening().unwrap())
    }

    fn pump(&mut self) {
        let now = Instant::now();
        self.engine.tick(now);
        while let Some(event) = self.engine.pop_event() {
            if let Event::Platform { ticket, ref action } = event {
                match *action {
                    PlatformAction::Inject(input) => self.injected.push(input),
                    PlatformAction::Release(input) => self.released.push(input),
                    _ => {}
                }
                self.engine
                    .platform_result(PlatformResult { ticket, ok: true }, now);
            }
            self.events.push(event);
        }
    }

    fn complete(&self, id: u64) -> Option<Outcome> {
        self.events.iter().find_map(|event| match event {
            Event::Complete { request, outcome } if *request == id => Some(*outcome),
            _ => None,
        })
    }

    fn pair_id(&self) -> Option<Uuid> {
        self.events.iter().rev().find_map(|event| match event {
            Event::PairPrompt(prompt) if prompt.incoming => Some(prompt.id),
            _ => None,
        })
    }
}

fn pump_until(
    left: &mut TestMachine,
    right: &mut TestMachine,
    until: impl Fn(&TestMachine, &TestMachine) -> bool,
) {
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        left.pump();
        right.pump();
        if until(left, right) {
            return;
        }
        assert!(
            Instant::now() < deadline,
            "left {:?}, right {:?}, events {:?} / {:?}",
            left.engine.snapshot(),
            right.engine.snapshot(),
            left.events,
            right.events
        );
        thread::sleep(Duration::from_millis(2));
    }
}

fn begin_pair(left: &mut TestMachine, right: &mut TestMachine) -> Uuid {
    left.engine.command(
        1,
        Command::Pair {
            endpoint: right.endpoint(),
            expected: Some(right.id),
        },
        Instant::now(),
    );
    pump_until(left, right, |_, right| right.pair_id().is_some());
    right.pair_id().unwrap()
}

fn pair_and_ready() -> (TestMachine, TestMachine) {
    let mut left = TestMachine::new(Role::Controller);
    let mut right = TestMachine::new(Role::Receiver);
    let id = begin_pair(&mut left, &mut right);
    right
        .engine
        .command(2, Command::Approve { id, allow: true }, Instant::now());
    pump_until(&mut left, &mut right, |left, right| {
        left.complete(1) == Some(Outcome::Ok)
            && right.complete(2) == Some(Outcome::Ok)
            && left.engine.snapshot().peer_ready
            && right.engine.snapshot().state == SessionState::Ready
    });
    assert_eq!(left.engine.peers()[&right.id].leaf_sha256, right.pin);
    assert_eq!(right.engine.peers()[&left.id].leaf_sha256, left.pin);
    (left, right)
}

#[test]
fn allows_then_switches_releases_on_disconnect_and_reconnects_ready_only() {
    let (mut left, mut right) = pair_and_ready();
    left.engine.command(
        3,
        Command::Switch {
            target: right.id,
            edge: 0,
            position: 300,
        },
        Instant::now(),
    );
    pump_until(&mut left, &mut right, |left, right| {
        left.complete(3) == Some(Outcome::Ok)
            && matches!(right.engine.snapshot().input, InputMode::Receiving { .. })
    });
    let snap = left.engine.snapshot();
    let InputMode::Remote { epoch, .. } = snap.input else {
        panic!("missing active lease");
    };
    let down = Input::Key {
        page: wire::HID_KEYBOARD,
        usage: 0xe4,
        action: wire::KeyAction::Down,
    };
    let up = Input::Key {
        action: wire::KeyAction::Up,
        page: wire::HID_KEYBOARD,
        usage: 0xe4,
    };
    left.engine
        .accept_input(snap.generation, epoch, down, Instant::now());
    pump_until(&mut left, &mut right, |_, right| right.injected == [down]);
    left.engine
        .command(4, Command::NetworkChanged, Instant::now());
    pump_until(&mut left, &mut right, |left, right| {
        right.released == [up]
            && left.engine.snapshot().peer_ready
            && left.engine.snapshot().input == InputMode::Local
            && right.engine.snapshot().input == InputMode::Local
    });
    left.engine
        .accept_input(snap.generation, epoch, down, Instant::now());
    for _ in 0..10 {
        left.pump();
        right.pump();
    }
    assert_eq!(right.injected, [down]);
    assert_eq!(right.released, [up]);

    left.engine.command(
        5,
        Command::Switch {
            target: right.id,
            edge: 0,
            position: 300,
        },
        Instant::now(),
    );
    pump_until(&mut left, &mut right, |left, _| {
        left.complete(5) == Some(Outcome::Ok)
    });
    let Snapshot {
        generation,
        input: InputMode::Remote { epoch, .. },
        ..
    } = left.engine.snapshot()
    else {
        panic!("missing second lease");
    };
    left.engine
        .accept_input(generation, epoch, down, Instant::now());
    let option_down = Input::Key {
        page: wire::HID_KEYBOARD,
        usage: 0xe2,
        action: wire::KeyAction::Down,
    };
    let option_up = Input::Key {
        page: wire::HID_KEYBOARD,
        usage: 0xe2,
        action: wire::KeyAction::Up,
    };
    left.engine
        .accept_input(generation, epoch, option_down, Instant::now());
    pump_until(&mut left, &mut right, |_, right| {
        right.injected == [down, down, option_down]
    });
    left.engine.command(6, Command::Return, Instant::now());
    pump_until(&mut left, &mut right, |left, right| {
        left.complete(6) == Some(Outcome::Ok)
            && left.engine.snapshot().input == InputMode::Local
            && left.engine.snapshot().remote_release == "confirmed"
            && right.released.len() == 3
    });
    assert!(right.released[1..].contains(&up) && right.released[1..].contains(&option_up));
    assert_eq!(left.engine.snapshot().state, SessionState::Ready);
    assert_eq!(right.engine.snapshot().state, SessionState::Ready);
}

#[test]
fn pairing_denial_does_not_create_trust() {
    let mut left = TestMachine::new(Role::Controller);
    let mut right = TestMachine::new(Role::Receiver);
    let id = begin_pair(&mut left, &mut right);
    right
        .engine
        .command(2, Command::Approve { id, allow: false }, Instant::now());
    pump_until(&mut left, &mut right, |left, _| {
        left.complete(1) == Some(Outcome::Unauthorized)
    });
    assert!(!left.trust.exists() && !right.trust.exists());
}

#[test]
fn incoming_pairing_timeout_is_reported_over_tls_and_cannot_be_approved_late() {
    let mut left = TestMachine::new(Role::Controller);
    let mut right = TestMachine::new(Role::Receiver);
    let id = begin_pair(&mut left, &mut right);
    let now = Instant::now();
    right.engine.pending_pair.as_mut().unwrap().deadline = now;
    right.engine.links[0].deadline = now;
    pump_until(&mut left, &mut right, |left, _| {
        left.complete(1) == Some(Outcome::TimedOut)
    });
    right
        .engine
        .command(2, Command::Approve { id, allow: true }, Instant::now());
    right.pump();
    assert_eq!(right.complete(2), Some(Outcome::Invalid));
    assert!(!left.trust.exists() && !right.trust.exists());
}

#[test]
fn pinned_tls_rejects_changed_certificate_and_never_uses_pairing_fallback() {
    let mut left = TestMachine::new(Role::Controller);
    let mut right = TestMachine::new(Role::Receiver);
    TrustStore::new(left.trust.clone())
        .allow(
            right.id,
            Peer::paired("receiver".into(), Fingerprint::of(b"wrong"), true, false).unwrap(),
        )
        .unwrap();
    TrustStore::new(right.trust.clone())
        .allow(
            left.id,
            Peer::paired("controller".into(), left.pin, false, true).unwrap(),
        )
        .unwrap();
    left.engine.command(
        8,
        Command::Connect {
            peer: right.id,
            endpoint: Some(right.endpoint()),
        },
        Instant::now(),
    );
    pump_until(&mut left, &mut right, |left, _| {
        left.engine.snapshot().state == SessionState::Blocked
    });
    assert!(
        left.events
            .iter()
            .all(|event| !matches!(event, Event::PairPrompt(_)))
    );
    assert!(
        right
            .events
            .iter()
            .all(|event| !matches!(event, Event::PairPrompt(_)))
    );
    left.engine.command(
        9,
        Command::Pair {
            endpoint: right.endpoint(),
            expected: Some(right.id),
        },
        Instant::now(),
    );
    pump_until(&mut left, &mut right, |left, _| {
        left.complete(9) == Some(Outcome::PinChanged)
    });
    assert!(right.pair_id().is_none());
    assert_eq!(
        TrustStore::new(left.trust.clone()).load().unwrap()[&right.id].leaf_sha256,
        Fingerprint::of(b"wrong")
    );
}

#[test]
fn corrupted_store_prevents_sessions_and_pairing() {
    let (mut left, mut right) = pair_and_ready();
    std::fs::write(&left.trust, b"x").unwrap();
    left.engine
        .command(8, Command::NetworkChanged, Instant::now());
    pump_until(&mut left, &mut right, |left, _| {
        left.engine.snapshot().trust_error
    });
    assert_eq!(left.engine.snapshot().state, SessionState::Blocked);
    assert_eq!(std::fs::read(&left.trust).unwrap(), b"x");
}

#[test]
fn heartbeat_only_accepts_outstanding_challenges_and_backoff_is_bounded() {
    let t = Instant::now();
    let mut heartbeat = Heartbeat::new(t, 42);
    let Some(Message::Ping(value)) = heartbeat.send(t).unwrap() else {
        panic!("expected PING");
    };
    heartbeat.received(value.wrapping_add(1), t + Duration::from_secs(2));
    assert_eq!(
        heartbeat.send(t + Duration::from_secs(3)),
        Err(Failure::Timeout)
    );
    heartbeat.received(value, t + Duration::from_secs(2));
    assert!(heartbeat.send(t + Duration::from_secs(3)).is_ok());
    let mut backoff = Backoff::default();
    assert_eq!(backoff.advance(0.0), Duration::from_millis(500));
    assert_eq!(backoff.advance(0.2), Duration::from_millis(1200));
    for _ in 0..20 {
        backoff.advance(0.0);
    }
    assert_eq!(backoff.advance(0.2), Duration::from_secs(30));
    assert_eq!(backoff.advance(-0.2), Duration::from_secs(24));
}

#[test]
fn lost_pair_result_is_recovered_once_with_the_same_approved_identity() {
    let mut left = TestMachine::new(Role::Controller);
    let mut right = TestMachine::new(Role::Receiver);
    let id = begin_pair(&mut left, &mut right);
    // Close the old transport before the approved response can be delivered.
    // The responder has not yet polled that failure, so it records the
    // pin for the reconnect.
    let link = &right.engine.links[0].transport;
    link.cancel();
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let event = link
            .events
            .recv_timeout(deadline.saturating_duration_since(Instant::now()))
            .unwrap();
        if matches!(event, TransportEvent::Closed(_)) {
            break;
        }
    }
    right
        .engine
        .command(2, Command::Approve { id, allow: true }, Instant::now());
    pump_until(&mut left, &mut right, |left, right| {
        left.complete(1) == Some(Outcome::Ok)
            && left.engine.snapshot().peer_ready
            && right.engine.snapshot().state == SessionState::Ready
    });
    let prompts = right
        .events
        .iter()
        .filter(|event| matches!(event, Event::PairPrompt(prompt) if prompt.incoming))
        .count();
    assert_eq!(prompts, 1);
    assert_eq!(left.engine.peers()[&right.id].leaf_sha256, right.pin);
}

#[test]
fn edge_return_carries_position_to_exact_controller_lease_and_releases() {
    let mut left = TestMachine::new(Role::Controller);
    let mut right = TestMachine::new(Role::Receiver);
    let id = begin_pair(&mut left, &mut right);
    right
        .engine
        .command(40, Command::Approve { id, allow: true }, Instant::now());
    pump_until(&mut left, &mut right, |left, _| {
        left.engine.snapshot().peer_ready
    });
    left.engine.command(
        41,
        Command::Switch {
            target: right.id,
            edge: 0,
            position: 22,
        },
        Instant::now(),
    );
    pump_until(&mut left, &mut right, |left, _| {
        left.complete(41) == Some(Outcome::Ok)
    });
    let original = left.engine.snapshot();
    assert_eq!(
        right.engine.edge_return(1, 29_981, Instant::now()),
        Outcome::Invalid
    );
    assert_eq!(
        right.engine.edge_return(0, 29_981, Instant::now()),
        Outcome::Ok
    );
    pump_until(&mut left, &mut right, |left, right| {
        left.engine.snapshot().input == InputMode::Local
            && right.engine.snapshot().input == InputMode::Local
            && left.engine.snapshot().remote_release == "confirmed"
    });
    assert!(
        left.events
            .iter()
            .any(|event| matches!(event, Event::Platform {
        ticket, action: PlatformAction::RestoreCapture { position: Some(29_981) },
    } if ticket.generation == original.generation))
    );
}

#[test]
fn abandoned_pair_closes_prompt_before_late_approval() {
    let mut left = TestMachine::new(Role::Controller);
    let mut right = TestMachine::new(Role::Receiver);
    let id = begin_pair(&mut left, &mut right);
    left.engine.command(20, Command::Cancel(1), Instant::now());
    pump_until(&mut left, &mut right, |left, right| {
        left.complete(1) == Some(Outcome::Cancelled)
            && right
                .events
                .iter()
                .any(|event| matches!(event, Event::PairClosed(closed) if *closed == id))
    });
    right
        .engine
        .command(21, Command::Approve { id, allow: true }, Instant::now());
    right.pump();
    assert_eq!(right.complete(21), Some(Outcome::Invalid));
    assert!(!left.trust.exists() && !right.trust.exists());
}

#[test]
fn editor_settings_are_revisioned_and_invalid_hotkeys_do_not_replace_config() {
    let (mut left, right) = pair_and_ready();
    let revision = left.engine.configuration().revision;
    let peer = right.id.to_string();
    let edit: crate::config::SettingsPatch = serde_json::from_value(serde_json::json!({
        "alias": {"id": peer, "value": "windows-game"},
        "deviceName": "Desk Mac",
        "edge": {"enabled": true, "side": "left", "resistance": false, "dwellMs": 120, "pushDp": 8, "cornerDp": 24}
    })).unwrap();
    left.engine.command(
        301,
        Command::SaveSettings {
            revision,
            patch: edit.clone(),
        },
        Instant::now(),
    );
    left.pump();
    assert_eq!(left.complete(301), Some(Outcome::Ok));
    assert_eq!(left.engine.configuration().device_name, "Desk Mac");
    assert_eq!(
        left.engine.configuration().devices[&right.id].alias,
        "windows-game"
    );

    left.engine.command(
        302,
        Command::SaveSettings {
            revision,
            patch: edit,
        },
        Instant::now(),
    );
    let revision = left.engine.configuration().revision;
    let before = left.engine.configuration().clone();
    let conflict = serde_json::from_value(serde_json::json!({
        "hotkeys": {
            "return": {"mods": ["control", "option"], "hid": 69},
            "switch": {peer: {"mods": ["control", "option"], "hid": 69}},
        }
    }))
    .unwrap();
    left.engine.command(
        303,
        Command::SaveSettings {
            revision,
            patch: conflict,
        },
        Instant::now(),
    );
    left.pump();
    assert_eq!(left.complete(302), Some(Outcome::Busy));
    assert_eq!(left.complete(303), Some(Outcome::Invalid));
    assert_eq!(left.engine.configuration(), &before);
}

fn pair_roles(left: &mut TestMachine, right: &mut TestMachine) {
    if right.engine.config.role.controls() {
        right
            .engine
            .config
            .devices
            .entry(left.id)
            .or_default()
            .manual_endpoints
            .push(left.engine.listening().unwrap().to_string());
    }
    let id = begin_pair(left, right);
    right
        .engine
        .command(2, Command::Approve { id, allow: true }, Instant::now());
    pump_until(left, right, |left, right| {
        left.complete(1) == Some(Outcome::Ok)
            && right.complete(2) == Some(Outcome::Ok)
            && left.engine.snapshot().peer_ready
            && right.engine.snapshot().state == SessionState::Ready
    });
}

fn test_switch(machine: &mut TestMachine, peer: Uuid, request: u64) {
    machine.engine.command(
        request,
        Command::Switch {
            target: peer,
            edge: 2,
            position: 0x8800,
        },
        Instant::now(),
    );
}

fn check_lease(controller: &mut TestMachine, receiver: &mut TestMachine, request: u64, epoch: u32) {
    pump_until(controller, receiver, |left, right| {
        left.complete(request) == Some(Outcome::Ok)
            && matches!(right.engine.snapshot().input, InputMode::Receiving { epoch: current, .. } if current == epoch)
    });
    let state = controller.engine.snapshot();
    assert_eq!(
        state.input,
        InputMode::Remote {
            peer: receiver.id,
            epoch
        }
    );
    let key = Input::Key {
        page: wire::HID_KEYBOARD,
        usage: 0xe0,
        action: wire::KeyAction::Down,
    };
    controller
        .engine
        .accept_input(state.generation, epoch, key, Instant::now());
    pump_until(controller, receiver, |_, right| {
        right.injected.last() == Some(&key)
    });
    receiver.engine.emergency_return(Instant::now());
    let up = Input::Key {
        page: wire::HID_KEYBOARD,
        usage: 0xe0,
        action: wire::KeyAction::Up,
    };
    pump_until(controller, receiver, |left, right| {
        left.engine.snapshot().input == InputMode::Local
            && !left.engine.snapshot().release_pending
            && right.engine.snapshot().input == InputMode::Local
            && !right.engine.snapshot().release_pending
            && right.released.last() == Some(&up)
    });
}

#[test]
fn wheel_provenance_is_negotiated_without_changing_axes_or_release_debt() {
    for (sender_support, receiver_support) in [(true, true), (true, false), (false, true)] {
        let mut sender = TestMachine::new(Role::Controller);
        let mut receiver = TestMachine::new(Role::Receiver);
        if !sender_support {
            sender.engine.extensions &= !wire::MOUSE_WHEEL;
        }
        if !receiver_support {
            receiver.engine.extensions &= !wire::MOUSE_WHEEL;
        }
        pair_roles(&mut sender, &mut receiver);
        let negotiated = sender_support && receiver_support;
        for machine in [&sender, &receiver] {
            let link = machine
                .engine
                .links
                .iter()
                .find(|link| link.ready_since.is_some())
                .unwrap();
            assert_eq!(link.supports(wire::MOUSE_WHEEL), negotiated);
        }

        test_switch(&mut sender, receiver.id, 3);
        pump_until(&mut sender, &mut receiver, |left, right| {
            left.complete(3) == Some(Outcome::Ok) && right.engine.receiving_generation() != 0
        });
        let Snapshot {
            input: InputMode::Remote { epoch, .. },
            generation,
            ..
        } = sender.engine.snapshot()
        else {
            panic!("missing active lease");
        };
        let key = |action| Input::Key {
            page: wire::HID_KEYBOARD,
            usage: 0xe0,
            action,
        };
        let button = |down| Input::Button { button: 4, down };
        let mouse = Input::MouseWheel { x: -23, y: 120 };
        let unknown = Input::Wheel { x: 120, y: -17 };
        for input in [key(wire::KeyAction::Down), mouse, button(true), unknown] {
            sender
                .engine
                .accept_input(generation, epoch, input, Instant::now());
        }
        pump_until(&mut sender, &mut receiver, |_, right| {
            right.injected.len() >= 4
        });
        assert_eq!(
            receiver.injected,
            [
                key(wire::KeyAction::Down),
                if negotiated {
                    mouse
                } else {
                    Input::Wheel { x: -23, y: 120 }
                },
                button(true),
                unknown
            ]
        );

        sender.engine.emergency_return(Instant::now());
        pump_until(&mut sender, &mut receiver, |left, right| {
            left.engine.input_mode() == InputMode::Local
                && right.engine.input_mode() == InputMode::Local
                && !right.engine.release_pending()
        });
        assert_eq!(receiver.released, [button(false), key(wire::KeyAction::Up)]);
    }
}

#[test]
fn unnegotiated_mouse_wheel_is_a_protocol_error_and_releases_held_keys() {
    let mut sender = TestMachine::new(Role::Controller);
    let mut receiver = TestMachine::new(Role::Receiver);
    sender.engine.extensions &= !wire::MOUSE_WHEEL;
    pair_roles(&mut sender, &mut receiver);
    test_switch(&mut sender, receiver.id, 3);
    pump_until(&mut sender, &mut receiver, |left, right| {
        left.complete(3) == Some(Outcome::Ok) && right.engine.receiving_generation() != 0
    });
    let Snapshot {
        input: InputMode::Remote { epoch, .. },
        generation,
        ..
    } = sender.engine.snapshot()
    else {
        panic!("missing active lease");
    };
    let key = |action| Input::Key {
        page: wire::HID_KEYBOARD,
        usage: 0x04,
        action,
    };
    sender.engine.accept_input(
        generation,
        epoch,
        key(wire::KeyAction::Down),
        Instant::now(),
    );
    pump_until(&mut sender, &mut receiver, |_, right| {
        right.injected == [key(wire::KeyAction::Down)]
    });
    let index = receiver
        .engine
        .links
        .iter()
        .position(|link| link.ready_since.is_some())
        .unwrap();
    let mut link = receiver.engine.links.remove(index);
    let mouse = Message::Input(Input::MouseWheel { x: 0, y: 120 });
    assert_eq!(
        receiver
            .engine
            .receive_session(&mut link, epoch, mouse.clone(), Instant::now()),
        Err(Failure::Protocol)
    );
    receiver.engine.links.insert(index, link);

    // Bypass the sender's negotiated downgrade to simulate a malformed peer.
    sender
        .engine
        .links
        .iter()
        .find(|link| link.ready_since.is_some())
        .unwrap()
        .transport
        .send(epoch, mouse)
        .unwrap();
    pump_until(&mut sender, &mut receiver, |left, right| {
        left.engine.input_mode() == InputMode::Local
            && right.engine.input_mode() == InputMode::Local
            && !right.engine.release_pending()
    });
    assert_eq!(receiver.injected, [key(wire::KeyAction::Down)]);
    assert_eq!(receiver.released, [key(wire::KeyAction::Up)]);
}

#[test]
fn stalled_click_revokes_only_lease_and_recovers_on_the_same_tls_connection() {
    let (mut mac, mut win) = pair_and_ready();
    let conn = win
        .engine
        .links
        .iter()
        .find(|l| l.ready_since.is_some())
        .unwrap()
        .id;
    test_switch(&mut mac, win.id, 3);
    pump_until(&mut mac, &mut win, |a, b| {
        a.complete(3) == Some(Outcome::Ok) && b.engine.receiving_generation() != 0
    });
    let down = Input::Button {
        button: 1,
        down: true,
    };
    let up = Input::Button {
        button: 1,
        down: false,
    };
    mac.engine
        .accept_input(mac.engine.input_generation(), 1, down, Instant::now());
    let deadline = Instant::now() + Duration::from_secs(2);
    let ticket = loop {
        mac.pump();
        win.engine.tick(Instant::now());
        if let Some(Event::Platform {
            ticket,
            action: PlatformAction::Inject(input),
        }) = win.engine.pop_event()
        {
            assert_eq!(input, down);
            break ticket;
        }
        assert!(Instant::now() < deadline);
        thread::sleep(Duration::from_millis(2));
    };
    // The down may already have reached the OS. A late success cannot grant
    // another lease until the injector is healthy and the up is acknowledged.
    win.engine.tick(Instant::now() + Duration::from_millis(101));
    win.engine
        .platform_result(PlatformResult { ticket, ok: true }, Instant::now());
    assert!(!win.engine.receiver_platform_ready());
    assert!(win.engine.release_pending());
    pump_until(&mut mac, &mut win, |a, _| {
        a.engine.input_mode() == InputMode::Local && !a.engine.snapshot().peer_ready
    });
    win.engine.platform_changed(true, false, 1, Instant::now());
    pump_until(&mut mac, &mut win, |a, b| {
        a.engine.snapshot().peer_ready
            && !b.engine.release_pending()
            && a.engine.snapshot().remote_release == "confirmed"
    });
    assert_eq!(win.released, [up]);
    assert!(
        win.engine
            .links
            .iter()
            .any(|link| link.id == conn && link.ready_since.is_some())
    );
    test_switch(&mut mac, win.id, 4);
    pump_until(&mut mac, &mut win, |a, b| {
        a.complete(4) == Some(Outcome::Ok) && b.engine.receiving_generation() != 0
    });
}

#[test]
fn receiver_combines_motion_bursts_without_crossing_clicks() {
    let (mut mac, mut win) = pair_and_ready();
    test_switch(&mut mac, win.id, 3);
    pump_until(&mut mac, &mut win, |a, b| {
        a.complete(3) == Some(Outcome::Ok) && b.engine.receiving_generation() != 0
    });
    let index = win
        .engine
        .links
        .iter()
        .position(|l| l.ready_since.is_some())
        .unwrap();
    let mut link = win.engine.links.remove(index);
    let now = Instant::now();
    let down = Input::Button {
        button: 1,
        down: true,
    };
    let up = Input::Button {
        button: 1,
        down: false,
    };
    for input in std::iter::repeat_n(Input::Move { dx: 1, dy: -1 }, 200).chain([
        down,
        Input::Move { dx: 3, dy: 4 },
        Input::Move { dx: 2, dy: 1 },
        up,
    ]) {
        win.engine
            .receive_session(&mut link, 1, Message::Input(input), now)
            .unwrap();
    }
    win.engine.links.insert(index, link);
    for _ in 0..4 {
        win.pump();
    }
    assert_eq!(
        win.injected,
        [
            Input::Move { dx: 200, dy: -200 },
            down,
            Input::Move { dx: 5, dy: 5 },
            up
        ]
    );
    assert_ne!(win.engine.receiving_generation(), 0);
}

#[test]
fn local_yield_releases_and_immediately_reverses_the_same_session() {
    for legacy in [false, true] {
        let mut a = TestMachine::new(Role::Both);
        let mut b = TestMachine::new(Role::Both);
        if legacy {
            a.engine.extensions &= !wire::RECEIVER_LEAVE;
        }
        pair_roles(&mut a, &mut b);
        pump_until(&mut a, &mut b, |a, b| {
            a.engine.snapshot().peer_ready && b.engine.snapshot().peer_ready
        });
        let original = a
            .engine
            .links
            .iter()
            .find(|l| l.ready_since.is_some())
            .unwrap()
            .id;
        test_switch(&mut a, b.id, 3);
        pump_until(&mut a, &mut b, |a, b| {
            a.complete(3) == Some(Outcome::Ok) && b.engine.receiving_generation() != 0
        });
        let generation = b.engine.receiving_generation();
        assert!(!b.engine.local_yield(generation + 1, Instant::now()));
        let key = Input::Key {
            page: wire::HID_KEYBOARD,
            usage: 0xe0,
            action: wire::KeyAction::Down,
        };
        for input in [
            key,
            Input::Button {
                button: 1,
                down: true,
            },
        ] {
            a.engine
                .accept_input(a.engine.input_generation(), 1, input, Instant::now());
            pump_until(&mut a, &mut b, |_, b| b.injected.last() == Some(&input));
        }
        assert!(b.engine.local_yield(generation, Instant::now()));
        assert_eq!(b.engine.input_mode(), InputMode::Local);
        assert!(!b.engine.local_yield(generation, Instant::now()));
        pump_until(&mut a, &mut b, |a, b| {
            a.engine.input_mode() == InputMode::Local
                && !a.engine.release_pending()
                && !b.engine.release_pending()
                && a.engine.snapshot().peer_ready
                && b.engine.snapshot().peer_ready
        });
        assert!(a.events.iter().any(|e| matches!(
            e,
            Event::Platform {
                action: PlatformAction::RestoreCapture { position: None },
                ..
            }
        )));
        assert_eq!(b.released.len(), 2);
        assert!(b.released.contains(&Input::Button {
            button: 1,
            down: false
        }));
        assert!(b.released.contains(&Input::Key {
            page: wire::HID_KEYBOARD,
            usage: 0xe0,
            action: wire::KeyAction::Up
        }));
        assert!(
            a.engine
                .links
                .iter()
                .any(|l| l.id == original && l.ready_since.is_some())
        );
        test_switch(&mut b, a.id, 4);
        check_lease(&mut b, &mut a, 4, 2);
    }
}

#[test]
fn receiver_only_emergency_return_revokes_lease_and_releases_injected_keys() {
    let (mut controller, mut receiver) = pair_and_ready();
    test_switch(&mut controller, receiver.id, 3);
    pump_until(&mut controller, &mut receiver, |left, right| {
        left.complete(3) == Some(Outcome::Ok)
            && matches!(right.engine.snapshot().input, InputMode::Receiving { .. })
    });
    let snap = controller.engine.snapshot();
    let InputMode::Remote { epoch, .. } = snap.input else {
        panic!("missing active lease");
    };
    let key = Input::Key {
        page: wire::HID_KEYBOARD,
        usage: 0xe0,
        action: wire::KeyAction::Down,
    };
    controller
        .engine
        .accept_input(snap.generation, epoch, key, Instant::now());
    pump_until(&mut controller, &mut receiver, |_, right| {
        right.injected.last() == Some(&key)
    });
    receiver.engine.emergency_return(Instant::now());
    let up = Input::Key {
        page: wire::HID_KEYBOARD,
        usage: 0xe0,
        action: wire::KeyAction::Up,
    };
    pump_until(&mut controller, &mut receiver, |left, right| {
        left.engine.snapshot().input == InputMode::Local
            && !left.engine.snapshot().release_pending
            && right.engine.snapshot().input == InputMode::Local
            && !right.engine.snapshot().release_pending
            && right.released.last() == Some(&up)
    });
}

#[test]
fn inbound_hint_survives_disable_and_cold_start_role_reversal() {
    let mut a = TestMachine::new(Role::Controller);
    let mut b = TestMachine::new(Role::Both);
    // Own the protocol port before either host can dial it. Only A knows
    // the other listener's address, and neither machine runs discovery.
    let port = crate::config::DEFAULT_PORT;
    let listener = TcpListener::bind((Ipv6Addr::LOCALHOST, port))
        .or_else(|_| TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, port)))
        .unwrap();
    listener.set_nonblocking(true).unwrap();
    let address = listener.local_addr().unwrap();
    a.engine.listener = Some(listener);
    a.engine
        .trust
        .allow(b.id, Peer::paired("B".into(), b.pin, true, false).unwrap())
        .unwrap();
    b.engine
        .trust
        .allow(a.id, Peer::paired("A".into(), a.pin, false, true).unwrap())
        .unwrap();
    b.engine = Engine::new(
        b.engine.config.clone(),
        Arc::clone(&b.engine.identity),
        TrustStore::new(b.trust.clone()),
        None,
        Some(SocketAddr::new(address.ip(), 0)),
    )
    .unwrap();
    b.engine.platform_changed(true, true, 1, Instant::now());
    assert!(b.engine.config.devices.is_empty());
    assert!(b.engine.reconnect[&a.id].address_hint.is_none());
    a.engine.command(
        1,
        Command::Connect {
            peer: b.id,
            endpoint: Some(b.endpoint()),
        },
        Instant::now(),
    );
    pump_until(&mut a, &mut b, |a, b| a.engine.peer_ready(b.id));
    assert!(!b.engine.links[0].dialer());
    assert_eq!(
        b.engine.set_device_enabled(a.id, false, Instant::now()),
        Outcome::Ok
    );
    change_role(&mut a, Role::Receiver);
    assert_eq!(
        b.engine.set_device_enabled(a.id, true, Instant::now()),
        Outcome::Ok
    );
    let target = &b.engine.reconnect[&a.id];
    assert!(target.last_good.is_none() && target.explicit.is_none());
    assert_eq!(target.address_hint, Some(address));
    pump_until(&mut a, &mut b, |a, b| b.engine.peer_ready(a.id));
    assert!(b.engine.links[0].dialer());
    assert_eq!(b.engine.links[0].transport.address, address);
    test_switch(&mut b, a.id, 2);
    check_lease(&mut b, &mut a, 2, 1);
}

#[test]
fn inbound_hint_tracks_new_authenticated_ip_on_receiver() {
    let (mut a, mut b) = pair_and_ready();
    let port = crate::config::DEFAULT_PORT;
    assert_eq!(
        b.engine.reconnect[&a.id].address_hint,
        Some(SocketAddr::from(([127, 0, 0, 1], port)))
    );
    assert_eq!(
        b.engine.set_device_enabled(a.id, false, Instant::now()),
        Outcome::Ok
    );
    pump_until(&mut a, &mut b, |a, _| a.engine.links.is_empty());
    let listener = TcpListener::bind((Ipv6Addr::LOCALHOST, 0)).unwrap();
    listener.set_nonblocking(true).unwrap();
    b.engine.listener = Some(listener);
    assert_eq!(
        b.engine.set_device_enabled(a.id, true, Instant::now()),
        Outcome::Ok
    );
    a.engine.command(
        3,
        Command::Connect {
            peer: b.id,
            endpoint: Some(b.endpoint()),
        },
        Instant::now(),
    );
    pump_until(&mut a, &mut b, |a, b| a.engine.peer_ready(b.id));
    assert_eq!(
        b.engine.reconnect[&a.id].address_hint,
        Some(SocketAddr::from((Ipv6Addr::LOCALHOST, port)))
    );
}

#[test]
fn both_to_receiver_reconnects_from_previously_passive_peer() {
    let mut a = TestMachine::new(Role::Both);
    let mut b = TestMachine::new(Role::Both);
    let id = begin_pair(&mut a, &mut b);
    b.engine
        .command(2, Command::Approve { id, allow: true }, Instant::now());
    assert!(b.engine.reconnect.contains_key(&a.id));
    // Simulate a passive side without a dial record. The manual address
    // substitutes for mDNS on this ephemeral loopback listener.
    b.engine.reconnect.clear();
    b.engine
        .config
        .devices
        .entry(a.id)
        .or_default()
        .manual_endpoints
        .push(a.engine.listening().unwrap().to_string());
    pump_until(&mut a, &mut b, |a, b| {
        a.engine.snapshot().peer_ready && b.engine.snapshot().peer_ready
    });
    let target = &b.engine.reconnect[&a.id];
    assert!(target.explicit.is_none() && target.last_good.is_none());
    assert_eq!(
        target.address_hint,
        Some(SocketAddr::from((
            [127, 0, 0, 1],
            crate::config::DEFAULT_PORT
        )))
    );
    let patch = serde_json::from_value(serde_json::json!({"role":"receiver"})).unwrap();
    assert_eq!(
        a.engine
            .apply_settings(a.engine.config.revision, patch, Instant::now()),
        Outcome::Ok
    );
    a.engine.platform_changed(true, false, 2, Instant::now());
    pump_until(&mut a, &mut b, |a, b| {
        a.engine.snapshot().state == SessionState::Ready
            && b.engine.snapshot().peer_ready
            && b.engine
                .links
                .iter()
                .any(|l| l.dialer() && l.ready_since.is_some())
    });
    test_switch(&mut b, a.id, 3);
    check_lease(&mut b, &mut a, 3, 1);
}

#[test]
fn both_to_receiver_with_discovery_and_legacy_screen_metadata() {
    let mut a = TestMachine::new(Role::Both);
    let mut b = TestMachine::new(Role::Both);
    b.engine.extensions &= !wire::SCREEN_NAME;
    let address = a.engine.listening().unwrap();
    b.engine.candidates.update(
        "a.local.".into(),
        crate::discovery::Candidate {
            id: a.id,
            platform: None,
            name: "A".into(),
            role: "both".into(),
            major: wire::MAJOR,
            addresses: vec![address],
        },
        Instant::now(),
    );
    let id = begin_pair(&mut a, &mut b);
    b.engine
        .command(2, Command::Approve { id, allow: true }, Instant::now());
    pump_until(&mut a, &mut b, |a, b| {
        a.engine.snapshot().peer_ready && b.engine.snapshot().peer_ready
    });
    let patch = serde_json::from_value(serde_json::json!({"role":"receiver"})).unwrap();
    assert_eq!(
        a.engine
            .apply_settings(a.engine.config.revision, patch, Instant::now()),
        Outcome::Ok
    );
    assert_eq!(a.engine.listening(), Some(address));
    a.engine.platform_changed(true, false, 2, Instant::now());
    let info = wire::ScreenInfo {
        screen_gen: 2,
        logical_width: 1920,
        logical_height: 1080,
        scale_percent: 200,
        physical_width: 3840,
        physical_height: 2160,
        display_count: 1,
        display_name: Some("Studio Display".to_string().try_into().unwrap()),
    };
    a.engine.screen_changed(info);
    pump_until(&mut a, &mut b, |a, b| {
        a.engine.snapshot().state == SessionState::Ready
            && b.engine.snapshot().peer_ready
            && b.engine.snapshot().peer_screen == Some(info.for_peer(false))
    });
    test_switch(&mut b, a.id, 3);
    check_lease(&mut b, &mut a, 3, 1);
}

#[test]
fn both_roles_reuse_one_tls_session_for_either_direction_and_report_logical_screen() {
    let mut a = TestMachine::new(Role::Both);
    let mut b = TestMachine::new(Role::Both);
    let screen = wire::ScreenInfo {
        screen_gen: 1,
        logical_width: 1920,
        logical_height: 1080,
        scale_percent: 200,
        physical_width: 3840,
        physical_height: 2160,
        display_count: 2,
        display_name: Some("Studio Display".to_string().try_into().unwrap()),
    };
    b.engine.screen_changed(screen);
    pair_roles(&mut a, &mut b);
    for (machine, peer) in [(&a, b.id), (&b, a.id)] {
        let trust = &machine.engine.peers()[&peer];
        assert!(trust.inbound_control && trust.outbound_control);
    }
    pump_until(&mut a, &mut b, |a, _| {
        a.engine.snapshot().peer_screen == Some(screen)
    });
    let snapshot = serde_json::to_value(a.engine.snapshot()).unwrap();
    assert_eq!(snapshot["peerScreen"]["logicalWidth"], 1920);
    assert_eq!(snapshot["peerScreen"]["scalePercent"], 200);
    assert_eq!(snapshot["peerScreen"]["physicalWidth"], 3840);
    assert_eq!(snapshot["peerScreen"]["displayCount"], 2);
    assert_eq!(snapshot["peerScreen"]["displayName"], "Studio Display");

    let a_id = a.id;
    let b_id = b.id;
    let a_dialer = a
        .engine
        .links
        .iter()
        .any(|l| l.ready_since.is_some() && l.dialer());
    let (dialer, listener, caller_id, listener_id) = if a_dialer {
        (&mut a, &mut b, a_id, b_id)
    } else {
        (&mut b, &mut a, b_id, a_id)
    };
    let link = dialer
        .engine
        .links
        .iter()
        .find(|l| l.ready_since.is_some())
        .unwrap()
        .id;
    test_switch(dialer, listener_id, 3);
    check_lease(dialer, listener, 3, 1);
    test_switch(listener, caller_id, 4);
    assert!(listener.engine.epoch_request.is_some());
    let waiting = serde_json::to_value(listener.engine.snapshot()).unwrap();
    assert_eq!(waiting["mode"], "local");
    assert_eq!(waiting["handoffTarget"], caller_id.to_string());
    check_lease(listener, dialer, 4, 2);
    assert_eq!(listener.engine.handoff_target(), None);
    assert_eq!(
        dialer
            .engine
            .links
            .iter()
            .find(|l| l.ready_since.is_some())
            .unwrap()
            .id,
        link
    );
}

#[test]
fn simultaneous_dials_keep_small_uuid_and_simultaneous_switch_keeps_dialer_lease() {
    let mut a = TestMachine::new(Role::Both);
    let mut b = TestMachine::new(Role::Both);
    TrustStore::new(a.trust.clone())
        .allow(b.id, Peer::paired("B".into(), b.pin, true, true).unwrap())
        .unwrap();
    TrustStore::new(b.trust.clone())
        .allow(a.id, Peer::paired("A".into(), a.pin, true, true).unwrap())
        .unwrap();
    let a_endpoint = a.endpoint();
    let b_endpoint = b.endpoint();
    let a_id = a.id;
    let b_id = b.id;
    let now = Instant::now();
    a.engine.command(
        10,
        Command::Connect {
            peer: b_id,
            endpoint: Some(b_endpoint),
        },
        now,
    );
    b.engine.command(
        20,
        Command::Connect {
            peer: a_id,
            endpoint: Some(a_endpoint),
        },
        now,
    );
    // Start both outgoing transports before either service can accept a socket.
    a.engine.service_reconnect(now);
    b.engine.service_reconnect(now);
    assert!(a.engine.links.iter().any(Connection::dialer));
    assert!(b.engine.links.iter().any(Connection::dialer));
    pump_until(&mut a, &mut b, |a, b| {
        a.engine.links.len() == 1
            && b.engine.links.len() == 1
            && a.engine.snapshot().peer_ready
            && b.engine.snapshot().peer_ready
            && a.engine.links[0].dialer() == (a_id < b_id)
            && b.engine.links[0].dialer() == (b_id < a_id)
    });
    let (dialer, listener, dialer_id, listener_id) = if a_id < b_id {
        (&mut a, &mut b, a_id, b_id)
    } else {
        (&mut b, &mut a, b_id, a_id)
    };
    test_switch(listener, dialer_id, 22);
    test_switch(dialer, listener_id, 11);
    pump_until(dialer, listener, |dialer, listener| {
        dialer.complete(11) == Some(Outcome::Ok) && listener.complete(22) == Some(Outcome::Busy)
    });
    test_switch(listener, dialer_id, 23);
    assert_eq!(
        listener.engine.snapshot().input,
        InputMode::Receiving {
            peer: dialer_id,
            epoch: 1
        }
    );
    check_lease(dialer, listener, 11, 1);
}

#[test]
fn m1_receiver_negotiates_only_legacy_frames_and_m2_can_still_control_it() {
    let mut controller = TestMachine::new(Role::Both);
    let mut legacy = TestMachine::new(Role::Receiver);
    legacy.engine.extensions = 0;
    pair_roles(&mut controller, &mut legacy);
    let remote = controller
        .engine
        .links
        .iter()
        .find(|l| l.ready_since.is_some())
        .unwrap();
    assert!(!remote.supports(wire::NON_DIALER_EPOCH | wire::SCREEN_INFO));
    assert!(remote.dialer());
    assert!(!controller.engine.peers()[&legacy.id].inbound_control);
    controller.pump();
    test_switch(&mut controller, legacy.id, 3);
    check_lease(&mut controller, &mut legacy, 3, 1);
    assert_eq!(controller.engine.snapshot().peer_screen, None);
}

#[test]
fn controller_only_can_send_to_receiver_only_with_m2_caps() {
    let (mut windows, mut mac) = pair_and_ready();
    test_switch(&mut windows, mac.id, 3);
    check_lease(&mut windows, &mut mac, 3, 1);
    assert!(mac.engine.peers()[&windows.id].inbound_control);
    assert!(!mac.engine.peers()[&windows.id].outbound_control);
}

#[test]
fn receiving_and_pairing_confirmation_are_mutually_exclusive() {
    let (mut controller, mut receiver) = pair_and_ready();
    test_switch(&mut controller, receiver.id, 3);
    pump_until(&mut controller, &mut receiver, |controller, receiver| {
        controller.complete(3) == Some(Outcome::Ok)
            && matches!(
                receiver.engine.snapshot().input,
                InputMode::Receiving { .. }
            )
    });

    receiver.events.clear();
    let mut newcomer = TestMachine::new(Role::Controller);
    newcomer.engine.command(
        40,
        Command::Pair {
            endpoint: receiver.endpoint(),
            expected: Some(receiver.id),
        },
        Instant::now(),
    );
    pump_until(&mut newcomer, &mut receiver, |newcomer, _| {
        newcomer.complete(40) == Some(Outcome::Busy)
    });
    assert!(receiver.pair_id().is_none());
    assert!(matches!(
        receiver.engine.snapshot().input,
        InputMode::Receiving { .. }
    ));
    assert!(!receiver.engine.peers().contains_key(&newcomer.id));

    controller.engine.emergency_return(Instant::now());
    pump_until(&mut controller, &mut receiver, |controller, receiver| {
        controller.engine.snapshot().peer_ready
            && receiver.engine.snapshot().input == InputMode::Local
            && !receiver.engine.snapshot().release_pending
            && controller
                .engine
                .links
                .iter()
                .all(|link| link.awaiting_release.is_none())
    });
    pump_until(&mut newcomer, &mut receiver, |newcomer, receiver| {
        [newcomer, receiver].into_iter().all(|machine| {
            machine
                .engine
                .links
                .iter()
                .all(|link| link.channel() != Some(Channel::Pair))
        })
    });
    let id = begin_pair(&mut newcomer, &mut receiver);
    test_switch(&mut controller, receiver.id, 4);
    pump_until(&mut controller, &mut receiver, |controller, _| {
        controller.complete(4) == Some(Outcome::Busy)
    });
    assert_eq!(receiver.engine.snapshot().input, InputMode::Local);
    assert_eq!(receiver.engine.pending_pair().unwrap().id, id);

    receiver
        .engine
        .command(41, Command::Approve { id, allow: true }, Instant::now());
    pump_until(&mut newcomer, &mut receiver, |newcomer, receiver| {
        newcomer.complete(1) == Some(Outcome::Ok) && receiver.complete(41) == Some(Outcome::Ok)
    });
    assert!(receiver.engine.peers()[&newcomer.id].inbound_control);
}

#[test]
fn both_return_paths_cancel_a_visible_epoch_request_and_ignore_late_grants() {
    for tray in [false, true] {
        let (mut dialer, mut listener) = ready_both_directions();
        test_switch(&mut listener, dialer.id, 10);
        assert_eq!(listener.engine.handoff_target(), Some(dialer.id));
        assert_eq!(listener.engine.snapshot().input, InputMode::Local);
        if tray {
            listener.engine.emergency_return(Instant::now());
        } else {
            listener.engine.command(11, Command::Return, Instant::now());
        }
        assert_eq!(listener.engine.snapshot().handoff_target, None);
        pump_until(&mut dialer, &mut listener, |_, listener| {
            listener.complete(10) == Some(Outcome::Cancelled)
                && listener.engine.links.iter().any(|link| link.max_epoch == 1)
        });
        assert_eq!(listener.engine.snapshot().input, InputMode::Local);
        assert_eq!(listener.engine.handoff_target(), None);
        assert!(tray || listener.complete(11) == Some(Outcome::Ok));
    }
}

fn ready_both_directions() -> (TestMachine, TestMachine) {
    let mut a = TestMachine::new(Role::Both);
    let mut b = TestMachine::new(Role::Both);
    pair_roles(&mut a, &mut b);
    pump_until(&mut a, &mut b, |a, b| {
        // Both outgoing links can be ready before duplicate-dial arbitration finishes.
        a.engine.links.len() == 1
            && b.engine.links.len() == 1
            && a.engine.links[0].dialer() != b.engine.links[0].dialer()
            && a.engine.snapshot().peer_ready
            && b.engine.snapshot().peer_ready
    });
    if a.engine.links[0].dialer() {
        (a, b)
    } else {
        (b, a)
    }
}

#[test]
fn epoch_request_timeout_clears_pending_and_late_grant_cannot_start_capture() {
    let (mut initiator, mut responder) = ready_both_directions();
    let (dialer, listener) = (&mut initiator, &mut responder);
    test_switch(listener, dialer.id, 10);
    assert!(listener.engine.epoch_request.is_some());

    // Do not pump the dialer until the originator's deadline has elapsed.
    listener
        .engine
        .tick_lease(Instant::now() + Duration::from_secs(2));
    assert!(listener.engine.epoch_request.is_none());
    pump_until(dialer, listener, |dialer, listener| {
        listener.complete(10) == Some(Outcome::TimedOut)
            && listener
                .engine
                .links
                .iter()
                .any(|link| link.ready_since.is_some() && link.max_epoch == 1)
            && dialer
                .engine
                .links
                .iter()
                .any(|link| link.granted_epoch.is_some())
    });
    assert_eq!(listener.engine.snapshot().input, InputMode::Local);
    assert_eq!(dialer.engine.snapshot().input, InputMode::Local);
    assert!(!listener.events.iter().any(|event| matches!(
        event,
        Event::Platform {
            action: PlatformAction::AcquireCapture,
            ..
        }
    )));

    dialer.engine.tick(Instant::now() + Duration::from_secs(2));
    assert!(
        dialer
            .engine
            .links
            .iter()
            .all(|link| link.granted_epoch.is_none())
    );
    test_switch(listener, dialer.id, 11);
    check_lease(listener, dialer, 11, 2);
}

fn online_pool() -> (TestMachine, TestMachine, TestMachine) {
    let mut host = TestMachine::new(Role::Both);
    let mut a = TestMachine::new(Role::Both);
    let mut b = TestMachine::new(Role::Both);
    for peer in [&a, &b] {
        TrustStore::new(host.trust.clone())
            .allow(
                peer.id,
                Peer::paired(peer.id.to_string(), peer.pin, true, true).unwrap(),
            )
            .unwrap();
        TrustStore::new(peer.trust.clone())
            .allow(
                host.id,
                Peer::paired("Host".into(), host.pin, true, true).unwrap(),
            )
            .unwrap();
        host.engine.command(
            0,
            Command::Connect {
                peer: peer.id,
                endpoint: Some(peer.endpoint()),
            },
            Instant::now(),
        );
    }
    pump_pool(&mut host, &mut a, &mut b, |host, a, b| {
        let states = host.engine.device_states();
        [a.id, b.id].into_iter().all(|id| states[&id].peer_ready)
    });
    assert_eq!(host.engine.edge_peer(), None);
    assert_eq!(
        host.engine
            .links
            .iter()
            .filter(|link| link.ready_since.is_some())
            .count(),
        2
    );
    (host, a, b)
}

fn pump_pool(
    host: &mut TestMachine,
    a: &mut TestMachine,
    b: &mut TestMachine,
    ready: impl Fn(&TestMachine, &TestMachine, &TestMachine) -> bool,
) {
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        host.pump();
        a.pump();
        b.pump();
        if ready(host, a, b) {
            return;
        }
        assert!(
            Instant::now() < deadline,
            "Host {:?}, A {:?}, B {:?}",
            host.engine.snapshot(),
            a.engine.snapshot(),
            b.engine.snapshot()
        );
        thread::sleep(Duration::from_millis(2));
    }
}

fn active_with_pressed_key() -> (TestMachine, TestMachine, TestMachine) {
    let (mut host, mut a, mut b) = online_pool();
    test_switch(&mut host, a.id, 30);
    pump_pool(&mut host, &mut a, &mut b, |host, _, _| {
        host.complete(30) == Some(Outcome::Ok)
    });
    let snapshot = host.engine.snapshot();
    let InputMode::Remote { epoch, .. } = snapshot.input else {
        panic!("A must be active");
    };
    host.engine.accept_input(
        snapshot.generation,
        epoch,
        pool_key(wire::KeyAction::Down),
        Instant::now(),
    );
    pump_pool(&mut host, &mut a, &mut b, |_, a, _| !a.injected.is_empty());
    (host, a, b)
}

fn pool_key(action: wire::KeyAction) -> Input {
    Input::Key {
        page: wire::HID_KEYBOARD,
        usage: 0xe0,
        action,
    }
}

#[test]
fn reconnecting_b_never_interrupts_a_or_routes_input_to_b() {
    let (mut host, mut a, mut b) = active_with_pressed_key();
    let lease = host.engine.snapshot();
    let InputMode::Remote { epoch, .. } = lease.input else {
        panic!()
    };
    let connection = |host: &TestMachine, id| {
        host.engine
            .links
            .iter()
            .find(|link| link.peer() == Some(id) && link.ready_since.is_some())
            .map(|link| link.id)
    };
    let a_link = connection(&host, a.id);
    let b_link = connection(&host, b.id);
    b.engine.command(0, Command::NetworkChanged, Instant::now());
    pump_until(&mut host, &mut a, |host, _| {
        connection(host, b.id).is_none()
    });
    let move_pointer = Input::Move { dx: 20, dy: -10 };
    host.engine
        .accept_input(lease.generation, epoch, move_pointer, Instant::now());
    pump_pool(&mut host, &mut a, &mut b, |host, a, b| {
        assert_eq!(host.engine.input_mode(), lease.input);
        assert_eq!(host.engine.input_generation(), lease.generation);
        assert_eq!(connection(host, a.id), a_link);
        assert_eq!(b.engine.input_mode(), InputMode::Local);
        connection(host, b.id).is_some_and(|id| Some(id) != b_link)
            && host.engine.device_states()[&b.id].peer_ready
            && a.injected.contains(&move_pointer)
    });
    assert!(a.released.is_empty() && b.injected.is_empty());
}

#[test]
fn handoff_waits_for_a_release_then_activates_b_without_inheriting_pressed_keys() {
    let (mut host, mut a, mut b) = active_with_pressed_key();
    test_switch(&mut host, b.id, 31);
    host.pump();
    b.pump();
    assert_eq!(host.engine.snapshot().handoff_target, Some(b.id));
    assert!(a.released.is_empty());
    assert_eq!(b.engine.input_mode(), InputMode::Local);
    pump_pool(&mut host, &mut a, &mut b, |host, a, b| {
        if b.engine.input_mode() != InputMode::Local {
            assert_eq!(a.released, [pool_key(wire::KeyAction::Up)]);
        }
        host.complete(31) == Some(Outcome::Ok)
    });
    let state = host.engine.snapshot();
    let InputMode::Remote { peer, epoch } = state.input else {
        panic!("B must be active")
    };
    assert_eq!(peer, b.id);
    assert_eq!(state.handoff_target, None);
    assert!(state.devices[&b.id].active && !state.devices[&a.id].active);
    assert!(b.injected.is_empty());
    host.engine.accept_input(
        state.generation,
        epoch,
        pool_key(wire::KeyAction::Down),
        Instant::now(),
    );
    pump_until(&mut host, &mut b, |_, b| {
        b.injected == [pool_key(wire::KeyAction::Down)]
    });
}

#[test]
fn a_release_timeout_cancels_handoff_without_activating_b() {
    let (mut host, mut a, mut b) = active_with_pressed_key();
    test_switch(&mut host, b.id, 31);
    host.pump();
    // Withhold all receiver processing until the original switch deadline.
    host.engine.tick(Instant::now() + Duration::from_secs(2));
    pump_pool(&mut host, &mut a, &mut b, |host, a, b| {
        assert_eq!(b.engine.input_mode(), InputMode::Local);
        host.complete(31) == Some(Outcome::TimedOut) && !a.released.is_empty()
    });
    assert_eq!(host.engine.input_mode(), InputMode::Local);
    assert_eq!(host.engine.snapshot().handoff_target, None);
    assert!(host.engine.device_states()[&b.id].peer_ready);
}

#[test]
fn emergency_return_cancels_handoff_even_when_a_later_confirms_release() {
    let (mut host, mut a, mut b) = active_with_pressed_key();
    test_switch(&mut host, b.id, 31);
    host.pump();
    host.engine.emergency_return(Instant::now());
    pump_pool(&mut host, &mut a, &mut b, |host, a, b| {
        assert_eq!(b.engine.input_mode(), InputMode::Local);
        host.complete(31) == Some(Outcome::Cancelled)
            && !a.released.is_empty()
            && host.engine.snapshot().remote_release == "confirmed"
    });
    assert_eq!(host.engine.snapshot().handoff_target, None);
    assert_eq!(host.engine.input_mode(), InputMode::Local);
}

#[test]
fn b_cannot_take_a_reverse_lease_while_host_controls_a() {
    let (mut host, mut a, mut b) = active_with_pressed_key();
    test_switch(&mut b, host.id, 32);
    pump_pool(&mut host, &mut a, &mut b, |_, _, b| {
        b.complete(32) == Some(Outcome::Busy)
    });
    assert!(matches!(host.engine.input_mode(), InputMode::Remote { peer, .. } if peer == a.id));
    assert!(host.injected.is_empty() && b.injected.is_empty() && a.released.is_empty());
}

#[test]
fn b_refusal_after_a_released_leaves_controller_local() {
    let (mut host, mut a, mut b) = active_with_pressed_key();
    let mut newcomer = TestMachine::new(Role::Controller);
    let _ = begin_pair(&mut newcomer, &mut b);
    test_switch(&mut host, b.id, 31);
    pump_pool(&mut host, &mut a, &mut b, |host, _, _| {
        host.complete(31) == Some(Outcome::Busy)
    });
    assert_eq!(host.engine.input_mode(), InputMode::Local);
    assert_eq!(host.engine.snapshot().handoff_target, None);
    assert_eq!(a.released, [pool_key(wire::KeyAction::Up)]);
    assert_eq!(b.engine.input_mode(), InputMode::Local);
    assert!(b.injected.is_empty());
}

#[test]
fn controller_caps_online_pool_at_eight_trusted_devices() {
    let mut host = TestMachine::new(Role::Controller);
    let mut peers: Vec<_> = (0..=MAX_ONLINE)
        .map(|_| TestMachine::new(Role::Receiver))
        .collect();
    for peer in &peers {
        TrustStore::new(host.trust.clone())
            .allow(
                peer.id,
                Peer::paired(peer.id.to_string(), peer.pin, true, false).unwrap(),
            )
            .unwrap();
        TrustStore::new(peer.trust.clone())
            .allow(
                host.id,
                Peer::paired("Host".into(), host.pin, false, true).unwrap(),
            )
            .unwrap();
        host.engine.command(
            0,
            Command::Connect {
                peer: peer.id,
                endpoint: Some(peer.endpoint()),
            },
            Instant::now(),
        );
    }

    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        host.pump();
        for peer in &mut peers {
            peer.pump();
        }
        let states = host.engine.device_states();
        assert_eq!(states.len(), MAX_ONLINE + 1);
        let online = states
            .values()
            .filter(|state| state.session == SessionState::Ready)
            .count();
        assert!(online <= MAX_ONLINE);
        if states.values().filter(|state| state.peer_ready).count() == MAX_ONLINE {
            break;
        }
        assert!(Instant::now() < deadline, "{states:?}");
        thread::sleep(Duration::from_millis(2));
    }
    for _ in 0..20 {
        host.pump();
        for peer in &mut peers {
            peer.pump();
        }
        assert_eq!(
            host.engine
                .links
                .iter()
                .filter(|link| link.ready_since.is_some())
                .count(),
            MAX_ONLINE
        );
        thread::sleep(Duration::from_millis(2));
    }
}

fn adjacent_layout(
    host: &mut TestMachine,
    a: &TestMachine,
    b: &TestMachine,
) -> crate::topology::Topology {
    use crate::{
        config::Side,
        topology::{Link, RemoteNode, Topology},
    };
    let a_node = format!("peer:{}", a.id);
    let b_node = format!("peer:{}", b.id);
    let link = |from: &str, to: &str, from_span: [u16; 2], to_span: [u16; 2]| Link {
        from: from.into(),
        from_side: Side::Right,
        from_span,
        to: to.into(),
        to_side: Side::Left,
        to_span,
        bidirectional: true,
    };
    host.engine.platform_displays(
        vec!["display:start".into(), "display:end".into()],
        Some("display:start".into()),
    );
    Topology {
        remote_nodes: vec![
            RemoteNode {
                id: a_node.clone(),
                rect: [1920, 0, 1920, 1080],
            },
            RemoteNode {
                id: b_node.clone(),
                rect: [3840, 0, 1600, 900],
            },
        ],
        links: vec![
            link("display:start", &a_node, [200, 60000], [300, 59000]),
            link(&a_node, &b_node, [10000, 50000], [12000, 48000]),
            link(&b_node, "display:end", [10000, 50000], [15000, 45000]),
        ],
    }
}

#[test]
fn legacy_edge_requires_no_nodes_and_no_links() {
    let mut layout =
        crate::topology::Topology::legacy(uuid::Uuid::from_u128(1), crate::config::Side::Left);
    assert!(!layout.uses_legacy_edge());
    let links = std::mem::take(&mut layout.links);
    assert!(!layout.uses_legacy_edge());
    layout.remote_nodes.clear();
    assert!(layout.uses_legacy_edge());
    layout.links = links;
    assert!(!layout.uses_legacy_edge());
}

#[test]
fn enhanced_edge_routes_a_to_b_and_returns_to_an_explicit_local_display() {
    use crate::{config::Side, topology::Destination};
    let (mut host, mut a, mut b) = online_pool();
    let layout = adjacent_layout(&mut host, &a, &b);
    host.engine.command(
        40,
        Command::SaveLayout {
            config_revision: 0,
            topology: layout.clone(),
        },
        Instant::now(),
    );
    host.engine.command(
        41,
        Command::SaveLayout {
            config_revision: 0,
            topology: layout.clone(),
        },
        Instant::now(),
    );
    host.pump();
    assert_eq!(host.complete(40), Some(Outcome::Ok));
    assert_eq!(host.complete(41), Some(Outcome::Busy));
    assert_eq!(host.engine.configuration().revision, 1);
    assert_eq!(host.engine.configuration().topology, layout);
    test_switch(&mut host, a.id, 42);
    pump_pool(&mut host, &mut a, &mut b, |host, a, _| {
        host.complete(42) == Some(Outcome::Ok)
            && matches!(a.engine.input_mode(), InputMode::Receiving { .. })
    });
    assert_eq!(
        a.engine.edge_return(1, 5000, Instant::now()),
        Outcome::Invalid
    );
    assert_eq!(a.engine.edge_return(1, 30000, Instant::now()), Outcome::Ok);
    pump_pool(
        &mut host,
        &mut a,
        &mut b,
        |host, _, b| matches!(host.engine.input_mode(), InputMode::Remote { peer, .. } if peer == b.id),
    );
    assert!(b.events.iter().any(|event| matches!(
        event,
        Event::Platform {
            action: PlatformAction::PrepareReceiver {
                edge: 0,
                position: 30000,
                ..
            },
            ..
        }
    )));
    assert_eq!(b.engine.edge_return(1, 20000, Instant::now()), Outcome::Ok);
    pump_pool(&mut host, &mut a, &mut b, |host, _, b| {
        host.engine.input_mode() == InputMode::Local && b.engine.input_mode() == InputMode::Local
    });
    assert!(host.events.iter().any(|event| matches!(event, Event::Platform {
        action: PlatformAction::RestoreDisplay(Destination { node, side: Side::Left, position: 22500 }), ..
    } if node == "display:end")));
}

#[test]
fn slow_release_does_not_consume_destination_activation_time() {
    let (mut host, mut a, mut b) = active_with_pressed_key();
    let start = Instant::now();
    host.engine.command(
        32,
        Command::Switch {
            target: b.id,
            edge: 4,
            position: 0,
        },
        start,
    );
    let Some(Event::Platform {
        ticket,
        action: PlatformAction::RestoreCapture { .. },
    }) = host.engine.pop_event()
    else {
        panic!("missing controller restore");
    };
    pump_pool(&mut host, &mut a, &mut b, |host, _, _| {
        host.engine.snapshot().remote_release == "confirmed"
    });
    let nearly_expired = start + Duration::from_millis(1400);
    host.engine
        .platform_result(PlatformResult { ticket, ok: true }, nearly_expired);
    host.engine.tick_handoff(nearly_expired);
    host.engine.tick_lease(start + Duration::from_millis(1600));
    pump_pool(&mut host, &mut a, &mut b, |host, _, _| {
        host.complete(32) == Some(Outcome::Ok)
    });
    assert!(matches!(host.engine.input_mode(), InputMode::Remote { peer, .. } if peer == b.id));
}

#[test]
fn migrated_primary_seam_is_bound_once_and_never_moves_to_a_replacement() {
    let mut host = TestMachine::new(Role::Controller);
    let peer = Uuid::from_u128(55);
    host.engine.config.topology =
        crate::topology::Topology::legacy(peer, crate::config::Side::Right);
    host.engine
        .platform_displays(vec!["display:a".into()], Some("display:a".into()));
    assert_eq!(
        host.engine.configuration().topology.links[0].from,
        "display:a"
    );
    host.engine
        .platform_displays(vec!["display:b".into()], Some("display:b".into()));
    assert_eq!(
        host.engine.configuration().topology.links[0].from,
        "display:a"
    );
    assert!(!host.engine.displays.contains("display:a"));
}

#[test]
fn authenticated_platform_supports_legacy_peers() {
    let (left, right) = pair_and_ready();
    let mut hello = right.engine.hello().unwrap();
    let known = hello.caps & !(wire::HOST_WINDOWS | wire::HOST_MACOS);
    assert_eq!(
        left.engine.device_states()[&right.id].platform,
        hello.platform()
    );
    hello.caps = known;
    assert_eq!(hello.platform(), None);
    let legacy = hello.clone();
    hello.caps |= wire::HOST_WINDOWS;
    assert_eq!(hello.platform(), Some("windows"));
    assert_eq!(legacy.negotiate(&hello), legacy.negotiate(&legacy));
    hello.caps |= wire::HOST_MACOS;
    assert_eq!(hello.platform(), None);
    hello.caps = known | wire::HOST_MACOS;
    assert_eq!(hello.platform(), Some("macos"));
}

#[test]
fn mac_pointer_speed_never_enters_the_strict_shared_config() {
    use crate::config::{Device, Hotkey, Modifier, SettingsPatch, Side};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("kvm.json");
    let id = Uuid::from_u128(42);
    let mut config = Config::default();
    config.devices.insert(
        id,
        Device {
            alias: "Desk".into(),
            manual_endpoints: vec!["192.0.2.1:47823".into()],
        },
    );
    config.hotkeys.switch.insert(
        id.to_string(),
        Hotkey {
            mods: vec![Modifier::Control],
            hid: 40,
        },
    );
    config.topology = crate::topology::Topology::legacy(id, Side::Left);
    config.save(&path).unwrap();
    let mut json = serde_json::to_value(&config).unwrap();
    let device = &mut json["devices"][id.to_string()];
    assert_eq!(
        *device,
        serde_json::json!({"alias":"Desk", "manualEndpoints":["192.0.2.1:47823"]})
    );
    device["windowsPointerPercent"] = serde_json::json!(125);
    assert!(Config::from_json(&serde_json::to_vec(&json).unwrap()).is_err());
    let patch = serde_json::json!({"windowsPointer": {"id": id, "percent": 125}});
    assert!(serde_json::from_value::<SettingsPatch>(patch).is_err());
    assert_eq!(Config::load(&path).unwrap(), config);
}

fn change_role(machine: &mut TestMachine, role: Role) {
    let patch = serde_json::from_value(serde_json::json!({"role":role})).unwrap();
    let now = Instant::now();
    assert_eq!(
        machine
            .engine
            .apply_settings(machine.engine.config.revision, patch, now),
        Outcome::Ok
    );
    machine
        .engine
        .platform_changed(role.receives(), role.controls(), 2, now);
}

#[test]
fn device_trust_same_role_pairing_survives_role_changes_and_reverses() {
    for role in [Role::Controller, Role::Receiver] {
        let mut a = TestMachine::new(role);
        let mut b = TestMachine::new(role);
        let id = begin_pair(&mut a, &mut b);
        assert_eq!(b.engine.pending_pair().unwrap().direction, "both");
        b.engine
            .command(2, Command::Approve { id, allow: true }, Instant::now());
        b.engine
            .config
            .devices
            .entry(a.id)
            .or_default()
            .manual_endpoints
            .push(a.engine.listening().unwrap().to_string());
        pump_until(&mut a, &mut b, |a, b| {
            a.complete(1) == Some(Outcome::Ok) && b.complete(2) == Some(Outcome::Ok)
        });
        let original = a.engine.peers()[&b.id].clone();
        assert!(!original.inbound_control && !original.outbound_control);
        assert!(!a.engine.peer_ready(b.id) && !b.engine.peer_ready(a.id));
        if role == Role::Controller {
            pump_until(&mut a, &mut b, |a, b| {
                a.engine.reconnect[&b.id].backoff.0 > 0 && b.engine.reconnect[&a.id].backoff.0 > 0
            });
            assert!(!a.engine.reconnect[&b.id].blocked);
            change_role(&mut b, Role::Receiver);
        } else {
            change_role(&mut a, Role::Controller);
        }
        pump_until(&mut a, &mut b, |a, b| a.engine.peer_ready(b.id));
        test_switch(&mut a, b.id, 3);
        check_lease(&mut a, &mut b, 3, 1);
        change_role(&mut a, Role::Receiver);
        change_role(&mut b, Role::Both);
        pump_until(&mut a, &mut b, |a, b| b.engine.peer_ready(a.id));
        test_switch(&mut b, a.id, 4);
        check_lease(&mut b, &mut a, 4, 1);
        assert_eq!(a.engine.peers()[&b.id], original);
        assert_eq!(
            b.events
                .iter()
                .filter(|e| matches!(e, Event::PairPrompt(_)))
                .count(),
            1
        );
    }
}

#[test]
fn device_trust_legacy_one_way_roles_reconnect_without_reapproval() {
    let (mut a, mut b) = pair_and_ready();
    b.engine
        .config
        .devices
        .entry(a.id)
        .or_default()
        .manual_endpoints
        .push(a.engine.listening().unwrap().to_string());
    let old = std::fs::read_to_string(&b.trust).unwrap();
    let json: serde_json::Value = serde_json::from_str(&old).unwrap();
    let peer = &json["peers"][a.id.to_string()];
    assert!(peer.get("enabled").is_none());
    assert_eq!(peer["outboundControl"], false);
    change_role(&mut a, Role::Receiver);
    change_role(&mut b, Role::Controller);
    pump_until(&mut a, &mut b, |a, b| b.engine.peer_ready(a.id));
    test_switch(&mut b, a.id, 5);
    check_lease(&mut b, &mut a, 5, 1);
    assert_eq!(std::fs::read_to_string(&b.trust).unwrap(), old);
    change_role(&mut a, Role::Both);
    change_role(&mut b, Role::Both);
    pump_until(&mut a, &mut b, |a, b| {
        a.engine.peer_ready(b.id) && b.engine.peer_ready(a.id)
    });
}

#[test]
fn device_trust_remote_disable_rejects_retry_then_recovers_automatically() {
    let (mut a, mut b) = pair_and_ready();
    let endpoint = b.endpoint();
    let extra = Identity::generate().unwrap();
    b.engine
        .trust
        .allow(
            extra.id(),
            Peer::paired("other".into(), extra.fingerprint(), true, false).unwrap(),
        )
        .unwrap();
    assert_eq!(
        b.engine
            .set_device_enabled(extra.id(), false, Instant::now()),
        Outcome::Ok
    );
    test_switch(&mut a, b.id, 3);
    pump_until(&mut a, &mut b, |a, b| {
        a.complete(3) == Some(Outcome::Ok) && b.engine.receiver_input_pending()
    });
    let snap = a.engine.snapshot();
    let InputMode::Remote { epoch, .. } = snap.input else {
        panic!()
    };
    a.engine.accept_input(
        snap.generation,
        epoch,
        pool_key(wire::KeyAction::Down),
        Instant::now(),
    );
    pump_until(&mut a, &mut b, |_, b| !b.injected.is_empty());
    assert_eq!(
        b.engine
            .set_device_enabled(extra.id(), true, Instant::now()),
        Outcome::Busy
    );
    assert_eq!(
        b.engine.set_device_enabled(a.id, false, Instant::now()),
        Outcome::Ok
    );
    assert_eq!(b.engine.input_mode(), InputMode::Local);
    assert!(b.engine.release_pending());
    assert_eq!(
        b.engine
            .set_device_enabled(extra.id(), true, Instant::now()),
        Outcome::Busy
    );
    pump_until(&mut a, &mut b, |a, b| {
        a.engine.input_mode() == InputMode::Local
            && b.released == [pool_key(wire::KeyAction::Up)]
            && a.engine.reconnect[&b.id].backoff.0 >= 2
    });
    assert!(!a.engine.reconnect[&b.id].blocked);
    assert_eq!(a.engine.reconnect[&b.id].explicit, Some(endpoint));
    assert_eq!(
        b.engine.device_states()[&a.id].session,
        SessionState::Offline
    );
    assert!(!b.engine.trust.load().unwrap()[&extra.id()].enabled);
    assert_eq!(
        b.engine.set_device_enabled(a.id, true, Instant::now()),
        Outcome::Ok
    );
    pump_until(&mut a, &mut b, |a, b| a.engine.peer_ready(b.id));
    assert_eq!(b.engine.input_mode(), InputMode::Local);
}

#[test]
fn device_trust_local_disable_blocks_switch_pair_and_dial_without_losing_settings() {
    let (mut a, mut b) = pair_and_ready();
    let old = a.engine.peers()[&b.id].clone();
    a.engine.config.devices.entry(b.id).or_default().alias = "Desk".into();
    a.engine.config.topology = crate::topology::Topology::legacy(b.id, crate::config::Side::Right);
    a.engine.config.hotkeys.switch.insert(
        b.id.to_string(),
        crate::config::Hotkey {
            mods: vec![crate::config::Modifier::Control],
            hid: 40,
        },
    );
    let config = a.engine.config.clone();
    test_switch(&mut a, b.id, 3);
    pump_until(&mut a, &mut b, |a, _| a.complete(3) == Some(Outcome::Ok));
    a.engine.command(
        4,
        Command::SetDeviceEnabled {
            peer: b.id,
            enabled: false,
        },
        Instant::now(),
    );
    assert_eq!(a.engine.input_mode(), InputMode::Local);
    assert!(a.engine.release_pending());
    assert!(a.engine.links.iter().all(|link| !link.matches_peer(b.id)));
    pump_until(&mut a, &mut b, |a, b| {
        !a.engine.release_pending() && b.engine.input_mode() == InputMode::Local
    });
    let now = Instant::now();
    assert_eq!(a.complete(4), Some(Outcome::Ok));
    assert_eq!(a.engine.edge_peer(), None);
    assert_eq!(a.engine.switch(5, b.id, 2, 0, now), Outcome::Unauthorized);
    a.engine.command(
        6,
        Command::Connect {
            peer: b.id,
            endpoint: Some(b.endpoint()),
        },
        now,
    );
    a.engine.command(
        7,
        Command::Pair {
            expected: Some(b.id),
            endpoint: b.endpoint(),
        },
        now,
    );
    a.pump();
    assert_eq!(a.complete(6), Some(Outcome::Unauthorized));
    assert_eq!(a.complete(7), Some(Outcome::Unauthorized));
    a.engine.command(
        8,
        Command::Pair {
            expected: None,
            endpoint: b.endpoint(),
        },
        now,
    );
    pump_until(&mut a, &mut b, |a, _| a.complete(8).is_some());
    assert_eq!(a.complete(8), Some(Outcome::Unauthorized));
    assert!(!a.engine.trust.load().unwrap()[&b.id].enabled);
    assert_eq!(a.engine.configuration(), &config);
    assert_eq!(
        a.engine
            .save_layout(config.revision, config.topology.clone(), now),
        Outcome::Ok
    );
    assert_eq!(
        a.engine.set_device_enabled(b.id, true, Instant::now()),
        Outcome::Ok
    );
    assert_eq!(a.engine.trust.load().unwrap()[&b.id], old);
    pump_until(&mut a, &mut b, |a, b| a.engine.peer_ready(b.id));
    a.engine.command(9, Command::Forget(b.id), Instant::now());
    assert_eq!(
        a.engine.set_device_enabled(b.id, true, Instant::now()),
        Outcome::Unauthorized
    );
    assert!(!a.engine.peers().contains_key(&b.id));
    assert!(!a.engine.reconnect.contains_key(&b.id));
}

#[test]
fn device_trust_disable_cancels_inflight_pair_retry_resolver_and_handoff() {
    let (mut host, mut a, mut b) = online_pool();
    let now = Instant::now();
    test_switch(&mut host, a.id, 30);
    pump_pool(&mut host, &mut a, &mut b, |host, _, _| {
        host.complete(30) == Some(Outcome::Ok)
    });
    test_switch(&mut host, b.id, 31);
    assert_eq!(host.engine.handoff_target(), Some(b.id));
    let (send, destination) = sync_channel(1);
    host.engine.resolving.insert(
        Some(b.id),
        Resolving {
            intent: Intent::Trust { peer: b.id },
            destination,
            deadline: now + Duration::from_secs(2),
            cancelled: false,
        },
    );
    host.engine.pair_retry = Some(PairRetry {
        intent: Intent::Pair {
            id: random_id().unwrap(),
            expected: Some(b.id),
            request: 32,
            retry_pin: Some(b.pin),
        },
        address: b.engine.listening().unwrap(),
        at: now,
    });
    assert_eq!(
        host.engine.set_device_enabled(b.id, false, Instant::now()),
        Outcome::Ok
    );
    assert_eq!(host.engine.handoff_target(), None);
    assert!(host.engine.pair_retry.is_none());
    assert!(host.engine.resolving[&Some(b.id)].cancelled);
    send.send(Ok(vec![b.engine.listening().unwrap()])).unwrap();
    host.pump();
    assert_eq!(host.complete(31), Some(Outcome::Cancelled));
    assert_eq!(host.complete(32), Some(Outcome::Cancelled));
    assert!(
        host.engine
            .links
            .iter()
            .all(|link| !link.matches_peer(b.id))
    );
    assert!(host.engine.peer_ready(a.id));
}

#[test]
fn device_trust_old_anonymous_handshake_cannot_survive_disable_and_reenable() {
    let (mut a, mut b) = pair_and_ready();
    pump_until(&mut a, &mut b, |a, b| {
        a.engine.links.len() == 1 && b.engine.links.len() == 1
    });
    a.engine.command(
        42,
        Command::Pair {
            expected: None,
            endpoint: b.endpoint(),
        },
        Instant::now(),
    );
    let deadline = Instant::now() + Duration::from_secs(2);
    while b.engine.links.len() == 1 {
        b.engine.accept_links(Instant::now());
        assert!(Instant::now() < deadline);
        thread::sleep(Duration::from_millis(2));
    }
    assert!(b.engine.links.iter().any(|link| link.auth.is_none()));
    for enabled in [false, true] {
        assert_eq!(
            b.engine.set_device_enabled(a.id, enabled, Instant::now()),
            Outcome::Ok
        );
    }
    pump_until(&mut a, &mut b, |a, _| a.complete(42).is_some());
    assert_ne!(a.complete(42), Some(Outcome::Ok));
    assert!(b.engine.pending_pair().is_none());
    pump_until(&mut a, &mut b, |a, b| a.engine.peer_ready(b.id));
}

#[test]
fn device_trust_disabling_peer_cancels_reverse_epoch_request() {
    let (mut dialer, mut listener) = ready_both_directions();
    test_switch(&mut listener, dialer.id, 55);
    assert_eq!(listener.engine.handoff_target(), Some(dialer.id));
    assert_eq!(
        listener
            .engine
            .set_device_enabled(dialer.id, false, Instant::now()),
        Outcome::Ok
    );
    assert_eq!(listener.engine.handoff_target(), None);
    pump_until(&mut dialer, &mut listener, |a, b| {
        !a.engine.peer_ready(b.id) && b.complete(55).is_some()
    });
    assert_ne!(listener.complete(55), Some(Outcome::Ok));
    assert_eq!(listener.engine.input_mode(), InputMode::Local);
}
