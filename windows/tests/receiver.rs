use keyarc_core::{
    config::{Config, DiscoverySettings, Role},
    discovery::Endpoint,
    identity::{Identity, Peer, TrustStore},
    input::ScanCode,
    session::{Command, Engine, Event, InputMode, PlatformAction, PlatformResult, SessionState},
    wire::{HID_KEYBOARD, Input, KeyAction},
};
use keyarc_windows::injector::{Backend, Geometry, Injector, Journal, Packet, Press, Rect};
use std::{
    cell::RefCell,
    collections::BTreeSet,
    io,
    rc::Rc,
    thread,
    time::{Duration, Instant},
};

#[derive(Clone, Default)]
struct MemoryJournal(Rc<RefCell<BTreeSet<Press>>>);

impl Journal for MemoryJournal {
    fn load(&self) -> io::Result<BTreeSet<Press>> {
        Ok(self.0.borrow().clone())
    }
    fn replace(&self, keys: &BTreeSet<Press>) -> io::Result<()> {
        self.0.replace(keys.clone());
        Ok(())
    }
}

#[derive(Clone)]
struct FakeDesktop(Rc<RefCell<DesktopState>>);

struct DesktopState {
    sent: Vec<Packet>,
    available: bool,
    physical: Option<Press>,
    reject_next: bool,
    writes: MemoryJournal,
}

const GEOMETRY: Geometry = Geometry {
    monitor: Rect {
        x: -1920,
        y: 0,
        width: 1920,
        height: 1080,
    },
    desktop: Rect {
        x: -1920,
        y: -100,
        width: 4480,
        height: 1540,
    },
};

impl FakeDesktop {
    fn new(writes: MemoryJournal) -> Self {
        Self(Rc::new(RefCell::new(DesktopState {
            sent: Vec::new(),
            available: true,
            physical: None,
            reject_next: false,
            writes,
        })))
    }
}

impl Backend for FakeDesktop {
    fn desktop_available(&self) -> bool {
        self.0.borrow().available
    }
    fn geometry(&self) -> Option<Geometry> {
        Some(GEOMETRY)
    }
    fn cursor(&self) -> Option<(i32, i32)> {
        Some((GEOMETRY.monitor.x, 500))
    }
    fn already_down(&self, press: Press) -> bool {
        self.0.borrow().physical == Some(press)
    }
    fn send(&mut self, packet: Packet) -> bool {
        let mut state = self.0.borrow_mut();
        if matches!(
            packet,
            Packet::Key { up: false, .. } | Packet::Button { down: true, .. }
        ) {
            assert!(
                !state.writes.load().unwrap().is_empty(),
                "A down must be journaled before it reaches the OS"
            );
        }
        if std::mem::take(&mut state.reject_next) {
            return false;
        }
        state.sent.push(packet);
        true
    }
}

fn key(usage: u16, action: KeyAction) -> Input {
    Input::Key {
        page: HID_KEYBOARD,
        usage,
        action,
    }
}

#[test]
fn injected_keys_buttons_and_axes_use_physical_packets() {
    let journal = MemoryJournal::default();
    let desktop = FakeDesktop::new(journal.clone());
    let mut injector = Injector::new(desktop.clone(), journal).unwrap();
    for input in [
        key(0xe4, KeyAction::Down),
        key(0xe4, KeyAction::Repeat),
        key(0xe4, KeyAction::Up),
        Input::Button {
            button: 5,
            down: true,
        },
        Input::Move { dx: -9, dy: 11 },
        Input::Wheel { x: -240, y: 120 },
        Input::Button {
            button: 5,
            down: false,
        },
    ] {
        assert!(injector.apply(PlatformAction::Inject(input), 1));
    }
    let control = ScanCode {
        make: 0x1d,
        is_extended: true,
    };
    assert_eq!(
        desktop.0.borrow().sent,
        [
            Packet::Key {
                scan: control,
                up: false
            },
            Packet::Key {
                scan: control,
                up: false
            },
            Packet::Key {
                scan: control,
                up: true
            },
            Packet::Button {
                button: 5,
                down: true
            },
            Packet::Move { dx: -9, dy: 11 },
            Packet::Vertical(120),
            Packet::Horizontal(-240),
            Packet::Button {
                button: 5,
                down: false
            },
        ]
    );
}

