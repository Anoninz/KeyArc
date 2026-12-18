use keyarc_windows::local::*;
use serde_json::{Value, json};
use std::fs;
fn fixture() -> (tempfile::TempDir, Store) {
    let dir = tempfile::tempdir().unwrap();
    let settings = Preferences {
        folder: dir.path().join("rules"),
        remap: true,
        gestures: true,
        ..Default::default()
    };
    fs::write(
        dir.path().join("local.json"),
        serde_json::to_vec(&settings).unwrap(),
    )
    .unwrap();
    let store = Store::open(dir.path());
    (dir, store)
}
fn snapshot(store: &Store) -> Value {
    let mut state = json!({});
    store.snapshot(&mut state);
    state
}
#[test]
fn windows_icon_directory() {
    let bytes = include_bytes!("../KeyArc.ico");
    assert_eq!(&bytes[..6], &[0, 0, 1, 0, 7, 0]);
    for (i, size) in [16u32, 24, 32, 48, 64, 128, 256].into_iter().enumerate() {
        let e = &bytes[6 + i * 16..];
        assert_eq!(&e[..2], &[size as u8; 2]);
        let n = u32::from_le_bytes(e[8..12].try_into().unwrap()) as usize;
        let start = u32::from_le_bytes(e[12..16].try_into().unwrap()) as usize;
        let png = &bytes[start..start + n];
        assert_eq!(&png[..8], b"\x89PNG\r\n\x1a\n");
        assert_eq!(&png[16..20], size.to_be_bytes());
        assert_eq!(&png[20..24], size.to_be_bytes());
    }
}
#[test]
fn modifiers_media_and_keys() {
    assert_eq!(chord("leftCtrl+h").unwrap().key, 11);
    assert_eq!(chord("cmd+right").unwrap().key, 79);
    assert_eq!(chord("ctrl+f12").unwrap().key, 69);
    assert_eq!(chord("return").unwrap().key, 40);
    let both = chord("ctrl+shift+w").unwrap();
    assert!(both.matches(0x21, false));
    assert!(!both.matches(0x25, false));
    assert!(both.matches(0x25, true));
    assert!(!chord("leftCtrl+w").unwrap().matches(0x10, true));
    let (_dir, mut store) = fixture();
    let rows = MEDIA.map(|m| json!({"from":"f1","media":m}));
    fs::create_dir_all(&store.settings.folder).unwrap();
    fs::write(
        store.settings.folder.join("rules.json"),
        serde_json::to_vec(&rows).unwrap(),
    )
    .unwrap();
    store.reload();
    assert_eq!(
        store
            .bindings
            .rules
            .iter()
            .map(|r| r.2.key - 256)
            .collect::<Vec<_>>(),
        [0xb3, 0xb0, 0xb1, 0xb0, 0xb1, 0xae, 0xaf, 0xad]
    );
}
#[test]
fn imports_round_trip_conflict_and_recovery() {
    let (dir, mut s) = fixture();
    let state = snapshot(&s);
    assert_eq!(
        state["gestureRecognition"],
        json!({"start":18,"turn":28,"maxSteps":4})
    );
    s.edit("importRules", &state["rules"]).unwrap();
    assert!(s.edit("importRules", &state["rules"]).is_err());
    s.edit("importGestures", &state["gestures"]).unwrap();
    let mut doc = snapshot(&s)["gestures"].clone();
    doc["bundleId"] = json!("Game.EXE");
    s.edit("addExcludedApp", &doc).unwrap();
    let mut s = Store::open(dir.path());
    assert!(s.bindings.excluded(r"C:\Games\game.exe"));
    assert!(!s.bindings.excluded(r"C:\Games\othergame.exe"));
    assert_eq!(s.bindings.rules.len(), 12);
    assert_eq!(s.bindings.gestures.len(), 8);
    assert_eq!(s.bindings.gestures[0].1, chord("alt+left").unwrap());
    for file in ["rules", "gestures"] {
        let path = s.settings.folder.join(format!("{file}.json"));
        fs::write(&path, "{").unwrap();
        s.reload();
        let mut doc = snapshot(&s)[file].clone();
        assert_eq!(doc["canReset"], true);
        assert_eq!(doc["ready"], true);
        assert!(
            s.edit(
                if file == "rules" {
                    "importRules"
                } else {
                    "importGestures"
                },
                &doc
            )
            .is_err()
        );
        assert_eq!(fs::read_to_string(&path).unwrap(), "{");
        doc["file"] = json!(file);
        s.edit("resetConfiguration", &doc).unwrap();
        assert_eq!(snapshot(&s)[file]["canReset"], false);
    }
    assert!(!s.bindings.active());
}
#[test]
fn hook_plan_and_native_drag() {
    let (_dir, mut store) = fixture();
    assert_eq!(store.bindings.hooks(false), (false, false));
    assert_eq!(store.bindings.hooks(true), (true, true));
    let doc = snapshot(&store);
    store.edit("importGestures", &doc["gestures"]).unwrap();
    let b = &store.bindings;
    assert_eq!(b.hooks(false), (false, true));
    assert!(b.intercept_right(false, false));
    assert!(!b.intercept_right(true, false));
    assert!(!b.intercept_right(false, true));
    store
        .edit("setMouseGestures", &json!({"enabled":false}))
        .unwrap();
    store.edit("importRules", &doc["rules"]).unwrap();
    assert_eq!(store.bindings.hooks(false), (true, false));
}
#[test]
fn wheel_source_filter() {
    assert_eq!(wheel(120, true, 0), -120);
    assert_eq!(wheel(-240, true, 0), 240);
    assert_eq!(wheel(120, false, 0), 120);
    assert_eq!(wheel(-60, true, 0), -60);
    assert_eq!(wheel(120, true, 0xff515701), 120);
}
#[test]
fn remap_repeats_releases_and_shared_outputs() {
    use Effect::Key;
    let mut b = Bindings::default();
    for key in ["leftCtrl+h", "leftCtrl+j"] {
        b.rules
            .push((chord(key).unwrap(), false, chord("alt+left").unwrap()));
    }
    let mut route = Remapper::default();
    let mut physical = [false; 256];
    assert!(!route.key(&b, 11, false, false, &physical));
    physical[224] = true;
    assert!(route.key(&b, 11, false, false, &physical));
    assert_eq!(
        route.out.drain(..).collect::<Vec<_>>(),
        [
            Key(224, false),
            Key(226, true),
            Key(80, true),
            Key(224, true)
        ]
    );
    assert!(route.key(&b, 11, false, true, &physical));
    assert_eq!(
        route.out.drain(..).collect::<Vec<_>>(),
        [Key(224, false), Key(80, true), Key(224, true)]
    );
    assert!(route.key(&b, 13, false, false, &physical));
    route.out.clear();
    physical[224] = false;
    assert!(route.key(&b, 11, true, false, &physical));
    assert!(route.out.is_empty());
    route.cancel();
    route.cancel();
    assert_eq!(
        route.out.drain(..).collect::<Vec<_>>(),
        [Key(80, false), Key(226, false)]
    );
}
#[test]
fn editor_rule_mutations() {
    let (_dir, mut store) = fixture();
    for from in ["a", "b"] {
        let mut doc = snapshot(&store)["rules"].clone();
        doc["index"] = Value::Null;
        doc["rule"] = json!({"from":from,"to":"ctrl+w","enabled":true,"name":"Example"});
        store.edit("save", &doc).unwrap();
    }
    for action in ["moveRule", "setRuleEnabled", "delete"] {
        let mut doc = snapshot(&store)["rules"].clone();
        doc["index"] = json!(0);
        doc["direction"] = json!(1);
        doc["enabled"] = json!(false);
        store.edit(action, &doc).unwrap();
        let current = snapshot(&store);
        match action {
            "moveRule" => assert_eq!(current["rules"]["rules"][0]["from"], "b"),
            "setRuleEnabled" => assert_eq!(store.bindings.rules.len(), 1),
            _ => assert_eq!(current["rules"]["rules"][0]["from"], "a"),
        }
    }
}
#[test]
fn click_turns_reversal_and_high_dpi() {
    let mut stroke = Stroke::start((0, 0));
    stroke.step((35, 0), 192);
    assert_eq!(stroke.path(), "");
    stroke.step((36, 0), 192);
    stroke.step((40, 0), 192);
    stroke.step((-15, 0), 192);
    assert_eq!(stroke.path(), "R");
    stroke.step((-16, 0), 192);
    assert_eq!(stroke.path(), "RL");
    for p in [(-16, 56), (-16, 0), (80, 0)] {
        stroke.step(p, 192)
    }
    assert_eq!(stroke.path(), "RLDU");
    for path in ["U", "D", "L", "R", "LR", "RL", "DU", "UD", "UL", "UR"] {
        let mut s = Stroke::start((0, 0));
        let mut point = (0, 0);
        for d in path.chars() {
            match d {
                'U' => point.1 -= 32,
                'D' => point.1 += 32,
                'L' => point.0 -= 32,
                _ => point.0 += 32,
            };
            s.step(point, 96);
        }
        assert_eq!(s.path(), path)
    }
}

