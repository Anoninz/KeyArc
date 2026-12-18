use keyarc_core::{
    config::{Config, DiscoverySettings, Role},
    discovery::Endpoint,
    identity::{Identity, Peer, TrustStore},
    input::ScanCode,
    session::{Command, Engine, Event, InputMode, PlatformAction, PlatformResult, SessionState},
    wire::{HID_KEYBOARD, Input, KeyAction},
};
use keyarc_windows::injector::{
    Backend, Geometry, Injector, Journal, Packet, Press, ReceiverLease, Rect, SendGuard,
};
use keyarc_windows::local::{Bindings, chord};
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
struct FakeDesktop(
    Rc<RefCell<DesktopState>>,
    Rc<keyarc_windows::injector::Handoffs>,
);

struct DesktopState {
    sent: Vec<Packet>,
    origins: Vec<bool>,
    reserved: Option<(u16, u8)>,
    app: &'static str,
    reject_at: Option<usize>,
    available: bool,
    physical: Option<Press>,
    takeover_at_check: Option<Press>,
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
        Self(
            Rc::new(RefCell::new(DesktopState {
                sent: Vec::new(),
                origins: vec![],
                reserved: None,
                app: "test.exe",
                reject_at: None,
                available: true,
                physical: None,
                takeover_at_check: None,
                reject_next: false,
                writes,
            })),
            Rc::default(),
        )
    }
}