#[test]
fn entry_uses_virtual_origin_and_never_warps_for_hold_position() {
    let journal = MemoryJournal::default();
    let desktop = FakeDesktop::new(journal.clone());
    let mut injector = Injector::new(desktop.clone(), journal).unwrap();
    assert!(injector.apply(
        PlatformAction::PrepareReceiver {
            edge: 4,
            position: 60000,
            screen_gen: 4
        },
        4
    ));
    assert!(desktop.0.borrow().sent.is_empty());
    assert!(!injector.apply(
        PlatformAction::PrepareReceiver {
            edge: 0,
            position: 0,
            screen_gen: 3
        },
        4
    ));
    assert!(injector.apply(
        PlatformAction::PrepareReceiver {
            edge: 0,
            position: 0,
            screen_gen: 4
        },
        4
    ));
    assert_eq!(
        desktop.0.borrow().sent,
        [Packet::Absolute {
            x: 8 * 65_535 / 4479,
            y: 100 * 65_535 / 1539
        },]
    );
}

#[test]
fn startup_recovers_uncertain_press_once_and_preserves_local_keys() {
    let journal = MemoryJournal::default();
    let desktop = FakeDesktop::new(journal.clone());
    let mut injector = Injector::new(desktop.clone(), journal.clone()).unwrap();
    desktop.0.borrow_mut().physical = Some(Press::Key(4));
    assert!(injector.apply(PlatformAction::Inject(key(4, KeyAction::Down)), 1));
    assert!(injector.apply(PlatformAction::Release(key(4, KeyAction::Up)), 1));
    assert!(desktop.0.borrow().sent.is_empty());
    desktop.0.borrow_mut().physical = Some(Press::Button(4));
    for down in [true, false] {
        assert!(injector.apply(PlatformAction::Inject(Input::Button { button: 4, down }), 1));
    }
    assert!(journal.load().unwrap().is_empty());
    assert!(desktop.0.borrow().sent.is_empty());
    desktop.0.borrow_mut().physical = None;
    desktop.0.borrow_mut().reject_next = true;
    assert!(!injector.apply(
        PlatformAction::Inject(Input::Button {
            button: 4,
            down: true
        }),
        1
    ));
    assert_eq!(journal.load().unwrap(), BTreeSet::from([Press::Button(4)]));
    drop(injector);
    let mut restarted = Injector::new(desktop.clone(), journal.clone()).unwrap();
    desktop.0.borrow_mut().available = false;
    assert!(!restarted.clear_all());
    desktop.0.borrow_mut().available = true;
    assert!(restarted.clear_all());
    assert!(restarted.clear_all());
    assert!(journal.load().unwrap().is_empty());
    assert_eq!(
        desktop.0.borrow().sent,
        [Packet::Button {
            button: 4,
            down: false
        }]
    );
}

#[test]
fn completed_click_is_consumed_before_checking_timeout_after_a_scheduling_stall() {
    let (_scratch, mut mac, mut win) = connected_pair();
    let InputMode::Remote { epoch, .. } = mac.input_mode() else {
        panic!("missing lease")
    };
    let generation = win.receiving_generation();
    let (tx, acks) = std::sync::mpsc::sync_channel(1);
    for down in [true, false] {
        let input = Input::Button { button: 1, down };
        mac.accept_input(mac.input_generation(), epoch, input, Instant::now());
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            assert!(Instant::now() < deadline);
            mac.tick(Instant::now());
            win.tick(Instant::now());
            if let Some(Event::Platform {
                ticket,
                action: PlatformAction::Inject(value),
            }) = win.pop_event()
            {
                assert_eq!(value, input);
                tx.send(PlatformResult { ticket, ok: true }).unwrap();
                break;
            }
            thread::sleep(Duration::from_millis(2));
        }
        // SendInput succeeded on time. The session thread resumes after 100 ms.
        thread::sleep(Duration::from_millis(120));
        keyarc_windows::session::drive(&mut win, &acks, |engine, _| {
            assert_eq!(engine.receiving_generation(), generation);
            assert!(engine.receiver_platform_ready());
            Ok(false)
        })
        .unwrap();
    }
}

#[test]
fn tls_lease_survives_four_seconds_of_blocked_ui() {
    use keyarc_windows::session;
    let (_scratch, mut mac, mut win) = connected_pair();
    let (resume, blocked) = std::sync::mpsc::sync_channel::<()>(1);
    let receiver = session::spawn(move || {
        let generation = win.receiving_generation();
        assert_ne!(generation, 0);
        let (_tx, acks) = std::sync::mpsc::sync_channel(1);
        session::drive(&mut win, &acks, |engine, _| {
            assert_eq!(engine.receiving_generation(), generation);
            Ok(matches!(
                blocked.try_recv(),
                Err(std::sync::mpsc::TryRecvError::Empty)
            ))
        })
    })
    .unwrap();
    let controller = thread::spawn(move || {
        let lease = mac.input_mode();
        let deadline = Instant::now() + Duration::from_millis(4200);
        while Instant::now() < deadline {
            mac.tick(Instant::now());
            assert_eq!(mac.input_mode(), lease);
            thread::sleep(Duration::from_millis(5));
        }
        mac
    });
    thread::sleep(Duration::from_secs(4));
    let _mac = controller.join().unwrap();
    resume.send(()).unwrap();
    receiver.join().unwrap().unwrap();
}