#[test]
fn both_output_markers_are_isolated_and_wheel_provenance_needs_raw_correlation() {
    use keyarc_core::wire::Input;
    use keyarc_windows::capture_model::{
        EXTRA_INFO, LOCAL_SYNTHETIC, PendingWheel, accepts_event, physical_raw,
    };
    assert_ne!(EXTRA_INFO, LOCAL_SYNTHETIC);
    let mut w = PendingWheel {
        generation: 4,
        time: 100,
        delta: -17,
        horizontal: false,
        extra: 0,
    };
    for marker in [EXTRA_INFO, LOCAL_SYNTHETIC] {
        assert!(!accepts_event(0, 16, marker));
        assert!(!physical_raw(2, marker as u32));
        assert!(!w.matches(101, -17, false, 2, marker as u32));
    }
    assert!(!accepts_event(16, 16, 0));
    assert_eq!(w.input(false), Input::Wheel { x: 0, y: -17 });
    assert_eq!(w.input(true), Input::MouseWheel { x: 0, y: -17 });
    assert!(w.matches(125, -17, false, 2, 0));
    assert!(!w.matches(126, -17, false, 2, 0));
    assert!(!w.matches(99, -17, false, 2, 0));
    assert!(!w.matches(100, -17, false, 0, 0));
    assert!(!w.matches(100, -17, true, 2, 0));
    assert!(!w.matches(100, 17, false, 2, 0));
    assert!(!w.matches(100, -17, false, 2, 0xff515701));
    w.extra = 0xff515701;
    assert!(!w.matches(101, -17, false, 2, 0));
}
