//! LAN address hints. Only TLS can authenticate a device.

use crate::{config::Role, wire};
use mdns_sd::{ResolvedService, ScopedIp, ServiceDaemon, ServiceEvent, ServiceInfo};
use serde::Serialize;
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt, io,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV6, ToSocketAddrs},
    time::Instant,
};
use uuid::Uuid;

pub const SERVICE_TYPE: &str = "_keyarc-kvm._tcp.local.";
const MAX_RECORDS: usize = 128;
const MAX_ADDRESSES: usize = 32;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Endpoint {
    Ip(SocketAddr),
    Scoped {
        ip: Ipv6Addr,
        interface: String,
        port: u16,
    },
    Host {
        host: String,
        port: u16,
    },
}

impl Endpoint {
    pub fn parse(value: &str, default_port: u16) -> io::Result<Self> {
        if value.is_empty()
            || value.len() > 300
            || value.trim() != value
            || value.chars().any(char::is_control)
        {
            return Err(invalid_endpoint());
        }
        if let Some(bracketed) = value.strip_prefix('[') {
            let (inside, rest) = bracketed.split_once(']').ok_or_else(invalid_endpoint)?;
            let port = if rest.is_empty() {
                port_value(default_port)?
            } else {
                parse_port(rest.strip_prefix(':').ok_or_else(invalid_endpoint)?)?
            };
            let (ip, scope) = inside
                .split_once('%')
                .map_or((inside, None), |(ip, scope)| (ip, Some(scope)));
            let ip: Ipv6Addr = ip.parse().map_err(|_| invalid_endpoint())?;
            if let Some(interface) = scope {
                if interface.is_empty()
                    || interface.len() > 64
                    || !interface
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
                {
                    return Err(invalid_endpoint());
                }
                if let Ok(index) = interface.parse::<u32>() {
                    if index == 0 {
                        return Err(invalid_endpoint());
                    }
                    return Ok(Self::Ip(SocketAddrV6::new(ip, port, 0, index).into()));
                }
                return Ok(Self::Scoped {
                    ip,
                    interface: interface.into(),
                    port,
                });
            }
            return Ok(Self::Ip(SocketAddr::new(ip.into(), port)));
        }
        if let Ok(ip) = value.parse::<Ipv6Addr>() {
            return Ok(Self::Ip(SocketAddr::new(
                ip.into(),
                port_value(default_port)?,
            )));
        }
        let (host, port) = match value.split_once(':') {
            Some((host, port)) => (host, parse_port(port)?),
            None => (value, port_value(default_port)?),
        };
        if let Ok(ip) = host.parse::<Ipv4Addr>() {
            return Ok(Self::Ip(SocketAddr::new(ip.into(), port)));
        }
        let labels = host.strip_suffix('.').unwrap_or(host);
        if host.len() > 254
            || !labels.split('.').all(|label| {
                !label.is_empty()
                    && label.len() <= 63
                    && !label.starts_with('-')
                    && !label.ends_with('-')
                    && label
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'-')
            })
        {
            return Err(invalid_endpoint());
        }
        Ok(Self::Host {
            host: host.to_ascii_lowercase(),
            port,
        })
    }

    /// Host resolution is invoked on the resolver worker, never on a platform input thread.
    pub fn resolve(&self) -> io::Result<Vec<SocketAddr>> {
        match self {
            Self::Ip(ip) => Ok(vec![*ip]),
            Self::Host { host, port } => Ok((host.as_str(), *port)
                .to_socket_addrs()?
                .take(MAX_ADDRESSES)
                .collect()),
            Self::Scoped {
                ip,
                interface,
                port,
            } => {
                let index = if_addrs::get_if_addrs()?
                    .into_iter()
                    .find(|addr| addr.name == *interface && addr.ip().is_ipv6())
                    .and_then(|addr| addr.index)
                    .ok_or_else(|| {
                        io::Error::new(io::ErrorKind::AddrNotAvailable, "unknown IPv6 interface")
                    })?;
                Ok(vec![SocketAddrV6::new(*ip, *port, 0, index).into()])
            }
        }
    }
}

impl fmt::Display for Endpoint {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Ip(address) => address.fmt(f),
            Self::Scoped {
                ip,
                interface,
                port,
            } => write!(f, "[{ip}%{interface}]:{port}"),
            Self::Host { host, port } => write!(f, "{host}:{port}"),
        }
    }
}

fn port_value(port: u16) -> io::Result<u16> {
    if port == 0 {
        Err(invalid_endpoint())
    } else {
        Ok(port)
    }
}

fn parse_port(value: &str) -> io::Result<u16> {
    if !value.bytes().all(|b| b.is_ascii_digit()) {
        return Err(invalid_endpoint());
    }
    port_value(value.parse().map_err(|_| invalid_endpoint())?)
}

fn invalid_endpoint() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, "invalid endpoint")
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Candidate {
    pub id: Uuid,
    pub name: String,
    pub major: u16,
    pub role: String,
    /// Advisory only. Never use a discovery record for authorization.
    pub platform: Option<String>,
    pub addresses: Vec<SocketAddr>,
}

