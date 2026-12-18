use keyarc_core::{
    config::{Config, DEFAULT_PORT, EDGE_COOLDOWN_MS},
    discovery::{Candidate, Candidates, Endpoint},
    ffi::*,
    identity::{Fingerprint, Identity, Peer, TrustStore},
    input::{
        InputQueue, MacKeyboard, RELIABLE_LIMIT, ScanCode, WheelRemainder, hid_to_mac,
        hid_to_windows, mac_to_hid, windows_to_hid,
    },
    wire::{self, Error, Frame, Hello, Input, KeyAction, Message, PairResult, Sequence},
};
use std::{
    net::SocketAddr,
    ptr, thread,
    time::{Duration, Instant},
};
use uuid::Uuid;

#[test]
fn golden_frame_and_bad_headers() {
    let frame = Frame {
        seq: 1,
        epoch: 2,
        message: Message::Input(Input::Move { dx: -8, dy: 120 }),
    };
    let golden = [
        0, 0, 0, 24, 0x22, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0xff, 0xff, 0xff, 0xf8, 0,
        0, 0, 120,
    ];
    assert_eq!(frame.encode().unwrap(), golden);
    assert_eq!(Frame::decode(&golden), Ok(frame));
    for n in 0..golden.len() {
        assert!(Frame::decode(&golden[..n]).is_err(), "prefix {n}");
    }
    for (index, value, error) in [
        (0, 1, Error::Length),
        (3, 15, Error::Length),
        (4, 0xff, Error::MessageType),
        (5, 1, Error::Reserved),
        (7, 1, Error::Reserved),
        (15, 0, Error::Sequence),
        (19, 0, Error::Epoch),
    ] {
        let mut invalid = golden;
        invalid[index] = value;
        assert_eq!(Frame::decode(&invalid), Err(error));
    }
    let mut overlong = golden.to_vec();
    overlong.push(0);
    assert_eq!(Frame::decode(&overlong), Err(Error::Length));
}

fn hello() -> Hello {
    Hello {
        major: wire::MAJOR,
        minor: 0,
        device_id: Uuid::from_u128(0xf100_0000_0000_4000_8000_0000_0000_0001),
        nonce: [1; 16],
        caps: wire::REQUIRED | wire::CAN_CONTROL,
        max_frame: 4096,
        name: "桌面 Mac".into(),
    }
}

#[test]
fn all_wire_messages_round_trip() {
    let id = Uuid::from_u128(0xf100_0000_0000_4000_8000_0000_0000_0001);
    let messages = [
        Message::Hello(hello()),
        Message::PairRequest(id),
        Message::PairResult {
            id,
            result: PairResult::Busy,
        },
        Message::ReadyState {
            state: 1,
            reason: 0,
            screen_gen: 42,
        },
        Message::ScreenInfo(wire::ScreenInfo {
            screen_gen: 42,
            logical_width: 1920,
            logical_height: 1080,
            scale_percent: 200,
            physical_width: 3840,
            physical_height: 2160,
            display_count: 2,
            display_name: None,
        }),
        Message::Ping(9),
        Message::Pong(9),
        Message::Suspend(2),
        Message::EpochRequest(4),
        Message::EpochGrant {
            request_id: 4,
            granted_epoch: 7,
        },
        Message::Enter {
            edge: 0,
            position: 400,
            screen_gen: 3,
        },
        Message::EnterReady(0),
        Message::Activate,
        Message::ActiveAck,
        Message::Leave(1),
        Message::ReleaseAll(1),
        Message::Released(0),
        Message::EdgeReturn {
            edge: 0,
            position: 400,
        },
        Message::Input(Input::Key {
            page: 7,
            usage: 0xe0,
            action: KeyAction::Repeat,
        }),
        Message::Input(Input::Button {
            button: 5,
            down: true,
        }),
        Message::Input(Input::Move {
            dx: i32::MIN,
            dy: i32::MAX,
        }),
        Message::Input(Input::Wheel { x: 20, y: -120 }),
        Message::Input(Input::MouseWheel {
            x: i32::MIN,
            y: i32::MAX,
        }),
        Message::EdgeSetup(vec![keyarc_core::topology::EdgeBand {
            edge: 3,
            span: [12000, 55000],
        }]),
        Message::Error(4),
    ];
    for (i, message) in messages.into_iter().enumerate() {
        let frame = Frame {
            seq: i as u64 + 1,
            epoch: u32::from(message.lease_scoped()),
            message,
        };
        assert_eq!(Frame::decode(&frame.encode().unwrap()), Ok(frame));
    }
    let mut invalid = Frame {
        seq: 1,
        epoch: 1,
        message: Message::EnterReady(0),
    }
    .encode()
    .unwrap();
    invalid[20] = 5;
    assert_eq!(Frame::decode(&invalid), Err(Error::Value));
}

