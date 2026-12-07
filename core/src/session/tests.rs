use super::*;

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
        engine.platform_changed(
            role == Role::Receiver,
            role == Role::Controller,
            1,
            Instant::now(),
        );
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
            if let Event::Platform { ticket, action } = event {
                match action {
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
