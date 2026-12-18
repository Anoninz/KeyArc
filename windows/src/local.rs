//! Portable editor model. Parse and compile bindings before installing hooks.
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    fs, io,
    path::{Path, PathBuf},
};
pub const MEDIA: [&str; 8] = [
    "PLAY",
    "FAST",
    "REWIND",
    "NEXT",
    "PREVIOUS",
    "SOUND_DOWN",
    "SOUND_UP",
    "MUTE",
];
const SPECIAL: &str = "return escape delete tab space - = [ ] \\ # ; ' \x60 , . / capslock f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12 printscreen scrolllock pause help home pageup forwarddelete end pagedown right left down up padclear pad/ pad* pad- padplus padenter pad1 pad2 pad3 pad4 pad5 pad6 pad7 pad8 pad9 pad0 pad. §";
pub(crate) fn keys() -> impl Iterator<Item = (String, u16)> {
    "abcdefghijklmnopqrstuvwxyz1234567890"
        .chars()
        .map(|c| c.to_string())
        .chain(SPECIAL.split_whitespace().map(String::from))
        .enumerate()
        .map(|(i, s)| (s, i as u16 + 4))
        .filter(|(_, h)| keyarc_core::input::hid_to_windows(*h).is_some())
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Chord {
    pub key: u16,
    pub mods: u8,
    pub either: u8,
    pub(crate) consumed: u8,
}
impl Chord {
    pub fn matches(self, held: u8, extra: bool) -> bool {
        let groups = held | (held >> 4);
        held & self.mods == self.mods
            && groups & self.either == self.either
            && (extra || held & !(self.mods | self.either | self.either << 4) == 0)
    }
    pub fn output(self) -> u8 {
        self.mods | self.either
    }
}
pub fn chord(s: &str) -> Option<Chord> {
    let mut parts = s.split('+');
    let key = match parts.next_back()? {
        "grave" => "\x60",
        "minus" => "-",
        "equal" => "=",
        "leftbracket" => "[",
        "rightbracket" => "]",
        "backslash" => "\\",
        "comma" => ",",
        "period" => ".",
        "slash" => "/",
        "semicolon" => ";",
        "quote" => "'",
        other => other,
    };
    let mut result = Chord {
        key: keys().find(|p| p.0 == key)?.1,
        mods: 0,
        either: 0,
        consumed: 0,
    };
    for part in parts {
        let lower = part.to_ascii_lowercase();
        let base = lower.trim_start_matches("left").trim_start_matches("right");
        let bit = match base {
            "ctrl" | "control" => 1,
            "shift" => 2,
            "alt" | "option" => 4,
            "cmd" | "command" => 8,
            _ => return None,
        };
        if lower == base {
            result.either |= bit
        } else {
            result.mods |= if lower.starts_with("right") {
                bit << 4
            } else {
                bit
            }
        }
    }
    Some(result)
}
fn output(v: &Value) -> Option<Chord> {
    if let Some(media) = v["media"].as_str() {
        let vk = match media {
            "PLAY" => 0xb3,
            "FAST" | "NEXT" => 0xb0,
            "REWIND" | "PREVIOUS" => 0xb1,
            "SOUND_UP" => 0xaf,
            "SOUND_DOWN" => 0xae,
            "MUTE" => 0xad,
            _ => return None,
        };
        Some(Chord {
            key: 256 + vk,
            mods: 0,
            either: 0,
            consumed: 0,
        })
    } else {
        chord(v["to"].as_str()?)
    }
}
#[derive(Clone, Default, Debug, PartialEq, Eq)]
pub struct Bindings {
    pub rules: Vec<(Chord, bool, Chord)>,
    pub gestures: Vec<(String, Chord, String)>,
    pub excluded: Vec<String>,
    pub reverse: bool,
    pub overlay: bool,
}
impl Bindings {
    pub(crate) fn mapping(&self, key: u16, held: u8) -> Option<Chord> {
        let &(from, _, mut to) = self
            .rules
            .iter()
            .find(|(s, extra, _)| s.key == key && s.matches(held, *extra))?;
        // Match only source keys, but retain both sides of an unsided modifier.
        // A receiver may also hold the opposite side through another mapping.
        to.consumed = (from.mods | from.either | from.either << 4) & !to.output();
        to.mods = to.output();
        Some(to)
    }
    pub fn hooks(&self, control: bool) -> (bool, bool) {
        (
            control || !self.rules.is_empty(),
            control || self.reverse || !self.gestures.is_empty(),
        )
    }
    pub fn active(&self) -> bool {
        self.hooks(false) != (false, false)
    }
    pub fn intercept_right(&self, modifiers: bool, excluded: bool) -> bool {
        !self.gestures.is_empty() && !modifiers && !excluded
    }
    pub fn excluded(&self, path: &str) -> bool {
        let path = path.to_lowercase();
        self.excluded
            .iter()
            .any(|s| s == &path || Some(s.as_str()) == path.rsplit('\\').next())
    }
}
#[derive(Debug, PartialEq, Eq)]
pub enum Effect {
    Key(u16, bool),
    Click,
    Wheel(i32),
}
pub struct Remapper {
    held: [Option<Chord>; 256],
    pub out: std::collections::VecDeque<Effect>,
}
impl Default for Remapper {
    fn default() -> Self {
        Self {
            held: [None; 256],
            out: std::collections::VecDeque::with_capacity(512),
        }
    }
}
impl Remapper {
    pub fn emit(&mut self, c: Chord, down: bool) {
        let same = self.held.iter().flatten().any(|h| h.key == c.key);
        let used = self.held.iter().flatten().fold(0, |m, h| m | h.mods);
        if !down && !same {
            self.out.push_back(Effect::Key(c.key, false))
        }
        for i in 0..8 {
            if c.mods & !used & (1 << i) != 0 {
                self.out.push_back(Effect::Key(224 + i, down))
            }
        }
        if down {
            self.out.push_back(Effect::Key(c.key, true))
        }
    }
    pub fn key(
        &mut self,
        bindings: &Bindings,
        hid: usize,
        up: bool,
        repeat: bool,
        keys: &[bool; 256],
    ) -> bool {
        if hid >= 256 {
            return false;
        }
        if let Some(c) = self.held[hid] {
            if up {
                self.held[hid] = None;
                self.emit(c, false)
            } else if self.out.len() < 96 {
                self.press(c, keys)
            }
            return true;
        }
        if up || repeat || self.out.len() >= 96 {
            return false;
        }
        let held = (0..8).fold(0u8, |m, i| m | (u8::from(keys[224 + i]) << i));
        let Some(mut chord) = bindings.mapping(hid as u16, held) else {
            return false;
        };
        chord.consumed &= held;
        chord.mods &= !held;
        self.press(chord, keys);
        self.held[hid] = Some(chord);
        true
    }
    fn press(&mut self, chord: Chord, keys: &[bool; 256]) {
        let release = chord.consumed;
        for i in 0..8 {
            if release & (1 << i) != 0 && keys[224 + i] {
                self.out.push_back(Effect::Key(224 + i as u16, false))
            }
        }
        self.emit(chord, true);
        for i in 0..8 {
            if release & (1 << i) != 0 && keys[224 + i as usize] {
                self.out.push_back(Effect::Key(224 + i, true))
            }
        }
    }

    pub fn cancel(&mut self) {
        for i in 0..256 {
            if let Some(c) = self.held[i].take() {
                self.emit(c, false)
            }
        }
    }
}
#[derive(Default)]
pub struct Stroke {
    anchor: (i32, i32),
    path: String,
}
impl Stroke {
    pub fn start(point: (i32, i32)) -> Self {
        Self {
            anchor: point,
            path: String::with_capacity(4),
        }
    }
    pub fn path(&self) -> &str {
        &self.path
    }
    pub fn step(&mut self, p: (i32, i32), dpi: u32) {
        let dx = f64::from(p.0) - f64::from(self.anchor.0);
        let dy = f64::from(p.1) - f64::from(self.anchor.1);
        if p == self.anchor || self.path.len() >= 4 {
            return;
        }
        let dir = if dx.abs() >= dy.abs() {
            if dx > 0. { 'R' } else { 'L' }
        } else if dy > 0. {
            'D'
        } else {
            'U'
        };
        if !self.path.ends_with(dir) {
            let threshold = if self.path.is_empty() { 18. } else { 28. };
            if dx.hypot(dy) * 96. < threshold * f64::from(dpi.max(1)) {
                return;
            }
            self.path.push(dir)
        }
        self.anchor = p;
    }
}
/// Only a matching physical Raw Input packet can authorize an inversion.
/// Touch/pen packets carry MI_WP_SIGNATURE even when a driver rounds to 120.
pub fn wheel(delta: i16, physical: bool, extra: usize) -> i32 {
    let n = i32::from(delta);
    if physical && extra & 0xffffff00 != 0xff515700 && n % 120 == 0 {
        -n
    } else {
        n
    }
}
#[derive(Serialize, Deserialize, Clone)]
#[serde(default, rename_all = "camelCase")]
pub struct Preferences {
    pub folder: PathBuf,
    pub remap: bool,
    pub reverse: bool,
    pub gestures: bool,
    pub overlay: bool,
    pub tray: bool,
}
impl Default for Preferences {
    fn default() -> Self {
        Self {
            folder: PathBuf::from(std::env::var_os("USERPROFILE").unwrap_or_default())
                .join(".configs/KeyArc"),
            remap: false,
            reverse: false,
            gestures: false,
            overlay: true,
            tray: true,
        }
    }
}
fn write(path: &Path, data: &impl Serialize) -> io::Result<()> {
    let dir = path.parent().ok_or(io::ErrorKind::InvalidInput)?;
    fs::create_dir_all(dir)?;
    let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
    serde_json::to_writer_pretty(&mut tmp, data)?;
    tmp.as_file().sync_all()?;
    tmp.persist(path)?;
    Ok(())
}
const INVALID: &str = "规则文件内容无效。";
const IO: &str = "无法保存设置。";
const STALE: &str = "设置已更改，请刷新后重试。";
#[derive(Clone, Default)]
struct Document {
    path: PathBuf,
    revision: u64,
    rows: Vec<Value>,
    apps: Vec<String>,
    bad: bool,
    loaded: bool,
    bytes: Option<Vec<u8>>,
}
impl Document {
    fn read(&mut self, folder: &Path, g: bool) {
        let path = folder.join(if g { "gestures.json" } else { "rules.json" });
        if path != self.path {
            *self = Self {
                path: path.clone(),
                ..Self::default()
            }
        }
        let data = match fs::read(&path) {
            Ok(data) => Some(data),
            Err(e) if e.kind() == io::ErrorKind::NotFound => None,
            Err(_) => {
                self.bad = true;
                return;
            }
        };
        if data == self.bytes && self.loaded && !self.bad {
            return;
        }
        if self.bytes != data || !self.loaded && !self.bad {
            self.revision += 1
        }
        self.bytes = data;
        let decoded = self
            .bytes
            .as_deref()
            .map_or(Some((vec![], vec![])), |data| {
                let value: Value = serde_json::from_slice(data).ok()?;
                let (rows, apps) = if g && value.is_object() {
                    (
                        value["gestures"].as_array()?,
                        value
                            .get("excludedApps")
                            .map(|v| serde_json::from_value(v.clone()))
                            .transpose()
                            .ok()?
                            .unwrap_or_default(),
                    )
                } else {
                    (value.as_array()?, vec![])
                };
                rows.iter()
                    .all(|v| valid(v, g))
                    .then(|| (rows.clone(), apps))
            });
        self.bad = decoded.is_none();
        if let Some((rows, apps)) = decoded {
            self.rows = rows;
            self.apps = apps;
            self.loaded = true
        }
    }
    fn save(&self, g: bool) -> io::Result<()> {
        if g {
            write(
                &self.path,
                &json!({"gestures":self.rows,"excludedApps":self.apps}),
            )
        } else {
            write(&self.path, &self.rows)
        }
    }
    fn snapshot(&self) -> Value {
        json!({"ready":self.loaded,"problem":if self.bad{INVALID}else{""},"canReset":self.bad,"path":self.path,"revision":self.revision})
    }
}
fn valid(row: &Value, g: bool) -> bool {
    let source = if g { "gesture" } else { "from" };
    row[source].as_str().is_some_and(|s| {
        !s.is_empty() && (!g || s.len() <= 4 && s.chars().all(|c| "UDLR".contains(c)))
    }) && (row["to"].is_string() || row["media"].is_string())
        && ["enabled", "allowExtraModifiers"]
            .iter()
            .all(|k| row.get(k).is_none_or(Value::is_boolean))
        && row.get("name").is_none_or(Value::is_string)
}
pub struct Store {
    prefs: PathBuf,
    pub settings: Preferences,
    rules: Document,
    gestures: Document,
    pub bindings: Bindings,
    pub version: u64,
}
impl Store {
    pub fn open(dir: &Path) -> Self {
        let prefs = dir.join("local.json");
        let settings = fs::read(&prefs)
            .ok()
            .and_then(|d| serde_json::from_slice(&d).ok())
            .unwrap_or_default();
        let mut store = Self {
            prefs,
            settings,
            rules: Document::default(),
            gestures: Document::default(),
            bindings: Bindings::default(),
            version: 0,
        };
        store.reload();
        store
    }
    pub fn reload(&mut self) {
        let p = &self.settings;
        self.rules.read(&p.folder, false);
        self.gestures.read(&p.folder, true);
        let mut b = Bindings {
            reverse: p.reverse,
            overlay: p.overlay,
            ..Bindings::default()
        };
        for v in &self.rules.rows {
            if p.remap
                && v["enabled"] != false
                && let (Some(from), Some(to)) = (v["from"].as_str().and_then(chord), output(v))
            {
                b.rules.push((
                    from,
                    v["allowExtraModifiers"]
                        .as_bool()
                        .unwrap_or(from.mods == 0 && from.either == 0),
                    to,
                ));
            }
        }
        if p.gestures {
            for v in &self.gestures.rows {
                if v["enabled"] != false
                    && let Some(to) = output(v)
                {
                    b.gestures.push((
                        v["gesture"].as_str().unwrap_or_default().into(),
                        to,
                        v["name"].as_str().unwrap_or_default().into(),
                    ));
                }
            }
            b.excluded = self
                .gestures
                .apps
                .iter()
                .map(|s| s.to_lowercase())
                .collect();
        }
        if b != self.bindings {
            self.version += 1;
            self.bindings = b
        }
    }
    pub fn snapshot(&self, state: &mut Value) {
        state["gestureRecognition"] = json!({"start":18,"turn":28,"maxSteps":4});
        let p = &self.settings;
        let status = |b| if b { "active" } else { "paused" };
        let mut rules = self.rules.snapshot();
        rules["rules"] = json!(self.rules.rows);
        rules["media"] = json!(MEDIA);
        rules["keys"] = json!(keys().map(|p| p.0).collect::<Vec<_>>());
        state["rules"] = rules;
        let mut g = self.gestures.snapshot();
        g["entries"] = json!(self.gestures.rows);
        g["excludedApps"] = json!(self.gestures.apps);
        state["gestures"] = g;
        let on = !self.bindings.rules.is_empty();
        state["remapping"] = json!({"requested":p.remap,"version":env!("KEYARC_VERSION"),"state":status(on),"text":status(on)});
        state["permission"] = json!({"granted":true});
        let settings = &mut state["settings"];
        settings["reverseMouseScroll"] = json!(p.reverse);
        settings["mouseGesturesEnabled"] = json!(p.gestures);
        settings["showGestureOverlay"] = json!(p.overlay);
        settings["showInMenuBar"] = json!(p.tray);
        settings["mouseScrollState"] = json!(status(p.reverse));
        settings["mouseGestureState"] = json!(status(!self.bindings.gestures.is_empty()));
    }
    pub fn configure(&mut self, p: Preferences) -> Result<(), &'static str> {
        write(&self.prefs, &p).map_err(|_| IO)?;
        self.settings = p;
        self.reload();
        Ok(())
    }
    pub fn edit(&mut self, action: &str, args: &Value) -> Result<(), &'static str> {
        let mut p = self.settings.clone();
        let enabled = || args["enabled"].as_bool().ok_or(INVALID);
        match action {
            "enable" | "pause" => p.remap = action == "enable",
            "setMouseGestures" => p.gestures = enabled()?,
            "setGestureOverlay" => p.overlay = enabled()?,
            "setReverseMouseScroll" => p.reverse = enabled()?,
            "setMenuBarVisible" => p.tray = enabled()?,
            "reload" => {
                self.reload();
                return Ok(());
            }
            _ => return self.edit_document(action, args),
        }
        self.configure(p)
    }
    fn edit_document(&mut self, action: &str, a: &Value) -> Result<(), &'static str> {
        let g =
            action.contains("Gesture") || action.contains("Excluded") || a["file"] == "gestures";
        let original = if g { &self.gestures } else { &self.rules };
        let mut d = original.clone();
        d.read(&self.settings.folder, g);
        if a["path"] != json!(d.path)
            || d.bytes != original.bytes
            || d.revision != original.revision
        {
            return Err(STALE);
        }
        if action == "resetConfiguration" {
            if !d.bad {
                return Err(STALE);
            }
            let mut backup = tempfile::Builder::new()
                .prefix("KeyArc-backup-")
                .tempfile_in(&self.settings.folder)
                .map_err(|_| IO)?;
            io::copy(&mut fs::File::open(&d.path).map_err(|_| IO)?, &mut backup).map_err(|_| IO)?;
            backup.keep().map_err(|_| IO)?;
            d.rows.clear();
            d.apps.clear();
        } else {
            if a["revision"] != d.revision || d.bad {
                return Err(STALE);
            }
            let index = || {
                a["index"]
                    .as_u64()
                    .and_then(|i| usize::try_from(i).ok())
                    .filter(|i| *i < original.rows.len())
                    .ok_or(INVALID)
            };
            match action {
                "save" | "saveGesture" => {
                    let row = &a[if g { "gestureRule" } else { "rule" }];
                    if !valid(row, g)
                        || output(row).is_none()
                        || (!g && row["from"].as_str().and_then(chord).is_none())
                    {
                        return Err(INVALID);
                    }
                    if a["index"].is_null() {
                        d.rows.push(row.clone())
                    } else {
                        d.rows[index()?] = row.clone()
                    }
                }
                "delete" | "deleteGesture" => {
                    d.rows.remove(index()?);
                }
                "moveRule" => {
                    let i = index()?;
                    let j = i
                        .checked_add_signed(
                            a["direction"]
                                .as_i64()
                                .filter(|n| matches!(n, -1 | 1))
                                .ok_or(INVALID)? as isize,
                        )
                        .filter(|j| *j < d.rows.len())
                        .ok_or(INVALID)?;
                    d.rows.swap(i, j)
                }
                "setRuleEnabled" | "setGestureEnabled" => {
                    d.rows[index()?]["enabled"] = json!(a["enabled"].as_bool().ok_or(INVALID)?)
                }
                "importRules" | "importGestures" => {
                    let mut examples: Vec<Value> = serde_json::from_str(if g {
                        include_str!("../../Resources/example-gestures.json")
                    } else {
                        include_str!("../../Resources/example-rules.json")
                    })
                    .map_err(|_| INVALID)?;
                    if g {
                        for (v, to) in examples.iter_mut().zip([
                            "alt+left",
                            "alt+right",
                            "ctrl+w",
                            "ctrl+shift+t",
                            "ctrl+home",
                            "ctrl+end",
                            "ctrl+shift+tab",
                            "ctrl+tab",
                        ]) {
                            v["to"] = json!(to)
                        }
                    } else {
                        examples[6]["to"] = json!("home");
                        examples[7]["to"] = json!("end")
                    }
                    let field = if g { "gesture" } else { "from" };
                    for v in examples {
                        if !d.rows.iter().any(|x| x[field] == v[field]) {
                            d.rows.push(v)
                        }
                    }
                }
                "addExcludedApp" | "removeExcludedApp" => {
                    let id = a["bundleId"]
                        .as_str()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .ok_or(INVALID)?;
                    d.apps.retain(|s| s.to_lowercase() != id.to_lowercase());
                    if action == "addExcludedApp" {
                        d.apps.push(id.into())
                    }
                }
                _ => return Err(INVALID),
            }
        }
        d.save(g).map_err(|_| IO)?;
        self.reload();
        Ok(())
    }
}