#[test]
fn mouse_wheel_uses_an_optional_capability_and_preserves_legacy_wire_bytes() {
    assert_eq!(wire::MOUSE_WHEEL, 1 << 15);
    let old = hello();
    let mut current = old.clone();
    current.caps |= wire::MOUSE_WHEEL;
    assert_eq!(old.negotiate(&current).unwrap().shared, wire::REQUIRED);
    assert_eq!(current.negotiate(&old).unwrap().shared, wire::REQUIRED);
    assert_eq!(
        current.negotiate(&current).unwrap().shared,
        wire::REQUIRED | wire::MOUSE_WHEEL
    );
    let mut legacy = Frame {
        seq: 1,
        epoch: 2,
        message: Message::Input(Input::Wheel { x: -120, y: 240 }),
    };
    let golden = [
        0, 0, 0, 24, 0x23, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0xff, 0xff, 0xff, 0x88, 0,
        0, 0, 0xf0,
    ];
    assert_eq!(legacy.encode().unwrap(), golden);
    legacy.message = Message::Input(Input::MouseWheel { x: -120, y: 240 });
    let mut expected = golden;
    expected[4] = 0x24;
    assert_eq!(legacy.encode().unwrap(), expected);
    assert_eq!(Frame::decode(&expected), Ok(legacy));
    expected[19] = 0;
    assert_eq!(Frame::decode(&expected), Err(Error::Epoch));
    assert_eq!(Frame::decode(&expected[..27]), Err(Error::Truncated));
}

#[test]
fn screen_info_rejects_invalid_dimensions_scale_and_truncation() {
    let valid = wire::ScreenInfo {
        screen_gen: 42,
        logical_width: 1920,
        logical_height: 1080,
        scale_percent: 200,
        physical_width: 3840,
        physical_height: 2160,
        display_count: 2,
        display_name: None,
    };
    let frame = |info| Frame {
        seq: 1,
        epoch: 0,
        message: Message::ScreenInfo(info),
    };
    let named = wire::ScreenInfo {
        display_name: Some("内置视网膜显示器".to_owned().try_into().unwrap()),
        ..valid
    };
    assert_eq!(named.for_peer(false), valid);
    let mut named_bytes = frame(named).encode().unwrap();
    assert_eq!(Frame::decode(&named_bytes), Ok(frame(named)));
    *named_bytes.last_mut().unwrap() = 0xff;
    assert_eq!(Frame::decode(&named_bytes), Err(Error::Value));
    assert!(wire::ScreenName::try_from("屏".repeat(22)).is_err());
    let bytes = frame(valid).encode().unwrap();
    assert_eq!(Frame::decode(&bytes), Ok(frame(valid)));
    let payload = 4 + wire::HEADER_LEN;
    for (info, offset, invalid) in [
        (
            wire::ScreenInfo {
                logical_width: 0,
                ..valid
            },
            4,
            &[0, 0, 0, 0][..],
        ),
        (
            wire::ScreenInfo {
                logical_height: 0,
                ..valid
            },
            8,
            &[0, 0, 0, 0][..],
        ),
        (
            wire::ScreenInfo {
                scale_percent: 24,
                ..valid
            },
            12,
            &[0, 24][..],
        ),
        (
            wire::ScreenInfo {
                scale_percent: 801,
                ..valid
            },
            12,
            &[3, 33][..],
        ),
        (
            wire::ScreenInfo {
                physical_width: 0,
                ..valid
            },
            14,
            &[0, 0, 0, 0][..],
        ),
        (
            wire::ScreenInfo {
                physical_height: 0,
                ..valid
            },
            18,
            &[0, 0, 0, 0][..],
        ),
    ] {
        assert_eq!(frame(info).encode(), Err(Error::Value));
        let mut corrupted = bytes.clone();
        corrupted[payload + offset..payload + offset + invalid.len()].copy_from_slice(invalid);
        assert_eq!(Frame::decode(&corrupted), Err(Error::Value));
    }

    let mut truncated = bytes.clone();
    truncated.pop();
    assert_eq!(Frame::decode(&truncated), Err(Error::Truncated));
    let body_len = (truncated.len() - 4) as u32;
    truncated[..4].copy_from_slice(&body_len.to_be_bytes());
    assert_eq!(Frame::decode(&truncated), Err(Error::Truncated));
}

