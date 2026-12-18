use keyarc_core::{
    config::{Config, Hotkey, Modifier},
    identity::{Fingerprint, Peer},
    session::{Command, Engine, InputMode},
};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use std::{
    cell::Cell,
    rc::{Rc, Weak},
    time::{Duration, Instant},
};

pub const PAGE: &str = "https://keyarc.invalid/";
pub const MAX_MESSAGE: usize = 64 * 1024;

pub struct PairText {
    pub title: &'static str,
    pub message: String,
    pub allow: &'static str,
    pub deny: &'static str,
}

pub fn pair_text(prompt: &keyarc_core::session::PairPrompt, chinese: bool) -> PairText {
    let name = &prompt.peer_name;
    let address = prompt.address;
    let peer = &prompt.peer_fingerprint;
    let local = &prompt.local_fingerprint;
    if chinese {
        PairText {
            title: "KeyArc · 配对请求",
            message: format!(
                "允许与「{name}」配对吗？\r\n控制方向由双方当前的角色和「允许切换」开关决定。\r\n地址：{address}\r\n\r\n对方设备指纹：{peer}\r\n本机指纹：{local}"
            ),
            allow: "允许",
            deny: "拒绝",
        }
    } else {
        PairText {
            title: "KeyArc · Pairing request",
            message: format!(
                "Allow {name} to pair?\r\nControl depends on the current roles and “Allow Switching” settings on both devices.\r\nAddress: {address}\r\n\r\nPeer fingerprint: {peer}\r\nThis PC’s fingerprint: {local}"
            ),
            allow: "Allow",
            deny: "Deny",
        }
    }
}

#[derive(Default)]
pub struct LayoutClose(Option<CloseAttempt>);

struct CloseAttempt {
    navigation: u64,
    deadline: Instant,
    next: Instant,
    reply: Option<Rc<Cell<Option<bool>>>>,
}

pub enum CloseStep {
    Wait,
    Probe(CloseReply),
    Cancel,
    Close,
}

#[derive(Clone)]
pub struct CloseReply(Weak<Cell<Option<bool>>>);

impl CloseReply {
    pub fn complete(&self, success: bool, json: &str) {
        // Missing API, exceptions (JSON null) and errors all fail open.
        if let Some(cell) = self.0.upgrade()
            && cell.get().is_none()
        {
            cell.set(Some(!success || json != "false"));
        }
    }
}

impl LayoutClose {
    /// Only an ordinary close of a loaded sharing-capable document can wait.
    pub fn request(&mut self, sharing: bool, navigation: Option<u64>, now: Instant) -> bool {
        let Some(navigation) = navigation.filter(|_| sharing) else {
            return false;
        };
        self.0.get_or_insert_with(|| CloseAttempt {
            navigation,
            deadline: now + Duration::from_millis(2500),
            next: now,
            reply: None,
        });
        true
    }

    pub fn cancel(&mut self) -> bool {
        self.0.take().is_some()
    }

    pub fn poll(&mut self, navigation: Option<u64>, now: Instant) -> CloseStep {
        let Some(attempt) = self.0.as_mut() else {
            return CloseStep::Wait;
        };
        if navigation != Some(attempt.navigation) {
            self.cancel();
            return CloseStep::Cancel;
        }
        if now >= attempt.deadline {
            return CloseStep::Close;
        }
        if let Some(reply) = &attempt.reply {
            match reply.get() {
                None => return CloseStep::Wait,
                Some(true) => return CloseStep::Close,
                Some(false) => {
                    attempt.reply = None;
                    attempt.next = now + Duration::from_millis(40);
                }
            }
        }
        if now < attempt.next {
            return CloseStep::Wait;
        }
        // A later close, even on a reused HWND/navigation ID, gets a new cell.
        // Callbacks never own a window or close one directly.
        let reply = Rc::new(Cell::new(None));
        let probe = Rc::downgrade(&reply);
        attempt.reply = Some(reply);
        CloseStep::Probe(CloseReply(probe))
    }
}