fn pump(
    mac: &mut Engine,
    win: &mut Engine,
    injector: &mut Injector<FakeDesktop, MemoryJournal>,
    done: impl Fn(&Engine, &Engine) -> bool,
) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while !done(mac, win) {
        let now = Instant::now();
        assert!(
            now < deadline,
            "Mac {:?}; Windows {:?}",
            mac.snapshot(),
            win.snapshot()
        );
        mac.tick(now);
        win.tick(now);
        while let Some(event) = mac.pop_event() {
            if let Event::Platform { ticket, .. } = event {
                mac.platform_result(PlatformResult { ticket, ok: true }, now);
            }
        }
        while let Some(event) = win.pop_event() {
            if let Event::Platform { ticket, action } = event {
                let ok = injector.apply(action, 1);
                win.platform_result(PlatformResult { ticket, ok }, now);
            }
        }
        thread::sleep(Duration::from_millis(2));
    }
}

fn connected_pair() -> (tempfile::TempDir, Engine, Engine) {
    let scratch = tempfile::tempdir().unwrap();
    let controller = Identity::generate().unwrap();
    let receiver = Identity::generate().unwrap();
    let receiver_id = receiver.id();
    let controller_trust = TrustStore::new(scratch.path().join("mac.json"));
    let receiver_trust = TrustStore::new(scratch.path().join("win.json"));
    controller_trust
        .allow(
            receiver_id,
            Peer::paired("Windows".into(), receiver.fingerprint(), true, false).unwrap(),
        )
        .unwrap();
    receiver_trust
        .allow(
            controller.id(),
            Peer::paired("Mac".into(), controller.fingerprint(), false, true).unwrap(),
        )
        .unwrap();
    let config = |role| Config {
        role,
        enabled: true,
        discovery: DiscoverySettings { mdns: false },
        ..Config::default()
    };
    let bind = || Some("127.0.0.1:0".parse().unwrap());
    let mut mac = Engine::new(
        config(Role::Controller),
        controller,
        controller_trust,
        None,
        bind(),
    )
    .unwrap();
    let mut win = Engine::new(
        config(Role::Receiver),
        receiver,
        receiver_trust,
        None,
        bind(),
    )
    .unwrap();
    let now = Instant::now();
    mac.platform_changed(false, true, 1, now);
    win.platform_changed(true, false, 1, now);
    mac.command(
        1,
        Command::Connect {
            peer: receiver_id,
            endpoint: win.listening().map(Endpoint::Ip),
        },
        now,
    );

    let journal = MemoryJournal::default();
    let desktop = FakeDesktop::new(journal.clone());
    let mut injector = Injector::new(desktop.clone(), journal.clone()).unwrap();

    pump(&mut mac, &mut win, &mut injector, |mac, _| {
        mac.snapshot().peer_ready
    });
    mac.command(
        2,
        Command::Switch {
            target: receiver_id,
            edge: 4,
            position: 0,
        },
        Instant::now(),
    );
    pump(&mut mac, &mut win, &mut injector, |mac, win| {
        matches!(mac.snapshot().input, InputMode::Remote { .. })
            && matches!(win.snapshot().input, InputMode::Receiving { .. })
    });
    (scratch, mac, win)
}

#[test]
fn tls_to_windows_driver_releases_on_disconnect() {
    let (_scratch, mut mac, mut win) = connected_pair();
    let journal = MemoryJournal::default();
    let desktop = FakeDesktop::new(journal.clone());
    let mut injector = Injector::new(desktop.clone(), journal.clone()).unwrap();
    let snap = mac.snapshot();
    let InputMode::Remote { epoch, .. } = snap.input else {
        panic!("missing lease");
    };
    desktop.0.borrow_mut().physical = Some(Press::Key(0x47));
    for input in [
        key(0x47, KeyAction::Down),
        key(0x47, KeyAction::Repeat),
        key(0x47, KeyAction::Up),
        key(0x01, KeyAction::Down),
        key(0x01, KeyAction::Repeat),
        key(0x01, KeyAction::Up),
        key(0xe3, KeyAction::Down),
        Input::Button {
            button: 5,
            down: true,
        },
    ] {
        mac.accept_input(snap.generation, epoch, input, Instant::now());
    }
    pump(&mut mac, &mut win, &mut injector, |_, _| {
        desktop.0.borrow().sent.len() == 2
    });
    assert!(
        matches!(win.snapshot().input, InputMode::Receiving { epoch: active, .. } if active == epoch)
    );
    mac.command(3, Command::NetworkChanged, Instant::now());
    pump(&mut mac, &mut win, &mut injector, |mac, win| {
        mac.snapshot().state == SessionState::Ready
            && win.snapshot().input == InputMode::Local
            && desktop.0.borrow().sent.len() == 4
    });
    assert_eq!(mac.snapshot().input, InputMode::Local);
    let gui = ScanCode {
        make: 0x5b,
        is_extended: true,
    };
    assert_eq!(
        desktop.0.borrow().sent,
        [
            Packet::Key {
                scan: gui,
                up: false
            },
            Packet::Button {
                button: 5,
                down: true
            },
            Packet::Button {
                button: 5,
                down: false
            },
            Packet::Key {
                scan: gui,
                up: true
            },
        ]
    );
    assert!(journal.load().unwrap().is_empty());
}