#[test]
fn sequences_and_capabilities_are_negotiated() {
    let mut seq = Sequence::default();
    assert_eq!(seq.accept(2), Err(Error::Sequence));
    seq.accept(1).unwrap();
    assert_eq!(seq.accept(1), Err(Error::Sequence));
    seq.accept(2).unwrap();
    let frame = seq.next_frame(0, Message::Ping(1)).unwrap();
    assert_eq!(Frame::decode(&frame).unwrap().seq, 3);
    assert!(seq.next_frame(2, Message::Ping(1)).is_err());
    assert_eq!(
        Frame::decode(&seq.next_frame(0, Message::Ping(1)).unwrap())
            .unwrap()
            .seq,
        4
    );
    let mut local = hello();
    local.minor = 3;
    local.caps |= wire::NON_DIALER_EPOCH | wire::CLIPBOARD_RESERVED | (1 << 47);
    let mut other = hello();
    other.minor = 2;
    other.caps |= wire::NON_DIALER_EPOCH | wire::EDGE_REPORT | wire::CLIPBOARD_RESERVED | (1 << 47);
    other.max_frame = 500;
    let common = local.negotiate(&other).unwrap();
    assert_eq!(common.minor, 2);
    assert_eq!(common.shared, wire::REQUIRED | wire::NON_DIALER_EPOCH);
    assert_eq!(common.max_frame, 500);
    other.major = 2;
    assert_eq!(local.negotiate(&other), Err(Error::Version));
}

#[test]
fn physical_key_table_round_trips_and_distinguishes_extended_keys() {
    for usage in (0x04..=0x31)
        .chain(0x33..=0x45)
        .chain(0x49..=0x64)
        .chain(0xe0..=0xe7)
    {
        let mac =
            hid_to_mac(usage, MacKeyboard::Iso).unwrap_or_else(|| panic!("mac usage {usage:#x}"));
        let win = hid_to_windows(usage).unwrap_or_else(|| panic!("win usage {usage:#x}"));
        assert_eq!(mac_to_hid(mac, MacKeyboard::Iso), Some(usage));
        assert_eq!(windows_to_hid(win), Some(usage));
    }
    assert_eq!(mac_to_hid(0x0a, MacKeyboard::Ansi), None);
    assert_eq!(mac_to_hid(0x0a, MacKeyboard::Iso), Some(0x64));
    assert_eq!(
        hid_to_windows(0x58),
        Some(ScanCode {
            make: 0x1c,
            is_extended: true
        })
    );
    assert_eq!(
        hid_to_windows(0x28),
        Some(ScanCode {
            make: 0x1c,
            is_extended: false
        })
    );
    assert_eq!(
        hid_to_windows(0xe4),
        Some(ScanCode {
            make: 0x1d,
            is_extended: true
        })
    );
    assert_eq!(
        hid_to_windows(0xe0),
        Some(ScanCode {
            make: 0x1d,
            is_extended: false
        })
    );
    assert_eq!(hid_to_windows(0x48), None);
    assert_eq!(hid_to_windows(0x46), None);
}