/// Physical pixels on the virtual desktop. Initial opens are centered; a
/// monitor change preserves the OS-proposed origin and user resize where possible.
pub fn settings_bounds(work: [i32; 4], dpi: u32, suggested: Option<[i32; 4]>) -> [i32; 4] {
    let dpi = i64::from(if dpi == 0 { 96 } else { dpi });
    let axis = |i: usize, dip: i64| {
        let origin = i64::from(work[i]);
        let span = (i64::from(work[i + 2]) - origin).max(1);
        let requested = suggested.map_or((dip * dpi + 48) / 96, |r| {
            i64::from(r[i + 2]) - i64::from(r[i])
        });
        let size = requested.min(span * 85 / 100).clamp(1, i64::from(i32::MAX));
        let pos = suggested.map_or(origin + (span - size) / 2, |r| {
            i64::from(r[i]).clamp(origin, origin + span - size)
        });
        (pos as i32, size as i32)
    };
    let (x, width) = axis(0, 980);
    let (y, height) = axis(1, 700);
    [x, y, width, height]
}

// Peer direction bits describe the original pairing. The live session
// validates the pinned certificate, negotiated capabilities and readiness.
pub fn can_switch(config: &Config, peer: Option<&Peer>) -> bool {
    config.enabled && config.role.controls() && peer.is_some_and(|p| p.enabled)
}

pub fn switch_command(engine: &Engine, id: &str) -> Option<Command> {
    let target = id.parse().ok()?;
    can_switch(engine.configuration(), engine.peers().get(&target)).then_some(Command::Switch {
        target,
        edge: 4,
        position: 0,
    })
}

pub fn current_switch_reply(engine: &Engine, reply: &Value) -> bool {
    let InputMode::Remote { peer, epoch } = engine.input_mode() else {
        return false;
    };
    can_switch(engine.configuration(), engine.peers().get(&peer))
        && reply["data"]["activeDeviceId"] == json!(peer)
        && reply["data"]["epoch"] == epoch
        && reply["data"]["generation"] == engine.input_generation()
}

#[derive(Clone, PartialEq, Eq)]
pub struct TrayTarget {
    pub id: String,
    pub name: String,
    pin: Fingerprint,
}

impl TrayTarget {
    pub fn command(&self, engine: &Engine) -> Option<Command> {
        let target = self.id.parse().ok()?;
        let peer = engine.peers().get(&target)?;
        if peer.leaf_sha256 != self.pin
            || !engine.peer_ready(target)
            || engine.handoff_target().is_some()
            || engine.release_pending()
            || !matches!(
                engine.input_mode(),
                InputMode::Local | InputMode::Remote { .. }
            )
            || matches!(engine.input_mode(), InputMode::Remote { peer, .. } if peer == target)
        {
            return None;
        }
        switch_command(engine, &self.id)
    }
}

pub fn tray_targets(engine: &Engine) -> Vec<TrayTarget> {
    let mut targets: Vec<_> = engine
        .peers()
        .iter()
        .filter_map(|(id, peer)| {
            let name = engine
                .configuration()
                .devices
                .get(id)
                .map(|d| &d.alias)
                .filter(|s| !s.is_empty())
                .unwrap_or(&peer.display_name);
            let target = TrayTarget {
                id: id.to_string(),
                name: name.replace('&', "&&"),
                pin: peer.leaf_sha256,
            };
            target.command(engine).map(|_| target)
        })
        .collect();
    targets.sort_by(|a, b| a.name.cmp(&b.name));
    for group in targets.chunk_by_mut(|a, b| a.name == b.name) {
        if group.len() > 1 {
            for target in group {
                target.name.push_str(&format!(" ({})", &target.id[..8]));
            }
        }
    }
    targets
}