#[derive(Default)]
pub struct Candidates {
    records: BTreeMap<String, (Instant, Candidate)>,
}

impl Candidates {
    pub fn update(&mut self, name: String, candidate: Candidate, now: Instant) {
        if self.records.len() < MAX_RECORDS || self.records.contains_key(&name) {
            self.records.insert(name, (now, candidate));
        }
    }

    pub fn remove(&mut self, name: &str) {
        self.records.remove(name);
    }

    pub fn merged(&self) -> Vec<Candidate> {
        let mut devices = BTreeMap::<Uuid, (Instant, Candidate)>::new();
        for (when, candidate) in self.records.values() {
            let (latest, device) = devices
                .entry(candidate.id)
                .or_insert_with(|| (*when, candidate.clone()));
            if *when > *latest {
                *latest = *when;
                device.name.clone_from(&candidate.name);
                device.major = candidate.major;
                device.role.clone_from(&candidate.role);
                device.platform.clone_from(&candidate.platform);
            }
            device.addresses = device
                .addresses
                .iter()
                .chain(&candidate.addresses)
                .copied()
                .collect::<BTreeSet<_>>()
                .into_iter()
                .take(MAX_ADDRESSES)
                .collect();
        }
        devices
            .into_values()
            .map(|(_, candidate)| candidate)
            .collect()
    }
}

pub(crate) struct Discovery {
    daemon: ServiceDaemon,
    events: mdns_sd::Receiver<ServiceEvent>,
    own: Uuid,
}

impl Discovery {
    pub fn start(id: Uuid, name: &str, role: Role, port: u16) -> Result<Self, mdns_sd::Error> {
        let daemon = ServiceDaemon::new()?;
        let events = daemon.browse(SERVICE_TYPE).inspect_err(|_| {
            let _ = daemon.shutdown();
        })?;
        let service = Self {
            daemon,
            events,
            own: id,
        };
        service.advertise(name, role, port)?;
        Ok(service)
    }

    pub fn advertise(&self, name: &str, role: Role, port: u16) -> Result<(), mdns_sd::Error> {
        let id = self.own;
        let instance = &name[..name.floor_char_boundary(63)];
        let host = format!("keyarc-{}.local.", id.simple());
        let properties = [
            ("id", id.to_string()),
            ("v", wire::MAJOR.to_string()),
            ("role", role.name().into()),
            ("platform", std::env::consts::OS.to_owned()),
        ];
        let registration =
            ServiceInfo::new(SERVICE_TYPE, instance, &host, "", port, &properties[..])?;
        self.daemon.register(registration.enable_addr_auto())
    }

    pub fn drain(&self, candidates: &mut Candidates, now: Instant) {
        // A burst of LAN browse notifications cannot starve the session.
        for _ in 0..32 {
            match self.events.try_recv() {
                Ok(ServiceEvent::ServiceResolved(service)) => {
                    if let Some(found) = candidate(&service).filter(|p| p.id != self.own) {
                        candidates.update(service.fullname.clone(), found, now);
                    } else {
                        candidates.remove(&service.fullname);
                    }
                }
                Ok(ServiceEvent::ServiceRemoved(_, name)) => candidates.remove(&name),
                Ok(_) => {}
                Err(_) => break,
            }
        }
    }
}

impl Drop for Discovery {
    fn drop(&mut self) {
        let _ = self.daemon.shutdown();
    }
}

fn candidate(service: &ResolvedService) -> Option<Candidate> {
    let id = Uuid::parse_str(service.get_property_val_str("id")?).ok()?;
    if id.is_nil() || service.port == 0 {
        return None;
    }
    let major = service.get_property_val_str("v")?.parse().ok()?;
    let name = mdns_sd::instance_name_unescaped(&service.fullname);
    if !wire::valid_name(&name) {
        return None;
    }
    let role = match service.get_property_val_str("role") {
        Some("controller") => "controller",
        Some("receiver") => "receiver",
        Some("both") => "both",
        _ => "unknown",
    }
    .into();
    let addresses: BTreeSet<_> = service
        .get_addresses()
        .iter()
        .filter_map(|ip| match ip {
            ScopedIp::V4(v4) if !v4.addr().is_unspecified() && !v4.addr().is_multicast() => {
                Some(SocketAddr::new(IpAddr::V4(*v4.addr()), service.port))
            }
            ScopedIp::V6(v6) if !v6.addr().is_unspecified() && !v6.addr().is_multicast() => {
                let scope = if v6.addr().is_unicast_link_local() {
                    v6.scope_id().index
                } else {
                    0
                };
                if v6.addr().is_unicast_link_local() && scope == 0 {
                    None
                } else {
                    Some(SocketAddrV6::new(*v6.addr(), service.port, 0, scope).into())
                }
            }
            _ => None,
        })
        .collect();
    (!addresses.is_empty()).then(|| Candidate {
        id,
        name,
        major,
        role,
        platform: service
            .get_property_val_str("platform")
            .filter(|os| matches!(*os, "macos" | "windows"))
            .map(str::to_owned),
        addresses: addresses.into_iter().take(MAX_ADDRESSES).collect(),
    })
}