#[test]
fn coalescing_keeps_relative_distance_and_click_order() {
    let t = Instant::now();
    let mut queue = InputQueue::default();
    let down = Input::Button {
        button: 1,
        down: true,
    };
    let up = Input::Button {
        button: 1,
        down: false,
    };
    queue.push(t, Input::Move { dx: 2, dy: 3 }).unwrap();
    queue.push(t, Input::Move { dx: 4, dy: -7 }).unwrap();
    assert_eq!(queue.pop(t).unwrap(), None);
    queue.push(t, down).unwrap();
    queue.push(t, Input::Move { dx: -1, dy: 2 }).unwrap();
    queue.push(t, up).unwrap();
    assert_eq!(queue.pop(t).unwrap(), Some(Input::Move { dx: 6, dy: -4 }));
    assert_eq!(queue.pop(t).unwrap(), Some(down));
    assert_eq!(queue.pop(t).unwrap(), Some(Input::Move { dx: -1, dy: 2 }));
    assert_eq!(queue.pop(t).unwrap(), Some(up));
    queue.push(t, Input::Move { dx: 7, dy: 0 }).unwrap();
    assert_eq!(queue.pop(t + Duration::from_millis(51)).unwrap(), None);
    assert_eq!(queue.dropped_moves(), 1);
    for _ in 0..RELIABLE_LIMIT {
        queue.push(t, down).unwrap();
    }
    assert!(queue.push(t, up).is_err());
    assert!(queue.pop(t + Duration::from_millis(101)).is_err());
}

#[test]
fn scroll_fraction_is_signed_and_resets_at_epoch_boundaries() {
    let mut residual = WheelRemainder::default();
    assert_eq!(residual.from_lines(0.004, -0.004), (0, 0));
    assert_eq!(residual.from_lines(0.008, -0.008), (1, -1));
    residual.reset();
    assert_eq!(residual.as_notches(60, -60), (0, 0));
    assert_eq!(residual.as_notches(60, -60), (1, -1));
}