pub fn emergency_label(hotkey: &Hotkey) -> String {
    let mut parts = hotkey
        .mods
        .iter()
        .map(|m| match m {
            Modifier::Control => "Ctrl",
            Modifier::Option => "Alt",
            Modifier::Command => "Win",
            Modifier::Shift => "Shift",
        })
        .collect::<Vec<_>>();
    let key = crate::local::keys()
        .find(|(_, hid)| *hid == hotkey.hid)
        .map_or_else(
            || format!("HID {}", hotkey.hid),
            |(mut key, _)| {
                if let Some(first) = key.get_mut(..1) {
                    first.make_ascii_uppercase();
                }
                key
            },
        );
    parts.push(&key);
    parts.join("+")
}

pub fn return_label(
    mode: keyarc_core::session::InputMode,
    handoff: bool,
    chinese: bool,
) -> Option<&'static str> {
    use keyarc_core::session::InputMode;
    let (zh, en) = match mode {
        _ if handoff => ("取消切换", "Cancel switch"),
        InputMode::Transitioning { .. } => ("取消切换", "Cancel switch"),
        InputMode::Receiving { .. } => ("停止被控", "Stop remote control"),
        InputMode::Remote { .. } => ("拉回本机", "Return control to this device"),
        InputMode::Local => return None,
    };
    Some(if chinese { zh } else { en })
}

pub fn pages(sharing: bool) -> &'static [&'static str] {
    if sharing {
        &["rules", "mouse", "sharing", "settings", "about"]
    } else {
        &["rules", "mouse", "settings", "about"]
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub id: String,
    pub action: String,
    pub args: Map<String, Value>,
}

impl Request {
    pub fn supported(&self, sharing: bool) -> bool {
        if self.action == "navigate" {
            return self
                .args
                .get("page")
                .and_then(Value::as_str)
                .is_some_and(|page| pages(sharing).contains(&page));
        }
        sharing || !self.action.starts_with("kvm.")
    }

    pub fn device_command(&self) -> Option<Command> {
        if self.action != "kvm.setDeviceEnabled" {
            return None;
        }
        let peer = self.args.get("target")?.as_str()?.parse().ok()?;
        let enabled = self.args.get("enabled")?.as_bool()?;
        let command = Command::SetDeviceEnabled { peer, enabled };
        (!peer.is_nil()).then_some(command)
    }

    pub fn layout_command(&self) -> Option<Command> {
        if self.action != "kvm.saveLayout" {
            return None;
        }
        Some(Command::SaveLayout {
            config_revision: self.args.get("configRevision")?.as_u64()?,
            topology: serde_json::from_value(self.args.get("topology")?.clone()).ok()?,
        })
    }

    pub fn parse(source: &str, bytes: &[u8]) -> Option<Self> {
        if source != PAGE || bytes.len() > MAX_MESSAGE {
            return None;
        }
        let request: Self = serde_json::from_slice(bytes).ok()?;
        if request.id.is_empty()
            || request.id.len() > 96
            || !request
                .id
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'-')
        {
            return None;
        }
        let fields: &[&str] = match request.action.as_str() {
            "checkForUpdates" if request.args.get("confirmed") == Some(&Value::Bool(true)) => {
                &["confirmed"]
            }
            "state" | "kvm.state" | "kvm.enable" | "kvm.disable" | "kvm.return" | "kvm.doctor"
            | "checkForUpdates" | "openUpdatePackage" | "openReleases" | "openRepository" => &[],
            "enable" | "pause" | "reload" | "chooseFolder" | "listRunningApps" => &[],
            "showConfiguration" | "resetConfiguration" => &["file", "path"],
            "setMouseGestures"
            | "setGestureOverlay"
            | "setReverseMouseScroll"
            | "setMenuBarVisible" => &["enabled"],
            "save" => &["path", "revision", "index", "rule"],
            "saveGesture" => &["path", "revision", "index", "gestureRule"],
            "delete" | "deleteGesture" => &["path", "revision", "index"],
            "moveRule" => &["path", "revision", "index", "direction"],
            "setRuleEnabled" | "setGestureEnabled" => &["path", "revision", "index", "enabled"],
            "addExcludedApp" | "removeExcludedApp" => &["path", "revision", "bundleId"],
            "importRules" | "importGestures" => &["path", "revision"],
            "navigate" => &["page"],
            "setLanguage" => &["language"],
            "setLoginEnabled" | "setShortcutRecording" => &["enabled"],
            "kvm.pair" | "kvm.forget" | "kvm.switch" => &["target"],
            "kvm.setDeviceEnabled" => &["target", "enabled"],
            "kvm.allow" | "kvm.deny" => &["pairId"],
            "kvm.saveSettings" => &["revision", "patch"],
            "kvm.saveLayout" => &["configRevision", "topology"],
            _ => return None,
        };
        if request.args.len() != fields.len()
            || !fields.iter().all(|field| request.args.contains_key(*field))
        {
            return None;
        }
        Some(request)
    }

    pub fn reply(&self, result: Result<Value, &str>) -> Value {
        match result {
            Ok(state) => json!({"kind": "reply", "id": self.id, "ok": true, "state": state}),
            Err(error) => json!({"kind": "reply", "id": self.id, "ok": false, "error": error}),
        }
    }
}

