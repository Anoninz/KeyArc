use serde::Deserialize;
use serde_json::{Map, Value, json};

pub const PAGE: &str = "https://keyarc.invalid/";
pub const MAX_MESSAGE: usize = 64 * 1024;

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
