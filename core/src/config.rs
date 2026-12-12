//! Per-user configuration. The platform owns the path and serializes writers.

use crate::{discovery::Endpoint, input, wire};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::File,
    io::{self, Read, Write},
    path::Path,
};
use uuid::Uuid;

pub const DEFAULT_PORT: u16 = 47823;
pub const EDGE_COOLDOWN_MS: u16 = 250;
pub(crate) const MAX_JSON: usize = 256 * 1024;

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Role {
    Controller,
    Receiver,
    Both,
}

impl Role {
    pub fn controls(self) -> bool {
        matches!(self, Self::Controller | Self::Both)
    }
    pub fn receives(self) -> bool {
        matches!(self, Self::Receiver | Self::Both)
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::Controller => "controller",
            Self::Receiver => "receiver",
            Self::Both => "both",
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Modifier {
    Control,
    Option,
    Command,
    Shift,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Hotkey {
    pub mods: Vec<Modifier>,
    pub hid: u16,
}

impl Hotkey {
    fn validate(&self) -> io::Result<(BTreeSet<Modifier>, u16)> {
        let modifiers: BTreeSet<_> = self.mods.iter().copied().collect();
        if modifiers.is_empty()
            || modifiers.len() != self.mods.len()
            || (0xe0..=0xe7).contains(&self.hid)
            || input::hid_to_windows(self.hid).is_none()
        {
            return Err(invalid("invalid hotkey"));
        }
        Ok((modifiers, self.hid))
    }
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Hotkeys {
    #[serde(rename = "return")]
    pub emergency: Hotkey,
    pub switch: BTreeMap<String, Hotkey>,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct DiscoverySettings {
    pub mdns: bool,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Side {
    Left,
    Right,
    Top,
    Bottom,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct EdgeSettings {
    pub enabled: bool,
    pub side: Side,
    pub resistance: bool,
    pub dwell_ms: u16,
    pub push_dp: u16,
    pub corner_dp: u16,
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Device {
    pub alias: String,
    pub manual_endpoints: Vec<String>,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Config {
    pub schema_version: u32,
    pub revision: u64,
    pub enabled: bool,
    pub device_name: String,
    pub role: Role,
    pub listen_port: u16,
    pub discovery: DiscoverySettings,
    pub devices: BTreeMap<Uuid, Device>,
    pub hotkeys: Hotkeys,
    pub edge: EdgeSettings,
    pub preferred_receive_display_id: Option<String>,
    #[serde(default)]
    pub topology: crate::topology::Topology,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SettingsPatch {
    pub device_name: Option<String>,
    pub role: Option<Role>,
    pub edge: Option<EdgeSettings>,
    pub hotkeys: Option<Hotkeys>,
    pub alias: Option<DeviceAlias>,
    pub preferred_receive_display_id: Option<String>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DeviceAlias {
    pub id: Uuid,
    pub value: String,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            schema_version: 2,
            revision: 0,
            enabled: false,
            device_name: String::from("KeyArc"),
            role: Role::Controller,
            listen_port: DEFAULT_PORT,
            discovery: DiscoverySettings { mdns: true },
            devices: BTreeMap::new(),
            hotkeys: Hotkeys {
                emergency: Hotkey {
                    mods: vec![
                        Modifier::Control,
                        Modifier::Option,
                        if cfg!(windows) {
                            Modifier::Shift
                        } else {
                            Modifier::Command
                        },
                    ],
                    hid: 0x29,
                },
                switch: BTreeMap::new(),
            },
            edge: EdgeSettings {
                enabled: true,
                side: Side::Right,
                resistance: true,
                dwell_ms: 120,
                push_dp: 8,
                corner_dp: 24,
            },
            preferred_receive_display_id: None,
            topology: Default::default(),
        }
    }
}

impl Config {
    pub fn validate(&self) -> io::Result<()> {
        if self.schema_version != 2
            || !wire::valid_name(&self.device_name)
            || self.listen_port == 0
            || self.devices.len() > 32
            || self.edge.dwell_ms > 1_000
            || self.edge.push_dp > 256
            || self.edge.corner_dp > 256
            || self
                .preferred_receive_display_id
                .as_ref()
                .is_some_and(|id| {
                    id.is_empty() || id.len() > 256 || id.chars().any(char::is_control)
                })
        {
            return Err(invalid("invalid configuration values"));
        }
        let mut aliases = BTreeSet::new();
        for (id, device) in &self.devices {
            let alias = device.alias.to_lowercase();
            if id.is_nil()
                || (!alias.is_empty()
                    && (!wire::valid_name(&alias)
                        || alias.trim() != alias
                        || alias == "local"
                        || Uuid::parse_str(&alias).is_ok()
                        || !aliases.insert(alias)))
                || device.manual_endpoints.len() > 16
            {
                return Err(invalid(
                    "invalid or duplicate device alias, id or endpoint count",
                ));
            }
            for address in &device.manual_endpoints {
                Endpoint::parse(address, self.listen_port)?;
            }
        }
        let mut hotkeys = BTreeSet::from([self.hotkeys.emergency.validate()?]);
        for (id, key) in &self.hotkeys.switch {
            if (id != "local"
                && !Uuid::parse_str(id).is_ok_and(|id| self.devices.contains_key(&id)))
                || !hotkeys.insert(key.validate()?)
            {
                return Err(invalid("unknown device or conflicting hotkey"));
            }
        }
        self.topology.validate()
    }

    pub fn initialize_device_name(&mut self, default: Option<&str>, existed: bool) -> bool {
        if existed && self.device_name != "KeyArc" && !self.device_name.trim().is_empty() {
            return false;
        }
        let Some(name) = default.and_then(sanitized_name) else {
            return false;
        };
        if name == "KeyArc" || self.device_name == name {
            return false;
        }
        self.device_name = name;
        true
    }

    fn decode_versioned(bytes: &[u8]) -> io::Result<(Self, bool)> {
        let mut config: Self = decode_json(bytes)?;
        let migrate = config.schema_version == 1;
        if migrate {
            if config.topology != Default::default() {
                return Err(invalid("topology requires configuration v2"));
            }
            config.schema_version = 2;
            if config.devices.len() == 1
                && let Some(&peer) = config.devices.keys().next()
            {
                config.topology = crate::topology::Topology::legacy(peer, config.edge.side);
            }
        }
        Ok((config, migrate))
    }

    pub fn from_json(bytes: &[u8]) -> io::Result<Self> {
        let (config, _) = Self::decode_versioned(bytes)?;
        config.validate()?;
        Ok(config)
    }

    pub fn load(path: &Path) -> io::Result<Self> {
        Self::load_with_legacy_peer(path, None)
    }

    pub fn load_with_legacy_peer(path: &Path, trusted_peer: Option<Uuid>) -> io::Result<Self> {
        Self::load_for_host(path, trusted_peer, None)
    }

    pub fn load_for_host(
        path: &Path,
        trusted_peer: Option<Uuid>,
        default_name: Option<&str>,
    ) -> io::Result<Self> {
        let (mut config, migrate) = Self::decode_versioned(&read_limited(path)?)?;
        if migrate
            && config.devices.is_empty()
            && let Some(peer) = trusted_peer
        {
            config.topology = crate::topology::Topology::legacy(peer, config.edge.side);
        }
        if config.initialize_device_name(default_name, true) || migrate {
            config.save(path)?;
        } else {
            config.validate()?;
        }
        Ok(config)
    }

    pub fn save(&self, path: &Path) -> io::Result<()> {
        self.validate()?;
        write_json(path, self)
    }
}

fn sanitized_name(source: &str) -> Option<String> {
    let mut name = String::new();
    for ch in source.trim().chars() {
        if ch.is_control() {
            continue;
        }
        if name.len() + ch.len_utf8() > wire::MAX_NAME {
            break;
        }
        name.push(ch);
    }
    let name = name.trim_end().to_string();
    (!name.trim().is_empty()).then_some(name)
}

pub(crate) fn invalid(reason: impl Into<Box<dyn std::error::Error + Send + Sync>>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, reason)
}

pub(crate) fn read_limited(path: &Path) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    // Open the file directly to avoid time-of-check races with atomic replacement.
    File::open(path)?
        .take(MAX_JSON as u64 + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() > MAX_JSON {
        return Err(invalid("document exceeds limit"));
    }
    Ok(bytes)
}

pub(crate) fn decode_json<T: DeserializeOwned>(bytes: &[u8]) -> io::Result<T> {
    if bytes.len() > MAX_JSON {
        return Err(invalid("document exceeds limit"));
    }
    serde_json::from_slice(bytes).map_err(invalid)
}

pub(crate) fn write_json(path: &Path, data: &impl Serialize) -> io::Result<()> {
    let directory = path
        .parent()
        .filter(|path| !path.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(directory)?;
    // NamedTempFile is exclusive and uses restrictive permissions on Unix.
    let mut staging = tempfile::Builder::new()
        .prefix(".keyarc-")
        .tempfile_in(directory)?;
    serde_json::to_writer_pretty(staging.as_file_mut(), data)?;
    staging.write_all(b"\n")?;
    staging.as_file().sync_all()?;
    staging.persist(path).map_err(|err| err.error)?;
    sync_directory(directory)
}

#[cfg(unix)]
fn sync_directory(path: &Path) -> io::Result<()> {
    File::open(path)?.sync_all()
}

#[cfg(not(unix))]
fn sync_directory(_path: &Path) -> io::Result<()> {
    Ok(())
}