#[derive(Default)]
pub struct StateDelivery {
    sent: Option<(u64, Value)>,
}

impl StateDelivery {
    pub fn push(
        &mut self,
        navigation: Option<u64>,
        state: Value,
        serial: &mut u64,
        deliver: impl FnOnce(&Value) -> bool,
    ) {
        let Some(navigation) = navigation else { return };
        if self
            .sent
            .as_ref()
            .is_some_and(|(id, sent)| *id == navigation && *sent == state)
        {
            return;
        }
        // A failed post leaves the snapshot eligible for the next tick.
        let mut message_state = state.clone();
        *serial += 1;
        message_state["serial"] = json!(*serial);
        if deliver(&json!({"kind": "state", "state": message_state})) {
            self.sent = Some((navigation, state));
        }
    }
}

pub fn asset(url: &str) -> Option<(&'static [u8], &'static str)> {
    match url {
        PAGE => Some((
            include_bytes!("../../Resources/rules-editor.html"),
            "text/html; charset=utf-8",
        )),
        "https://keyarc.invalid/bridge.js" => Some((
            include_bytes!("../../Resources/bridge.js"),
            "text/javascript; charset=utf-8",
        )),
        "https://keyarc.invalid/sharing.js" => Some((
            include_bytes!("../../Resources/sharing.js"),
            "text/javascript; charset=utf-8",
        )),
        "https://keyarc.invalid/layout.js" => Some((
            include_bytes!("../../Resources/layout.js"),
            "text/javascript; charset=utf-8",
        )),
        "https://keyarc.invalid/icon.png" => {
            let ico = include_bytes!("../KeyArc.ico");
            let offset = u32::from_le_bytes(ico[114..118].try_into().ok()?) as usize;
            Some((ico.get(offset..)?, "image/png"))
        }
        "https://keyarc.invalid/en.json" => Some((
            include_bytes!("../../Resources/en.json"),
            "application/json; charset=utf-8",
        )),
        _ => None,
    }
}