impl Backend for FakeDesktop {
    fn handoffs(&self) -> &keyarc_windows::injector::Handoffs {
        &self.1
    }
    fn desktop_available(&self) -> bool {
        let mut state = self.0.borrow_mut();
        if let Some(key) = state.takeover_at_check.take() {
            self.1.delivered(key);
        }
        state.available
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
    fn gesture_context(&self, bindings: &Bindings) -> Option<(usize, u32)> {
        let app = self.0.borrow().app;
        (!bindings.excluded(app)).then_some((app.as_ptr() as usize, 96))
    }
    fn reserved(&self, key: u16, mods: u8, _masked: u8) -> bool {
        self.0.borrow().reserved == Some((key, mods))
    }
    fn send_tagged(&mut self, packet: Packet, local: bool, guard: SendGuard) -> bool {
        guard.submit(&self.1, || {
            let mut state = self.0.borrow_mut();
            state.origins.push(local);
            if matches!(
                packet,
                Packet::Key { up: false, .. }
                    | Packet::Media { up: false, .. }
                    | Packet::Button { down: true, .. }
            ) {
                assert!(
                    !state.writes.load().unwrap().is_empty(),
                    "A down must be journaled before it reaches the OS"
                );
            }
            if std::mem::take(&mut state.reject_next) || state.reject_at == Some(state.sent.len()) {
                return false;
            }
            state.sent.push(packet);
            true
        })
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

fn settings(rules: &[(&str, &str)]) -> Bindings {
    Bindings {
        rules: rules
            .iter()
            .map(|(from, to)| (chord(from).unwrap(), false, chord(to).unwrap()))
            .collect(),
        gestures: vec![("R".into(), chord("ctrl+w").unwrap(), "close".into())],
        excluded: vec!["game.exe".into()],
        reverse: true,
        ..Default::default()
    }
}

type Driver = Injector<FakeDesktop, MemoryJournal>;

fn driver(rules: &[(&str, &str)]) -> (Driver, FakeDesktop, MemoryJournal) {
    let j = MemoryJournal::default();
    let d = FakeDesktop::new(j.clone());
    let mut i = Injector::new(d.clone(), j.clone()).unwrap();
    i.set_bindings(settings(rules).into());
    (i, d, j)
}

fn packet(hid: u16, up: bool) -> Packet {
    Packet::Key {
        scan: keyarc_core::input::hid_to_windows(hid).unwrap(),
        up,
    }
}
fn play(i: &mut Driver, inputs: &[Input]) {
    for &input in inputs {
        assert!(i.apply(PlatformAction::Inject(input), 1));
    }
}

#[test]
fn remote_keys_keep_down_mapping_and_do_not_reenter_or_leak_between_instances() {
    use KeyAction::*;
    let (mut a, d, j) = driver(&[("a", "ctrl+w"), ("ctrl+w", "q")]);
    let (mut b, other, _) = driver(&[]);
    play(&mut a, &[key(4, Down)]);
    play(&mut b, &[key(4, Down), key(4, Up)]);
    assert_eq!(other.0.borrow().sent, [packet(4, false), packet(4, true)]);
    assert_eq!(
        j.load().unwrap(),
        BTreeSet::from([Press::Key(224), Press::Key(26)])
    );
    a.set_bindings(settings(&[("a", "q")]).into());
    play(
        &mut a,
        &[key(4, Repeat), key(4, Up), key(4, Down), key(4, Up)],
    );
    assert_eq!(
        d.0.borrow().sent,
        [
            packet(224, false),
            packet(26, false),
            packet(26, false),
            packet(26, true),
            packet(224, true),
            packet(20, false),
            packet(20, true)
        ]
    );
    assert!(d.0.borrow().origins.iter().all(|local| *local));
    assert!(j.load().unwrap().is_empty());
}

#[test]
fn blocked_shortcuts_and_unissued_modifiers_never_acquire_ownership() {
    use KeyAction::*;
    for blocked in [false, true] {
        let (mut i, d, j) = driver(&[("a", "ctrl+w"), ("b", "ctrl+q")]);
        if blocked {
            d.0.borrow_mut().reserved = Some((26, 1));
        }
        play(&mut i, &[key(26, Down), key(4, Down), key(26, Up)]);
        assert_eq!(d.0.borrow().sent.len(), if blocked { 2 } else { 1 });
        play(&mut i, &[key(5, Down), key(5, Up)]);
        let expected = [
            packet(224, false),
            packet(20, false),
            packet(20, true),
            packet(224, true),
        ];
        assert!(d.0.borrow().sent.ends_with(&expected));
        play(&mut i, &[key(4, Up)]);
        assert_eq!(d.0.borrow().sent.len(), 6);
        assert!(j.load().unwrap().is_empty());
    }
}

#[test]
fn shared_output_and_modifiers_survive_either_source_order() {
    use KeyAction::*;
    for (first, second) in [(4, 5), (5, 4)] {
        let (mut i, d, j) = driver(&[("a", "ctrl+w"), ("b", "ctrl+w")]);
        play(
            &mut i,
            &[
                key(4, Down),
                key(5, Down),
                key(224, Down),
                key(first, Up),
                key(224, Up),
            ],
        );
        assert_eq!(d.0.borrow().sent, [packet(224, false), packet(26, false)]);
        play(&mut i, &[key(second, Up)]);
        assert_eq!(
            d.0.borrow().sent,
            [
                packet(224, false),
                packet(26, false),
                packet(26, true),
                packet(224, true)
            ]
        );
        assert!(j.load().unwrap().is_empty());
    }
}

#[test]
fn raw_modifier_is_temporarily_masked_only_for_its_own_rule() {
    use KeyAction::*;
    let (mut i, d, j) = driver(&[("rightCtrl+a", "b")]);
    play(
        &mut i,
        &[key(228, Down), key(4, Down), key(4, Up), key(228, Up)],
    );
    assert_eq!(
        d.0.borrow().sent,
        [
            packet(228, false),
            packet(228, true),
            packet(5, false),
            packet(228, false),
            packet(5, true),
            packet(228, true)
        ]
    );
    assert_eq!(d.0.borrow().origins, [false, true, true, true, true, false]);
    assert!(j.load().unwrap().is_empty());
}

#[test]
fn only_confirmed_mouse_vertical_is_reversed() {
    let (mut i, d, _) = driver(&[]);
    play(
        &mut i,
        &[
            Input::Wheel { x: 20, y: 120 },
            Input::MouseWheel { x: -40, y: 17 },
        ],
    );
    i.set_bindings(Bindings::default().into());
    play(&mut i, &[Input::MouseWheel { x: 0, y: -3 }]);
    assert_eq!(
        d.0.borrow().sent,
        [
            Packet::Vertical(120),
            Packet::Horizontal(20),
            Packet::Vertical(-17),
            Packet::Horizontal(-40),
            Packet::Vertical(-3)
        ]
    );
    assert_eq!(d.0.borrow().origins, [false, false, true, false, false]);
}

const RIGHT: Input = Input::Button {
    button: 2,
    down: true,
};
const UP: Input = Input::Button {
    button: 2,
    down: false,
};
const MOVE: Input = Input::Move { dx: 32, dy: 0 };

#[test]
fn right_click_gesture_exclusion_and_teardown_are_distinct() {
    let (mut i, d, j) = driver(&[]);
    play(&mut i, &[RIGHT, MOVE, UP]);
    let motion = Packet::Move { dx: 32, dy: 0 };
    assert_eq!(
        d.0.borrow().sent,
        [
            motion,
            packet(224, false),
            packet(26, false),
            packet(26, true),
            packet(224, true)
        ]
    );
    let click = [
        Packet::Button {
            button: 2,
            down: true,
        },
        Packet::Button {
            button: 2,
            down: false,
        },
    ];
    play(&mut i, &[RIGHT, UP]);
    assert!(d.0.borrow().sent.ends_with(&click));
    d.0.borrow_mut().app = r"C:\Apps\Game.exe";
    play(&mut i, &[RIGHT, MOVE, UP]);
    assert!(d.0.borrow().sent.ends_with(&[click[0], motion, click[1]]));
    assert_eq!(
        &d.0.borrow().origins[5..],
        [true, true, false, false, false]
    );
    d.0.borrow_mut().app = "test.exe";
    play(&mut i, &[RIGHT]);
    d.0.borrow_mut().app = "other.exe";
    play(&mut i, &[UP, RIGHT]);
    i.set_bindings(settings(&[("a", "b")]).into());
    play(&mut i, &[UP, RIGHT]);
    assert!(i.apply(PlatformAction::Release(UP), 1));
    play(&mut i, &[UP]);
    assert_eq!(d.0.borrow().sent.len(), 10);
    assert!(j.load().unwrap().is_empty());
}

#[test]
fn partial_send_lock_recovery_and_revoke_clear_real_targets_once() {
    use KeyAction::*;
    let (mut i, d, j) = driver(&[("a", "ctrl+w")]);
    d.0.borrow_mut().reject_at = Some(1);
    assert!(!i.apply(PlatformAction::Inject(key(4, Down)), 1));
    assert_eq!(
        j.load().unwrap(),
        BTreeSet::from([Press::Key(224), Press::Key(26)])
    );
    d.0.borrow_mut().available = false;
    assert!(!i.clear_all());
    d.0.borrow_mut().reject_at = None;
    d.0.borrow_mut().available = true;
    assert!(i.clear_all());
    assert!(i.clear_all());
    play(&mut i, &[key(4, Repeat), key(4, Up)]);
    assert_eq!(
        d.0.borrow().sent,
        [packet(224, false), packet(26, true), packet(224, true)]
    );
    assert!(j.load().unwrap().is_empty());
    play(&mut i, &[key(4, Down)]);
    assert!(i.apply(PlatformAction::Release(key(4, Up)), 1));
    assert_eq!(d.0.borrow().sent.len(), 7);
    assert!(j.load().unwrap().is_empty());
}

#[test]
fn journal_accepts_only_supported_media_and_balances_them() {
    for vk in [0xad, 0xae, 0xaf, 0xb0, 0xb1, 0xb3] {
        let code = 256 + vk;
        assert_eq!(Press::from_code(code), Some(Press::Key(code)));
        let (mut i, d, j) = driver(&[]);
        let mut b = settings(&[("a", "b")]);
        b.rules[0].2.key = code;
        i.set_bindings(b.into());
        play(&mut i, &[key(4, KeyAction::Down)]);
        assert_eq!(j.load().unwrap(), BTreeSet::from([Press::Key(code)]));
        assert!(i.clear_all());
        assert_eq!(
            d.0.borrow().sent,
            [
                Packet::Media { vk, up: false },
                Packet::Media { vk, up: true }
            ]
        );
    }
    assert_eq!(Press::from_code(0x1b2), None);
}

#[test]
fn only_current_ordered_receiver_tickets_can_inject_or_release() {
    use keyarc_core::session::Ticket;
    let mut lease = ReceiverLease::default();
    let prepare = PlatformAction::PrepareReceiver {
        edge: 4,
        position: 0,
        screen_gen: 1,
    };
    let inject = PlatformAction::Inject(RIGHT);
    let release = PlatformAction::Release(UP);
    let t = |generation, epoch, action_id| Ticket {
        generation,
        epoch,
        action_id,
    };
    assert!(lease.accept(t(3, 1, 1), &prepare, false));
    assert!(!lease.accept(t(3, 2, 2), &inject, true));
    assert!(!lease.accept(t(3, 1, 2), &inject, false));
    assert!(lease.accept(t(3, 1, 2), &inject, true));
    assert!(!lease.accept(t(3, 1, 2), &inject, true));
    assert!(lease.accept(t(3, 1, 3), &release, false));
    assert!(!lease.accept(t(3, 1, 4), &inject, true));
    assert!(lease.accept(t(4, 2, 5), &prepare, false));
    assert!(!lease.accept(t(3, 1, 6), &release, false));
    assert!(lease.accept(t(4, 2, 7), &inject, true));
}

#[test]
fn pending_right_never_arms_an_edge_or_clicks_after_takeover() {
    let (mut i, d, j) = driver(&[]);
    assert!(i.apply(
        PlatformAction::PrepareReceiver {
            edge: 4,
            position: 0,
            screen_gen: 1
        },
        1
    ));
    let mut edge = Config::default().edge;
    edge.enabled = true;
    edge.resistance = false;
    play(&mut i, &[RIGHT]);
    let movement = Input::Move { dx: -50, dy: 0 };
    assert_eq!(
        i.apply_with_edge(PlatformAction::Inject(movement), 1, 10, &edge),
        (true, None)
    );
    assert!(i.return_cue(&edge).is_none());
    assert!(i.clear_all());
    play(&mut i, &[UP]);
    assert_eq!(d.0.borrow().sent, [Packet::Move { dx: -50, dy: 0 }]);
    assert!(j.load().unwrap().is_empty());
}

#[test]
fn plain_kvm_and_gesture_emergency_targets_never_reach_the_backend() {
    use KeyAction::*;
    let (mut i, d, j) = driver(&[]);
    d.0.borrow_mut().reserved = Some((26, 1));
    play(
        &mut i,
        &[
            key(224, Down),
            key(26, Down),
            key(26, Repeat),
            key(26, Up),
            key(224, Up),
            RIGHT,
            MOVE,
            UP,
        ],
    );
    assert_eq!(
        d.0.borrow().sent,
        [
            packet(224, false),
            packet(224, true),
            Packet::Move { dx: 32, dy: 0 }
        ]
    );
    assert!(j.load().unwrap().is_empty());
}

#[test]
fn consumed_ctrl_shared_with_another_mapping_is_masked_on_down_and_repeat() {
    use KeyAction::*;
    for reserved_mods in [0, 1] {
        let (mut i, d, j) = driver(&[("a", "ctrl+b"), ("ctrl+x", "w")]);
        d.0.borrow_mut().reserved = Some((26, reserved_mods));
        play(
            &mut i,
            &[key(4, Down), key(224, Down), key(27, Down), key(27, Repeat)],
        );
        let mut expected = vec![packet(224, false), packet(5, false)];
        if reserved_mods == 1 {
            for _ in 0..2 {
                expected.extend([packet(224, true), packet(26, false), packet(224, false)]);
            }
        }
        assert_eq!(d.0.borrow().sent, expected);
        assert!(j.load().unwrap().contains(&Press::Key(224)));
        play(&mut i, &[key(27, Up), key(224, Up)]);
        if reserved_mods == 1 {
            expected.push(packet(26, true));
        }
        assert_eq!(d.0.borrow().sent, expected);
        play(&mut i, &[key(4, Up)]);
        expected.extend([packet(5, true), packet(224, true)]);
        assert_eq!(d.0.borrow().sent, expected);
        assert!(j.load().unwrap().is_empty());
    }
}

#[test]
fn shared_w_without_ctrl_never_repeats_as_a_bare_w() {
    use KeyAction::*;
    let (mut i, d, j) = driver(&[("a", "ctrl+w")]);
    play(&mut i, &[key(26, Down), key(4, Down), key(26, Up)]);
    i.set_bindings(settings(&[]).into());
    play(&mut i, &[key(4, Repeat), key(4, Repeat), key(4, Up)]);
    assert_eq!(d.0.borrow().sent, [packet(26, false), packet(26, true)]);
    assert!(j.load().unwrap().is_empty());
}

#[test]
fn physical_takeover_inherits_only_its_own_output_and_only_for_this_debt() {
    use KeyAction::*;
    for late in [false, true] {
        let (mut i, d, j) = driver(&[("a", "ctrl+b")]);
        play(&mut i, &[key(4, Down)]);
        if late {
            // B is visited first. Simulate a local B down inside desktop_available.
            d.0.borrow_mut().takeover_at_check = Some(Press::Key(5));
        } else {
            d.1.delivered(Press::Key(224));
        }
        assert!(i.clear_all());
        assert!(i.clear_all());
        assert_eq!(
            d.0.borrow().sent,
            [
                packet(224, false),
                packet(5, false),
                packet(if late { 224 } else { 5 }, true)
            ]
        );
        assert!(!d.1.watching());
        assert!(j.load().unwrap().is_empty());
        play(&mut i, &[key(4, Down), key(4, Up)]);
        assert!(
            d.0.borrow()
                .sent
                .ends_with(&[packet(5, true), packet(224, true)])
        );
    }
}

#[test]
fn pending_local_mapping_only_inherits_delivered_targets() {
    use KeyAction::*;
    use keyarc_windows::local::{Effect, Remapper};
    let (mut i, d, j) = driver(&[("a", "ctrl+b")]);
    play(&mut i, &[key(4, Down), key(27, Down)]);
    let mut local = Remapper::default();
    assert!(local.key(
        &settings(&[("x", "ctrl+b")]),
        27,
        false,
        false,
        &[false; 256]
    ));
    for effect in &local.out {
        if let Effect::Key(key, true) = effect {
            d.1.queue(Press::Key(*key));
        }
    }
    assert!(!i.clear_all());
    // X is suppressed locally. Its remote output must still be released.
    assert_eq!(d.0.borrow().sent.last(), Some(&packet(27, true)));
    assert_eq!(
        j.load().unwrap(),
        BTreeSet::from([Press::Key(5), Press::Key(224)])
    );
    d.1.complete(Press::Key(224), true);
    d.1.complete(Press::Key(5), false);
    assert!(i.clear_all());
    assert_eq!(
        d.0.borrow().sent,
        [
            packet(224, false),
            packet(5, false),
            packet(27, false),
            packet(27, true),
            packet(5, true)
        ]
    );
    assert!(j.load().unwrap().is_empty());
}

#[test]
fn retry_after_lock_or_rejected_up_respects_later_raw_takeover() {
    use KeyAction::*;
    let (mut i, d, j) = driver(&[]);
    play(
        &mut i,
        &[
            key(4, Down),
            Input::Button {
                button: 1,
                down: true,
            },
        ],
    );
    d.0.borrow_mut().reject_next = true;
    assert!(!i.clear_all());
    assert_eq!(j.load().unwrap(), BTreeSet::from([Press::Button(1)]));
    d.0.borrow_mut().available = false;
    assert!(!i.clear_all());
    d.1.delivered(Press::Button(1));
    assert!(i.clear_all());
    d.0.borrow_mut().available = true;
    assert!(i.clear_all());
    assert_eq!(
        d.0.borrow().sent,
        [
            packet(4, false),
            Packet::Button {
                button: 1,
                down: true
            },
            packet(4, true)
        ]
    );
    assert!(j.load().unwrap().is_empty());
}

#[test]
fn temporary_mask_must_abort_instead_of_releasing_a_transferred_modifier() {
    use KeyAction::*;
    let (mut i, d, j) = driver(&[("ctrl+x", "w")]);
    play(&mut i, &[key(224, Down)]);
    d.0.borrow_mut().takeover_at_check = Some(Press::Key(224));
    assert!(!i.apply(PlatformAction::Inject(key(27, Down)), 1));
    assert!(j.load().unwrap().contains(&Press::Key(224)));
    assert!(i.clear_all());
    assert_eq!(d.0.borrow().sent, [packet(224, false)]);
    assert!(j.load().unwrap().is_empty());
}

#[test]
fn generic_modifiers_mask_both_sides_regardless_of_source_order() {
    use KeyAction::*;
    for (index, group) in ["ctrl", "shift", "alt", "cmd"].into_iter().enumerate() {
        for mapped_right in [false, true] {
            let left = 224 + index as u16;
            let right = left + 4;
            let (side, source) = if mapped_right {
                ("right", left)
            } else {
                ("left", right)
            };
            for source_first in [false, true] {
                let (mut i, d, j) = driver(&[]);
                let mut b = settings(&[
                    ("a", &format!("{side}{group}+b")),
                    (&format!("{group}+x"), "w"),
                ]);
                b.rules[0].1 = true;
                i.set_bindings(b.into());
                let order = if source_first {
                    [source, 4]
                } else {
                    [4, source]
                };
                play(&mut i, &[key(order[0], Down), key(order[1], Down)]);
                let before = d.0.borrow().sent.len();
                play(&mut i, &[key(27, Down), key(27, Repeat)]);
                let sequence = [
                    packet(left, true),
                    packet(right, true),
                    packet(26, false),
                    packet(left, false),
                    packet(right, false),
                ];
                assert_eq!(&d.0.borrow().sent[before..], [sequence, sequence].concat());
                play(&mut i, &[key(27, Up), key(order[0], Up), key(order[1], Up)]);
                assert!(j.load().unwrap().is_empty());
            }
        }
    }
}

#[test]
fn explicit_side_and_extra_modifiers_preserve_unconsumed_keys() {
    use KeyAction::*;
    for (from, masked, remaining) in [("rightCtrl+x", vec![228], 3), ("ctrl+x", vec![224, 228], 2)]
    {
        let (mut i, d, j) = driver(&[]);
        let mut b = settings(&[("a", "ctrl+b"), (from, "w")]);
        b.rules[1].1 = true;
        i.set_bindings(b.into());
        play(&mut i, &[key(4, Down), key(228, Down), key(225, Down)]);
        let before = d.0.borrow().sent.len();
        d.0.borrow_mut().reserved = Some((26, remaining));
        play(&mut i, &[key(27, Down), key(27, Up)]);
        assert_eq!(d.0.borrow().sent.len(), before);
        d.0.borrow_mut().reserved = None;
        play(&mut i, &[key(27, Down)]);
        let mut expected: Vec<_> = masked.iter().map(|&k| packet(k, true)).collect();
        expected.push(packet(26, false));
        expected.extend(masked.iter().map(|&k| packet(k, false)));
        assert_eq!(&d.0.borrow().sent[before..], expected);
        d.0.borrow_mut().reserved = Some((26, remaining));
        play(&mut i, &[key(27, Repeat)]);
        assert_eq!(&d.0.borrow().sent[before..], expected);
        assert!(i.clear_all());
        assert!(j.load().unwrap().is_empty());
    }
}

#[test]
fn matched_group_survives_source_release_without_matching_on_mapped_ctrl_alone() {
    use KeyAction::*;
    let (mut i, d, j) = driver(&[("a", "ctrl+b"), ("ctrl+x", "w")]);
    play(&mut i, &[key(4, Down), key(27, Down), key(27, Up)]);
    assert!(
        d.0.borrow()
            .sent
            .ends_with(&[packet(27, false), packet(27, true)])
    );
    play(
        &mut i,
        &[key(228, Down), key(27, Down), key(228, Up), key(27, Repeat)],
    );
    assert!(d.0.borrow().sent.ends_with(&[
        packet(224, true),
        packet(26, false),
        packet(224, false)
    ]));
    play(&mut i, &[key(27, Up), key(4, Up)]);
    assert!(j.load().unwrap().is_empty());
}

fn held_right() -> (Driver, FakeDesktop, MemoryJournal) {
    let (mut i, d, j) = driver(&[]);
    play(
        &mut i,
        &[key(224, KeyAction::Down), RIGHT, key(224, KeyAction::Up)],
    );
    assert_eq!(j.load().unwrap(), BTreeSet::from([Press::Button(2)]));
    d.1.queue(Press::Button(2));
    (i, d, j)
}

#[test]
fn failed_click_up_blocks_remote_cleanup_until_only_up_is_retried() {
    let (mut i, d, j) = held_right();
    let mut attempts = vec![];
    d.1.replay_right_click(|down| {
        assert!(!i.clear_all());
        attempts.push(down);
        down
    });
    assert!(!i.clear_all());
    d.1.queue(Press::Button(2));
    d.1.replay_right_click(|_| panic!("overlapping click replayed"));
    d.1.retry_right_up(|| {
        attempts.push(false);
        false
    });
    assert!(!i.clear_all());
    assert_eq!(j.load().unwrap(), BTreeSet::from([Press::Button(2)]));
    d.1.retry_right_up(|| {
        assert!(!i.clear_all());
        d.1.retry_right_up(|| panic!("reentrant retry"));
        attempts.push(false);
        true
    });
    d.1.retry_right_up(|| panic!("repeated successful up"));
    assert_eq!(attempts, [true, false, false, false]);
    assert!(i.clear_all());
    assert!(i.clear_all());
    assert_eq!(d.0.borrow().sent.len(), 3);
    assert!(j.load().unwrap().is_empty());
    assert!(!d.1.watching());
}

#[test]
fn failed_click_down_leaves_remote_release_and_complete_click_settles_it_once() {
    for down_ok in [false, true] {
        let (mut i, d, j) = held_right();
        let mut attempts = vec![];
        d.1.replay_right_click(|down| {
            attempts.push(down);
            down_ok
        });
        d.1.retry_right_up(|| panic!("unexpected up debt"));
        assert!(i.clear_all());
        assert!(i.clear_all());
        if down_ok {
            assert_eq!(attempts, [true, false]);
            assert_eq!(d.0.borrow().sent.len(), 3);
        } else {
            assert_eq!(attempts, [true]);
            assert_eq!(d.0.borrow().sent.len(), 4);
            assert_eq!(
                d.0.borrow().sent.last(),
                Some(&Packet::Button {
                    button: 2,
                    down: false
                })
            );
        }
        assert!(j.load().unwrap().is_empty());
    }
}

#[test]
fn physical_right_inherits_failed_replay_without_stale_up() {
    let (mut i, d, j) = held_right();
    d.1.replay_right_click(|down| down);
    let right = Press::Button(2);
    d.1.queue(right);
    d.1.retry_right_up(|| panic!("physical right still pending"));
    d.1.complete(right, true);
    d.1.retry_right_up(|| panic!("must not release a newer local right"));
    assert!(i.clear_all());
    assert_eq!(d.0.borrow().sent.len(), 3);
    assert!(j.load().unwrap().is_empty());
}

#[test]
fn mixed_groups_keep_the_output_side_and_restore_only_still_held_modifiers() {
    use KeyAction::*;
    let (mut i, d, j) = driver(&[("a", "ctrl+rightShift+b"), ("ctrl+shift+x", "leftCtrl+w")]);
    play(&mut i, &[key(4, Down), key(228, Down), key(225, Down)]);
    let before = d.0.borrow().sent.len();
    play(&mut i, &[key(27, Down)]);
    assert_eq!(
        &d.0.borrow().sent[before..],
        [
            packet(225, true),
            packet(228, true),
            packet(229, true),
            packet(26, false),
            packet(225, false),
            packet(228, false),
            packet(229, false)
        ]
    );
    play(&mut i, &[key(4, Up), key(225, Up), key(27, Repeat)]);
    assert!(d.0.borrow().sent.ends_with(&[
        packet(228, true),
        packet(26, false),
        packet(228, false)
    ]));
    play(&mut i, &[key(27, Up), key(228, Up)]);
    assert!(
        d.0.borrow()
            .sent
            .ends_with(&[packet(26, true), packet(224, true), packet(228, true)])
    );
    assert!(j.load().unwrap().is_empty());
}

#[test]
fn local_click_up_debt_outlives_router_without_a_remote_watch() {
    let h = keyarc_windows::injector::Handoffs::new();
    let mut attempts = vec![];
    h.queue(Press::Button(2));
    h.replay_right_click(|down| {
        attempts.push(down);
        down
    });
    assert!(!h.watching());
    h.retry_right_up(|| {
        attempts.push(false);
        true
    });
    h.retry_right_up(|| panic!("up already released"));
    h.queue(Press::Button(2));
    h.replay_right_click(|down| {
        attempts.push(down);
        true
    });
    assert_eq!(attempts, [true, false, false, true, false]);
}