#[test]
fn receiver_release_clears_edge_feedback() {
    let journal = MemoryJournal::default();
    let mut injector = Injector::new(FakeDesktop::new(journal.clone()), journal).unwrap();
    assert!(injector.apply(
        PlatformAction::PrepareReceiver {
            edge: 4,
            position: 0,
            screen_gen: 1
        },
        1
    ));
    let edge = Config::default().edge;
    assert_eq!(
        injector.apply_with_edge(
            PlatformAction::Inject(Input::Move { dx: -4, dy: 0 }),
            1,
            20,
            &edge
        ),
        (true, None)
    );
    assert_eq!(injector.return_cue(&edge), Some((0, 0.25)));
    assert!(injector.clear_all());
    assert_eq!(injector.return_cue(&edge), None);
}

#[test]
fn physical_return_edge_uses_cursor_feedback_and_latches_until_retracted() {
    use keyarc_windows::injector::{EdgeSample, ReturnEdge};
    let mut edge = ReturnEdge::new(0);
    let mut config = keyarc_core::config::Config::default().edge;
    let rect = Rect {
        x: -800,
        y: -400,
        width: 800,
        height: 500,
    };
    let mut sample = EdgeSample {
        monitor: rect,
        before: (-799, -200),
        after: (-800, -200),
        delta: (-4, 0),
        dragging: false,
        now: 0,
    };
    assert_eq!(edge.sample(EdgeSample { ..sample }, &config), None);
    assert!(edge.progress(&config).is_some_and(|v| v > 0.0 && v < 1.0));
    assert_eq!(
        edge.sample(
            EdgeSample {
                after: (-750, -200),
                ..sample
            },
            &config
        ),
        None
    );
    assert_eq!(edge.progress(&config), None);
    edge.sample(EdgeSample { ..sample }, &config);
    sample.now = 119;
    assert_eq!(edge.sample(EdgeSample { ..sample }, &config), None);
    sample.now = 120;
    let normalized = (200 * 65_535 + 499 / 2) / 499;
    assert_eq!(
        edge.sample(EdgeSample { ..sample }, &config),
        Some(normalized as u16)
    );
    assert_eq!(edge.sample(EdgeSample { ..sample }, &config), None);
    assert_eq!(edge.progress(&config), None);
    config.resistance = false;
    sample.after.0 = -790;
    assert_eq!(edge.sample(EdgeSample { ..sample }, &config), None);
    sample.after.0 = -800;
    sample.dragging = true;
    assert_eq!(edge.sample(EdgeSample { ..sample }, &config), None);
    sample.dragging = false;
    sample.after.1 = -390;
    assert_eq!(edge.sample(EdgeSample { ..sample }, &config), None);
    sample.after.1 = -200;
    assert_eq!(edge.sample(sample, &config), Some(normalized as u16));
}

#[test]
fn return_edge_keeps_pressure_while_crossing_onto_adjacent_display() {
    use keyarc_windows::injector::{EdgeSample, ReturnEdge};
    let mut edge = ReturnEdge::new(1);
    let config = keyarc_core::config::Config::default().edge;
    let monitor = Rect {
        x: -800,
        y: -400,
        width: 800,
        height: 500,
    };
    let sample = |before, after, dx, now| EdgeSample {
        monitor,
        before: (before, -200),
        after: (after, -200),
        delta: (dx, 0),
        dragging: false,
        now,
    };
    assert_eq!(edge.sample(sample(-6, -2, 4, 0), &config), None);
    assert_eq!(edge.sample(sample(-2, 2, 4, 60), &config), None);
    assert_eq!(
        edge.sample(sample(2, 6, 4, 120), &config),
        Some(((200 * 65_535 + 499 / 2) / 499) as u16)
    );
    assert_eq!(edge.sample(sample(6, 9, 3, 125), &config), None);

    let mut edge = ReturnEdge::new(1);
    let mut config = config;
    config.resistance = false;
    assert_eq!(edge.sample(sample(10, 8, -2, 0), &config), None);
    assert_eq!(edge.sample(sample(8, 8, 0, 10), &config), None);
    assert!(edge.sample(sample(-5, 1, 6, 20), &config).is_some());
}