#[test]
fn configuration_and_trust_are_validated_before_replace() {
    let dir = tempfile::tempdir().unwrap();
    let config_path = dir.path().join("kvm.json");
    let config = Config::default();
    assert_eq!(config.listen_port, DEFAULT_PORT);
    assert_eq!(
        (
            config.edge.dwell_ms,
            config.edge.push_dp,
            config.edge.corner_dp
        ),
        (120, 8, 24)
    );
    assert_eq!(std::hint::black_box(EDGE_COOLDOWN_MS), 250);
    assert_eq!(config.hotkeys.emergency.hid, 0x2c);
    assert_eq!(
        serde_json::to_value(&config.hotkeys.emergency.mods).unwrap(),
        serde_json::json!(["control", "option", "command"])
    );
    config.save(&config_path).unwrap();
    assert_eq!(Config::load(&config_path).unwrap(), config);
    let mut custom = config.clone();
    custom.hotkeys.emergency.hid = 0x29;
    custom.save(&config_path).unwrap();
    assert_eq!(Config::load(&config_path).unwrap(), custom);
    config.save(&config_path).unwrap();
    let invalid = Config {
        listen_port: 0,
        ..config.clone()
    };
    assert!(invalid.save(&config_path).is_err());
    assert_eq!(Config::load(&config_path).unwrap(), config);
    std::fs::write(&config_path, br#"{"schemaVersion":99}"#).unwrap();
    assert!(Config::load(&config_path).is_err());

    let identity = Identity::generate().unwrap();
    let rebuilt = Identity::from_der(
        identity.certificate_der().to_vec(),
        identity.pkcs8_der().to_vec(),
    )
    .unwrap();
    assert_eq!(identity.id(), rebuilt.id());
    assert_eq!(identity.fingerprint(), rebuilt.fingerprint());
    assert_eq!(identity.fingerprint().short().len(), 12);
    let trust = TrustStore::new(dir.path().join("trust.json"));
    let peer = Peer::paired("Device".into(), identity.fingerprint(), false, true).unwrap();
    trust.allow(identity.id(), peer.clone()).unwrap();
    let different = Peer::paired("Device".into(), Fingerprint::of(b"wrong"), true, false).unwrap();
    assert!(trust.allow(identity.id(), different).is_err());
    assert_eq!(trust.load().unwrap()[&identity.id()], peer);
    let bad = br#"{"schemaVersion":1,"peers":false}"#;
    std::fs::write(trust.path(), bad).unwrap();
    assert!(trust.load().is_err());
    assert!(trust.allow(identity.id(), peer).is_err());
    assert_eq!(std::fs::read(trust.path()).unwrap(), bad);
    std::fs::remove_file(trust.path()).unwrap();
    assert!(trust.load().unwrap().is_empty());
}

#[test]
fn discovery_addresses_are_scoped_and_deduplicated() {
    assert_eq!(
        Endpoint::parse("127.0.0.1", DEFAULT_PORT)
            .unwrap()
            .to_string(),
        "127.0.0.1:47823"
    );
    assert_eq!(
        Endpoint::parse("MacBook.local:5000", DEFAULT_PORT)
            .unwrap()
            .to_string(),
        "macbook.local:5000"
    );
    assert_eq!(
        Endpoint::parse("[fe80::1%en0]:5000", DEFAULT_PORT)
            .unwrap()
            .to_string(),
        "[fe80::1%en0]:5000"
    );
    assert_eq!(
        Endpoint::parse("[fe80::1%7]:5000", DEFAULT_PORT)
            .unwrap()
            .to_string(),
        "[fe80::1%7]:5000"
    );
    for invalid in [
        "http://x.y",
        "[::1",
        "peer.local:0",
        "peer..local",
        "[fe80::1%]:1",
    ] {
        assert!(Endpoint::parse(invalid, DEFAULT_PORT).is_err(), "{invalid}");
    }
    let mut cache = Candidates::default();
    let id = Uuid::from_u128(0xf100_0000_0000_4000_8000_0000_0000_0001);
    let now = Instant::now();
    let address: SocketAddr = "[fe80::1%3]:47823".parse().unwrap();
    let second: SocketAddr = "[fe80::1%4]:47823".parse().unwrap();
    let record = Candidate {
        id,
        platform: None,
        name: "device".into(),
        major: 1,
        role: "receiver".into(),
        addresses: vec![address],
    };
    cache.update("first".into(), record.clone(), now);
    cache.update(
        "second".into(),
        Candidate {
            addresses: vec![address, second],
            ..record
        },
        now,
    );
    assert_eq!(cache.merged()[0].addresses, vec![address, second]);
    cache.remove("first");
    cache.remove("second");
    assert!(cache.merged().is_empty());
}

#[test]
fn ffi_layout_lifecycle_and_small_output_buffer() {
    assert_eq!(
        (
            size_of::<KvmInput>(),
            size_of::<KvmPlatformResult>(),
            size_of::<KvmAction>()
        ),
        (24, 32, 48)
    );
    let mut handle = ptr::null_mut();
    let mut record = KvmAction::default();
    let mut required = 0;
    let request = br#"{"cmd":"status"}"#;
    // SAFETY: all pointers refer to valid, non-overlapping local storage. The
    // handle is stopped before it is destroyed.
    unsafe {
        assert_eq!(keyarc_core_abi_version(), 1);
        assert_eq!(keyarc_core_create(ptr::null(), 0, &mut handle), 0);
        assert_eq!(keyarc_core_try_push_input(handle, &KvmInput::default()), 4);
        assert_eq!(keyarc_core_start(handle), 0);
        assert_eq!(keyarc_core_start(handle), 0);
        assert_eq!(
            keyarc_core_command(handle, 4, request.as_ptr(), request.len()),
            0
        );
        let deadline = Instant::now() + Duration::from_secs(2);
        let status = loop {
            let result = keyarc_core_poll(handle, &mut record, ptr::null_mut(), 0, &mut required);
            if result != 1 {
                break result;
            }
            assert!(Instant::now() < deadline);
            thread::sleep(Duration::from_millis(2));
        };
        assert_eq!(status, 5);
        let mut bytes = vec![0u8; required];
        assert_eq!(
            keyarc_core_poll(
                handle,
                &mut record,
                bytes.as_mut_ptr(),
                bytes.len(),
                &mut required
            ),
            0
        );
        assert_eq!((record.tag, record.request_id), (103, 4));
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&bytes).unwrap()["mode"],
            "local"
        );
        assert_eq!(keyarc_core_stop(handle), 0);
        assert_eq!(keyarc_core_stop(handle), 0);
        assert_eq!(keyarc_core_destroy(handle), 0);
    }
}