pub fn login_command(path: &str) -> Option<String> {
    let path = path.strip_prefix(r"\\?\").unwrap_or(path);
    let bytes = path.as_bytes();
    if bytes.len() < 4
        || !bytes[0].is_ascii_alphabetic()
        || bytes[1..3] != *b":\\"
        || path.contains('"')
        || path.chars().any(char::is_control)
    {
        return None;
    }
    let command = format!("\"{path}\" --background");
    (command.encode_utf16().count() <= 260).then_some(command)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pair_prompt_preserves_both_verification_codes_and_localizes_actions() {
        let prompt = keyarc_core::session::PairPrompt {
            id: Default::default(),
            peer_id: Default::default(),
            peer_name: "PC A&B".repeat(8),
            address: "[2001:db8::1]:47823".parse().unwrap(),
            local_fingerprint: "123456abcdef".into(),
            peer_fingerprint: "deadbeef".repeat(8),
            direction: "both",
            incoming: true,
        };
        for (chinese, title, allow, deny, roles, toggle) in [
            (
                true,
                "配对请求",
                "允许",
                "拒绝",
                "双方当前的角色",
                "允许切换",
            ),
            (
                false,
                "Pairing request",
                "Allow",
                "Deny",
                "current roles",
                "Allow Switching",
            ),
        ] {
            let text = pair_text(&prompt, chinese);
            assert!(text.title.contains(title));
            assert_eq!((text.allow, text.deny), (allow, deny));
            for field in [
                roles,
                toggle,
                &prompt.peer_name,
                &prompt.address.to_string(),
                &prompt.local_fingerprint,
                &prompt.peer_fingerprint,
            ] {
                assert!(text.message.contains(field));
            }
        }
    }

    fn probe(close: &mut LayoutClose, now: Instant) -> CloseReply {
        let CloseStep::Probe(reply) = close.poll(Some(7), now) else {
            panic!("expected one async query");
        };
        reply
    }

    #[test]
    fn layout_close_bypasses_default_unloaded_ready_missing_or_failed_script() {
        let now = Instant::now();
        let mut close = LayoutClose::default();
        assert!(!close.request(false, Some(7), now));
        assert!(!close.request(true, None, now));
        assert!(matches!(close.poll(Some(7), now), CloseStep::Wait));
        for (ok, json) in [
            (true, "true"),
            (true, "null"),
            (true, "\"false\""),
            (false, "false"),
        ] {
            let mut close = LayoutClose::default();
            assert!(close.request(true, Some(7), now));
            probe(&mut close, now).complete(ok, json);
            assert!(matches!(close.poll(Some(7), now), CloseStep::Close));
        }
    }

    #[test]
    fn layout_close_polls_serially_and_ignores_replies_after_reopen_or_navigation() {
        let now = Instant::now();
        let mut close = LayoutClose::default();
        assert!(close.request(true, Some(7), now));
        let first = probe(&mut close, now);
        assert!(matches!(close.poll(Some(7), now), CloseStep::Wait));
        first.complete(true, "false");
        assert!(matches!(close.poll(Some(7), now), CloseStep::Wait));
        let next = now + Duration::from_millis(40);
        let second = probe(&mut close, next);
        assert!(close.cancel());
        assert!(close.request(true, Some(7), next));
        let stale = probe(&mut close, next);
        second.complete(true, "true");
        assert!(matches!(close.poll(Some(7), next), CloseStep::Wait));
        assert!(matches!(close.poll(Some(8), next), CloseStep::Cancel));
        stale.complete(true, "true");
        assert!(matches!(close.poll(Some(8), next), CloseStep::Wait));
        assert!(close.request(true, Some(7), next));
        probe(&mut close, next).complete(true, "false");
        assert!(matches!(close.poll(Some(7), next), CloseStep::Wait));
        let done = next + Duration::from_millis(40);
        probe(&mut close, done).complete(true, "true");
        assert!(matches!(close.poll(Some(7), done), CloseStep::Close));
    }

    #[test]
    fn layout_close_reentry_and_lost_or_busy_script_cannot_extend_deadline() {
        let now = Instant::now();
        let at = |ms| now + Duration::from_millis(ms);
        for lost in [false, true] {
            let mut close = LayoutClose::default();
            assert!(close.request(true, Some(7), now));
            let reply = probe(&mut close, now);
            assert!(close.request(true, Some(7), at(2450)));
            if !lost {
                reply.complete(true, "false");
            }
            assert!(matches!(close.poll(Some(7), at(2499)), CloseStep::Wait));
            assert!(matches!(close.poll(Some(7), at(2500)), CloseStep::Close));
        }
    }

    #[test]
    fn settings_center_on_the_selected_work_area_at_its_dpi() {
        assert_eq!(
            settings_bounds([0, 0, 1920, 1040], 96, None),
            [470, 170, 980, 700]
        );
        assert_eq!(
            settings_bounds([-2560, -180, 0, 1260], 144, None),
            [-2015, 15, 1470, 1050]
        );
        assert_eq!(
            settings_bounds([1920, 40, 3200, 760], 192, None),
            [2016, 94, 1088, 612]
        );
        assert_eq!(
            settings_bounds([0, 0, 1024, 768], 0, None),
            [77, 58, 870, 652]
        );
    }

    #[test]
    fn dpi_change_respects_suggested_position_but_keeps_window_inside_work_area() {
        let work = [-1280, 30, 0, 750];
        assert_eq!(
            settings_bounds(work, 144, Some([-1500, 200, 100, 1300])),
            [-1280, 138, 1088, 612]
        );
        assert_eq!(
            settings_bounds(work, 120, Some([-800, 50, -300, 450])),
            [-800, 50, 500, 400]
        );
    }

    const PEER: &str = "5b821b0d-ef96-4623-b630-7a3a7b422bbe";

    fn bridge(action: &str, args: Value) -> Option<Request> {
        let message = json!({"id":"example", "action":action, "args":args});
        Request::parse(PAGE, &serde_json::to_vec(&message).unwrap())
    }

    #[test]
    fn device_toggle_requires_shared_build_uuid_and_boolean() {
        let action = "kvm.setDeviceEnabled";
        for state in [true, false] {
            let req = bridge(action, json!({"target":PEER, "enabled":state})).unwrap();
            assert!(req.supported(true) && !req.supported(false));
            assert!(
                matches!(req.device_command(), Some(Command::SetDeviceEnabled {peer,enabled})
                    if peer.to_string() == PEER && enabled == state)
            );
        }
        for args in [
            json!({"target":PEER}),
            json!({"target":"local","enabled":true}),
            json!({"target":"00000000-0000-0000-0000-000000000000","enabled":true}),
            json!({"target":PEER,"enabled":0}),
            json!({"target":PEER,"enabled":"false"}),
            json!({"target":PEER,"enabled":false,"extra":true}),
        ] {
            assert!(
                bridge(action, args)
                    .and_then(|r| r.device_command())
                    .is_none()
            );
        }
    }

    #[test]
    fn switch_access_follows_current_role_and_opt_out_not_pairing_direction() {
        use keyarc_core::config::Role;
        let mut cfg = Config {
            enabled: true,
            ..Config::default()
        };
        let old = json!({"leafSha256":"11".repeat(32),"displayName":"PC","pairedAt":"2026-01-01T00:00:00Z","outboundControl":false,"inboundControl":true});
        let mut peer: Peer = serde_json::from_value(old).unwrap();
        assert!(peer.enabled);
        for role in [Role::Receiver, Role::Both, Role::Controller] {
            cfg.role = role;
            assert_eq!(can_switch(&cfg, Some(&peer)), role.controls());
            assert!(!can_switch(&cfg, None));
        }
        cfg.enabled = false;
        assert!(!can_switch(&cfg, Some(&peer)));
        cfg.enabled = true;
        peer.outbound_control = true;
        peer.enabled = false;
        assert!(!can_switch(&cfg, Some(&peer)));
        assert_eq!(json!(peer)["enabled"], false);
    }

    #[test]
    fn offline_device_toggle_keeps_pin_and_layout_revision_conflicts_are_retryable() {
        use keyarc_core::{
            config::Side,
            identity::{Identity, TrustStore},
            session::{Event, Outcome},
            topology::Topology,
        };
        use std::time::Instant;
        let temp = tempfile::tempdir().unwrap();
        let trust = TrustStore::new(temp.path().join("trust.json"));
        let id = PEER.parse().unwrap();
        let pin = Fingerprint::of(b"fixture");
        trust
            .allow(
                id,
                Peer::paired("Test PC".into(), pin, false, true).unwrap(),
            )
            .unwrap();
        let mut engine = Engine::new(
            Config::default(),
            Identity::generate().unwrap(),
            trust,
            None,
            None,
        )
        .unwrap();
        assert!(engine.listening().is_none());
        engine.platform_displays(vec!["display:test".into()], Some("display:test".into()));
        let apply = |engine: &mut Engine, cmd, expected| {
            engine.command(1, cmd, Instant::now());
            assert!(
                matches!(engine.pop_event(), Some(Event::Complete {request:1,outcome}) if outcome==expected)
            );
        };
        let toggle = |enabled| {
            bridge(
                "kvm.setDeviceEnabled",
                json!({"target":PEER,"enabled":enabled}),
            )
            .unwrap()
            .device_command()
            .unwrap()
        };
        apply(&mut engine, toggle(false), Outcome::Ok);
        assert!(!engine.peers()[&id].enabled);
        let disabled = json!(engine.peers());
        assert_eq!(disabled[PEER]["enabled"], false);
        assert!(tray_targets(&engine).is_empty());
        assert!(switch_command(&engine, PEER).is_none());
        assert!(!current_switch_reply(
            &engine,
            &json!({"ok":true, "data":{"activeDeviceId":PEER}})
        ));
        let layout = |revision, side| {
            let mut topology = Topology::legacy(id, side);
            topology.links[0].from = "display:test".into();
            bridge(
                "kvm.saveLayout",
                json!({"configRevision":revision, "topology":topology}),
            )
            .unwrap()
            .layout_command()
            .unwrap()
        };
        apply(&mut engine, layout(0, Side::Right), Outcome::Ok);
        apply(&mut engine, layout(0, Side::Left), Outcome::Busy);
        assert_eq!(
            engine.configuration().topology.links[0].from_side,
            Side::Right
        );
        apply(&mut engine, layout(1, Side::Left), Outcome::Ok);
        apply(&mut engine, toggle(true), Outcome::Ok);
        assert!(engine.peers()[&id].enabled);
        assert_ne!(disabled, json!(engine.peers()));
        assert_eq!(engine.peers()[&id].leaf_sha256, pin);
        assert_eq!(engine.configuration().revision, 2);
        assert_eq!(
            engine.configuration().topology.links[0].from_side,
            Side::Left
        );
        assert!(engine.listening().is_none());
    }

    #[test]
    fn emergency_shortcut_uses_space_but_preserves_stored_user_binding() {
        let mut config = Config::default();
        let default = &config.hotkeys.emergency;
        assert_eq!(default.hid, 0x2c);
        assert_eq!(emergency_label(default), "Ctrl+Alt+Win+Space");
        config.hotkeys.emergency = Hotkey {
            mods: vec![Modifier::Control, Modifier::Shift],
            hid: 0x29,
        };
        let loaded: Config = serde_json::from_value(json!(config)).unwrap();
        assert_eq!(
            emergency_label(&loaded.hotkeys.emergency),
            "Ctrl+Shift+Escape"
        );
    }

    #[test]
    fn sharing_actions_and_navigation_follow_build_capabilities() {
        assert_eq!(pages(false), &["rules", "mouse", "settings", "about"]);
        for page in pages(true) {
            let request = Request {
                id: "1".into(),
                action: "navigate".into(),
                args: Map::from_iter([("page".into(), json!(page))]),
            };
            assert!(request.supported(true));
            assert_eq!(request.supported(false), *page != "sharing");
        }
        for action in [
            "kvm.enable",
            "kvm.state",
            "kvm.pair",
            "kvm.saveSettings",
            "state",
            "save",
        ] {
            let request = Request {
                id: "1".into(),
                action: action.into(),
                args: Map::new(),
            };
            assert!(request.supported(true));
            assert_eq!(request.supported(false), matches!(action, "state" | "save"));
        }
    }

    #[test]
    fn bridge_checks_source_schema_and_static_routes() {
        let valid = br#"{"id":"a-1","action":"kvm.pair","args":{"target":"127.0.0.1"}}"#;
        assert!(Request::parse(PAGE, valid).is_some());
        assert!(Request::parse("https://keyarc.invalid/?frame", valid).is_none());
        assert!(Request::parse("https://evil.invalid/", valid).is_none());
        assert!(
            Request::parse(
                PAGE,
                br#"{"id":"a","action":"kvm.allow","args":{"pairId":"p","extra":1}}"#
            )
            .is_none()
        );
        assert!(Request::parse(PAGE, br#"{"id":"a","action":"execute","args":{}}"#).is_none());
        assert!(asset("https://keyarc.invalid/bridge.js").is_some());
        assert!(asset("https://keyarc.invalid/sharing.js").is_some());
        let recording = br#"{"id":"r","action":"setShortcutRecording","args":{"enabled":true}}"#;
        assert!(Request::parse(PAGE, recording).is_some());
        assert!(asset("https://keyarc.invalid/../bridge.js").is_none());
        assert!(asset("https://keyarc.invalid/en.json?x").is_none());
    }

    #[test]
    fn state_dedup_starts_only_after_a_successful_post_to_that_navigation() {
        let mut state = StateDelivery::default();
        let snapshot = json!({"page":"sharing"});
        let mut serial = 0;
        state.push(None, snapshot.clone(), &mut serial, |_| {
            panic!("document not loaded")
        });
        state.push(Some(8), snapshot.clone(), &mut serial, |_| false);
        state.push(Some(8), snapshot.clone(), &mut serial, |reply| {
            assert_eq!(reply["state"]["serial"], 2);
            true
        });
        state.push(Some(8), snapshot.clone(), &mut serial, |_| {
            panic!("unchanged state")
        });
        state.push(Some(9), snapshot, &mut serial, |reply| {
            assert_eq!(reply["state"]["serial"], 3);
            true
        });
        assert_eq!(serial, 3);
    }

    #[test]
    fn login_command_is_canonical_quoted_and_bounded() {
        assert_eq!(
            login_command(r"\\?\D:\Portable Apps\KeyArc.exe").as_deref(),
            Some(r#""D:\Portable Apps\KeyArc.exe" --background"#)
        );
        assert!(login_command(r"\\server\Apps\KeyArc.exe").is_none());
        assert!(login_command("D:\\a\"b.exe").is_none());
        assert!(login_command(&format!("D:\\{}\\KeyArc.exe", "你".repeat(260))).is_none());
    }
}

#[test]
fn tray_actions_follow_input_direction() {
    use keyarc_core::session::InputMode::*;
    let peer = Default::default();
    for (mode, zh, en) in [
        (
            Remote { peer, epoch: 1 },
            "拉回本机",
            "Return control to this device",
        ),
        (
            Receiving { peer, epoch: 1 },
            "停止被控",
            "Stop remote control",
        ),
        (
            Transitioning { peer, epoch: 1 },
            "取消切换",
            "Cancel switch",
        ),
    ] {
        assert_eq!(return_label(mode, false, true), Some(zh));
        assert_eq!(return_label(mode, false, false), Some(en));
        assert_eq!(return_label(mode, true, true), Some("取消切换"));
    }
    assert_eq!(return_label(Local, false, true), None);
    assert_eq!(return_label(Local, true, true), Some("取消切换"));
    assert_eq!(return_label(Local, true, false), Some("Cancel switch"));
}