#[test]
fn ffi_hosted_options_use_real_config_and_trust_paths() {
    let root = tempfile::tempdir().unwrap();
    let config_path = root.path().join("config/fresh/kvm.json");
    let trust_path = root.path().join("trust/fresh/trust.json");
    let identity = Identity::generate().unwrap();
    let peer = Identity::generate().unwrap();
    let trust = TrustStore::new(trust_path.clone());
    trust
        .allow(
            peer.id(),
            Peer::paired("Other device".into(), peer.fingerprint(), false, true).unwrap(),
        )
        .unwrap();
    assert!(!config_path.parent().unwrap().exists());

    let mut config = Config::default();
    config.discovery.mdns = false;
    let options = serde_json::to_vec(&serde_json::json!({
        "config": config,
        "configPath": config_path,
        "defaultDeviceName": "First Mac",
        "trustPath": trust_path,
        "bindAddress": "127.0.0.1:0",
        "certificateDer": identity.certificate_der(),
        "privateKeyPkcs8": identity.pkcs8_der(),
    }))
    .unwrap();
    let mut handle = ptr::null_mut();
    // SAFETY: the options are live through create. Commands and polls use
    // valid temporary buffers, and the handle is stopped before destruction.
    unsafe {
        assert_eq!(
            keyarc_core_create(options.as_ptr(), options.len(), &mut handle),
            0
        );
        assert_eq!(keyarc_core_start(handle), 0);
        let mut saved = Config::load(&config_path).unwrap();
        assert!(!saved.enabled);
        assert_eq!(saved.device_name, "First Mac");
        assert_eq!(keyarc_core_stop(handle), 0);
        saved.device_name = "KeyArc".into();
        saved.save(&config_path).unwrap();
        assert_eq!(keyarc_core_start(handle), 0);
        assert_eq!(Config::load(&config_path).unwrap().device_name, "First Mac");
        assert_eq!(keyarc_core_stop(handle), 0);
        saved.device_name = "Custom Mac".into();
        saved.save(&config_path).unwrap();
        assert_eq!(keyarc_core_start(handle), 0);
        assert_eq!(Config::load(&config_path).unwrap(), saved);
        let request = |id, command: &[u8], expected_tag| {
            let mut record = KvmAction::default();
            let mut required = 0;
            let mut buffer = [0; 4096];
            let deadline = Instant::now() + Duration::from_secs(2);
            assert_eq!(
                keyarc_core_command(handle, id, command.as_ptr(), command.len()),
                0
            );
            loop {
                let result = keyarc_core_poll(
                    handle,
                    &mut record,
                    buffer.as_mut_ptr(),
                    buffer.len(),
                    &mut required,
                );
                if result == 0 {
                    break;
                }
                assert_eq!(result, 1);
                assert!(Instant::now() < deadline);
                thread::sleep(Duration::from_millis(2));
            }
            assert_eq!((record.tag, record.request_id), (expected_tag, id));
            serde_json::from_slice::<serde_json::Value>(&buffer[..required]).unwrap()
        };

        // Both platform capabilities can be ready while this instance is
        // configured for only one role. The host's values survive the C ABI.
        let readiness = KvmPlatformResult {
            tag: 1,
            flags: 3,
            screen_gen: 9,
            ..KvmPlatformResult::default()
        };
        assert_eq!(keyarc_core_platform_result(handle, &readiness), 0);
        let display = br#"{"cmd":"platform_screen","info":{"screenGen":9,"logicalWidth":1920,"logicalHeight":1080,"scalePercent":200,"physicalWidth":3840,"physicalHeight":2160,"displayCount":2}}"#;
        assert_eq!(
            keyarc_core_command(handle, 9, display.as_ptr(), display.len()),
            0
        );
        let state = request(100, br#"{"cmd":"status"}"#, 103);
        assert_eq!(state["localScreen"]["logicalWidth"], 1920);
        assert_eq!(state["localScreen"]["scalePercent"], 200);
        assert_eq!(state["localScreen"]["physicalWidth"], 3840);
        assert_eq!(state["localScreen"]["displayCount"], 2);
        assert!(state["localReady"].as_bool().unwrap());
        assert_eq!(keyarc_core_hid_mac(0x04, 0), 0x00);
        assert_eq!(keyarc_core_hid_mac(0xffff, 0), u16::MAX);

        let devices = request(10, br#"{"cmd":"devices"}"#, 103);
        assert_eq!(
            devices["trusted"][peer.id().to_string()]["leafSha256"],
            peer.fingerprint().to_string()
        );
        let toggle = |enabled: bool| {
            serde_json::to_vec(&serde_json::json!({
                "cmd":"set_device_enabled", "peer": peer.id(), "enabled": enabled
            }))
            .unwrap()
        };
        assert_eq!(request(14, &toggle(false), 102), "ok");
        assert!(!trust.load().unwrap()[&peer.id()].enabled);
        let disabled = request(15, br#"{"cmd":"devices"}"#, 103);
        assert_eq!(disabled["trusted"][peer.id().to_string()]["enabled"], false);
        assert_eq!(request(16, &toggle(true), 102), "ok");
        assert!(trust.load().unwrap()[&peer.id()].enabled);
        assert_eq!(request(11, br#"{"cmd":"enable"}"#, 102), "ok");
        assert!(Config::load(&config_path).unwrap().enabled);
        let forget =
            serde_json::to_vec(&serde_json::json!({"cmd":"forget","peer":peer.id()})).unwrap();
        assert_eq!(request(12, &forget, 102), "ok");
        assert!(trust.load().unwrap().is_empty());
        assert_eq!(keyarc_core_stop(handle), 0);
        assert_eq!(keyarc_core_start(handle), 0);
        assert_eq!(request(13, br#"{"cmd":"status"}"#, 103)["enabled"], true);
        assert_eq!(keyarc_core_stop(handle), 0);
        assert_eq!(keyarc_core_destroy(handle), 0);
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for suffix in ["config", "config/fresh", "trust", "trust/fresh"] {
            let mode = root
                .path()
                .join(suffix)
                .metadata()
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o700, "{suffix}");
        }
    }
}

#[test]
fn v1_configuration_migrates_and_persists_the_previous_edge_and_hotkey() {
    use keyarc_core::config::Side;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("kvm.json");
    let peer = Uuid::from_u128(9);
    let mut old = serde_json::to_value(Config::default()).unwrap();
    old["schemaVersion"] = 1.into();
    old.as_object_mut().unwrap().remove("topology");
    old["edge"]["side"] = "bottom".into();
    old["devices"][peer.to_string()] =
        serde_json::json!({"alias":"desk", "manualEndpoints":["127.0.0.1"]});
    old["hotkeys"]["switch"][peer.to_string()] = serde_json::json!({"mods":["control"], "hid":30});
    std::fs::write(&path, serde_json::to_vec(&old).unwrap()).unwrap();
    let config = Config::load(&path).unwrap();
    assert_eq!(config.schema_version, 2);
    assert_eq!(config.devices[&peer].alias, "desk");
    assert_eq!(config.hotkeys.switch[&peer.to_string()].hid, 30);
    let route = config
        .topology
        .route("display:primary", Side::Bottom, 16000)
        .unwrap();
    assert_eq!(route.node, format!("peer:{peer}"));
    assert_eq!(route.side, Side::Top);
    let persisted: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(persisted["schemaVersion"], 2);
    assert_eq!(Config::load(&path).unwrap(), config);
}

#[test]
fn layout_validation_rejects_overlap_dangling_and_unreachable_nodes() {
    use keyarc_core::topology::{RemoteNode, Topology};
    let peer = Uuid::from_u128(9);
    let original = Topology::legacy(peer, keyarc_core::config::Side::Right);
    assert!(original.validate().is_ok());
    let mut overlap = original.clone();
    overlap.links.push(overlap.links[0].clone());
    assert!(overlap.validate().is_err());
    let mut dangling = original.clone();
    dangling.remote_nodes.clear();
    assert!(dangling.validate().is_err());
    let mut reversed = original.clone();
    reversed.links[0].from_span = [500, 499];
    assert!(reversed.validate().is_err());
    let mut isolated = original;
    isolated.remote_nodes.push(RemoteNode {
        id: format!("peer:{}", Uuid::from_u128(10)),
        rect: [6000, 0, 1920, 1080],
    });
    assert!(isolated.validate().is_err());
}

#[test]
fn stored_device_names_migrate_once_without_changing_custom_names() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("kvm.json");
    for original in ["", "  ", "KeyArc", "keyarc", "KeyArc ", "Office Mac"] {
        let mut config = Config {
            device_name: original.into(),
            ..Config::default()
        };
        std::fs::write(&path, serde_json::to_vec(&config).unwrap()).unwrap();
        if original.trim().is_empty() || original == "KeyArc" {
            config.device_name = "Mac mini".into();
        }
        let loaded = Config::load_for_host(&path, None, Some("Mac mini")).unwrap();
        assert_eq!(loaded, config);
        assert_eq!(Config::load(&path).unwrap(), config);
        let reopened = Config::load_for_host(&path, None, Some("Renamed Mac")).unwrap();
        assert_eq!(reopened, config);
    }
    let mut placeholder = Config::default();
    for invalid in ["", "   ", "KeyArc", " KeyArc "] {
        assert!(!placeholder.initialize_device_name(Some(invalid), true));
    }
}

#[test]
fn device_name_defaults_once_and_preserves_existing_names() {
    let mut fresh = Config::default();
    assert!(fresh.initialize_device_name(Some("  Anoninz’s MacBook  "), false));
    assert_eq!(fresh.device_name, "Anoninz’s MacBook");
    // A persisted name wins even when another host name is supplied.
    assert!(!fresh.initialize_device_name(Some("Other Mac"), true));
    assert_eq!(fresh.device_name, "Anoninz’s MacBook");
    // An empty stored name is filled on the next start.
    let mut empty = Config {
        device_name: String::new(),
        ..Config::default()
    };
    assert!(empty.initialize_device_name(Some("Mac"), true));
    assert_eq!(empty.device_name, "Mac");
    // Control characters are dropped and the name stays valid and bounded.
    let long = format!("  A\u{0}{}  ", "x".repeat(100));
    let mut capped = Config {
        device_name: String::new(),
        ..Config::default()
    };
    assert!(capped.initialize_device_name(Some(&long), false));
    assert!(capped.validate().is_ok());
    assert!(capped.device_name.len() <= wire::MAX_NAME);
    assert!(!capped.device_name.contains('\u{0}'));
    // No host name available keeps the built-in default untouched.
    let mut untouched = Config::default();
    assert!(!untouched.initialize_device_name(None, false));
    assert_eq!(untouched.device_name, "KeyArc");
}
