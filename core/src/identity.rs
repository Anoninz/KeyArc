//! Trust pins are public metadata, persisted separately from private keys.

use crate::{config, wire};
use rcgen::{
    CertificateParams, DnType, ExtendedKeyUsagePurpose, KeyPair, KeyUsagePurpose,
    PKCS_ECDSA_P256_SHA256, SanType,
};
use ring::rand::{SecureRandom, SystemRandom};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, UnixTime};
use serde::{Deserialize, Deserializer, Serialize, Serializer, de};
use std::{
    collections::BTreeMap,
    fmt, io,
    path::{Path, PathBuf},
};
use time::{OffsetDateTime, format_description::well_known::Rfc3339};
use uuid::Uuid;
use x509_parser::{extensions::GeneralName, parse_x509_certificate};

const DEVICE_URI: &str = "urn:keyarc:device:";
const MAX_PEERS: usize = 32;
const MAX_CERT: usize = 4096;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Fingerprint([u8; 32]);

impl Fingerprint {
    pub fn of(der: &[u8]) -> Self {
        let mut hash = [0; 32];
        hash.copy_from_slice(ring::digest::digest(&ring::digest::SHA256, der).as_ref());
        Self(hash)
    }

    pub fn short(self) -> String {
        self.to_string().chars().take(12).collect()
    }

    pub fn from_hex(hex: &str) -> io::Result<Self> {
        if hex.len() != 64 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(config::invalid("invalid certificate fingerprint"));
        }
        let mut bytes = [0; 32];
        for (i, byte) in bytes.iter_mut().enumerate() {
            *byte = u8::from_str_radix(&hex[2 * i..2 * i + 2], 16).map_err(config::invalid)?;
        }
        Ok(Self(bytes))
    }
}

impl fmt::Display for Fingerprint {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for byte in self.0 {
            write!(f, "{byte:02x}")?;
        }
        Ok(())
    }
}

impl Serialize for Fingerprint {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_str(self)
    }
}

impl<'de> Deserialize<'de> for Fingerprint {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Self::from_hex(&String::deserialize(deserializer)?).map_err(de::Error::custom)
    }
}

pub struct Identity {
    id: Uuid,
    leaf: CertificateDer<'static>,
    key: PrivateKeyDer<'static>,
}

impl Identity {
    pub fn generate() -> io::Result<Self> {
        let id = random_id()?;
        let key = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256).map_err(config::invalid)?;
        let mut params = CertificateParams::default();
        params
            .distinguished_name
            .push(DnType::CommonName, "KeyArc Device");
        let uri = format!("{DEVICE_URI}{id}");
        params
            .subject_alt_names
            .push(SanType::URI(uri.try_into().map_err(config::invalid)?));
        params.extended_key_usages = vec![
            ExtendedKeyUsagePurpose::ClientAuth,
            ExtendedKeyUsagePurpose::ServerAuth,
        ];
        params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
        let now = OffsetDateTime::now_utc();
        params.not_before = now - time::Duration::days(1);
        params.not_after = now + time::Duration::days(3650);
        let leaf = params
            .self_signed(&key)
            .map_err(config::invalid)?
            .der()
            .clone();
        Ok(Self {
            id,
            leaf,
            key: PrivatePkcs8KeyDer::from(key.serialize_der()).into(),
        })
    }

    pub fn from_der(leaf: Vec<u8>, pkcs8: Vec<u8>) -> io::Result<Self> {
        let leaf = CertificateDer::from(leaf);
        let id = certificate_id(&leaf, UnixTime::now())?;
        let key: PrivateKeyDer<'static> = PrivatePkcs8KeyDer::from(pkcs8).into();
        let provider = crate::tls::ring_provider();
        let signing_key = provider
            .key_provider
            .load_private_key(key.clone_key())
            .map_err(config::invalid)?;
        rustls::sign::CertifiedKey::new(vec![leaf.clone()], signing_key)
            .keys_match()
            .map_err(config::invalid)?;
        Ok(Self { id, leaf, key })
    }

    pub fn id(&self) -> Uuid {
        self.id
    }
    pub fn certificate_der(&self) -> &[u8] {
        self.leaf.as_ref()
    }
    pub fn pkcs8_der(&self) -> &[u8] {
        self.key.secret_der()
    }
    pub fn fingerprint(&self) -> Fingerprint {
        Fingerprint::of(self.certificate_der())
    }
    pub(crate) fn credentials(&self) -> (Vec<CertificateDer<'static>>, PrivateKeyDer<'static>) {
        (vec![self.leaf.clone()], self.key.clone_key())
    }
}

pub(crate) fn certificate_id(der: &[u8], now: UnixTime) -> io::Result<Uuid> {
    if der.len() > MAX_CERT {
        return Err(config::invalid("certificate oversized"));
    }
    let (rest, cert) =
        parse_x509_certificate(der).map_err(|_| config::invalid("invalid certificate DER"))?;
    let now = i64::try_from(now.as_secs()).map_err(config::invalid)?;
    let algorithm = &cert.public_key().algorithm;
    // Require an ECDSA P-256 leaf signed using SHA-256.
    if !rest.is_empty()
        || cert.subject() != cert.issuer()
        || cert.validity().not_before.timestamp() > now
        || cert.validity().not_after.timestamp() < now
        || algorithm.algorithm.to_id_string() != "1.2.840.10045.2.1"
        || algorithm
            .parameters
            .as_ref()
            .and_then(|p| p.as_oid().ok())
            .is_none_or(|oid| oid.to_id_string() != "1.2.840.10045.3.1.7")
        || cert.signature_algorithm.algorithm.to_id_string() != "1.2.840.10045.4.3.2"
        || cert.is_ca()
        || !cert
            .key_usage()
            .ok()
            .flatten()
            .is_some_and(|ku| ku.value.digital_signature())
        || !cert
            .extended_key_usage()
            .ok()
            .flatten()
            .is_some_and(|eku| eku.value.client_auth && eku.value.server_auth)
        || cert.verify_signature(None).is_err()
    {
        return Err(config::invalid("invalid self-signed KeyArc leaf"));
    }
    let san = cert
        .subject_alternative_name()
        .map_err(|_| config::invalid("invalid origin identity SAN"))?
        .ok_or_else(|| config::invalid("missing identity SAN"))?;
    let [GeneralName::URI(uri)] = san.value.general_names.as_slice() else {
        return Err(config::invalid("invalid identity URI"));
    };
    let id = uri
        .strip_prefix(DEVICE_URI)
        .and_then(|id| Uuid::parse_str(id).ok())
        .filter(|id| !id.is_nil() && format!("{DEVICE_URI}{id}") == *uri)
        .ok_or_else(|| config::invalid("invalid device id"))?;
    Ok(id)
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Peer {
    pub leaf_sha256: Fingerprint,
    pub display_name: String,
    pub paired_at: String,
    // Historical pairing directions are metadata, not live permissions.
    pub outbound_control: bool,
    pub inbound_control: bool,
    // Older readers deny unknown fields. Keep enabled stores readable and
    // deliberately fail closed on downgrade if any device is disabled.
    #[serde(default = "default_enabled", skip_serializing_if = "is_enabled")]
    pub enabled: bool,
}

fn default_enabled() -> bool {
    true
}

fn is_enabled(enabled: &bool) -> bool {
    *enabled
}

impl Peer {
    pub fn paired(
        name: String,
        fingerprint: Fingerprint,
        outbound: bool,
        inbound: bool,
    ) -> io::Result<Self> {
        let paired_at = OffsetDateTime::now_utc()
            .format(&Rfc3339)
            .map_err(config::invalid)?;
        Ok(Self {
            leaf_sha256: fingerprint,
            display_name: name,
            paired_at,
            outbound_control: outbound,
            inbound_control: inbound,
            enabled: true,
        })
    }
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct TrustFile {
    schema_version: u32,
    peers: BTreeMap<Uuid, Peer>,
}

pub struct TrustStore {
    path: PathBuf,
}

impl TrustStore {
    pub fn new(path: PathBuf) -> Self {
        Self { path }
    }
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// A missing file means zero trust. Damage or an unsupported schema is an
    /// error, never an empty store to be silently overwritten.
    pub fn load(&self) -> io::Result<BTreeMap<Uuid, Peer>> {
        let bytes = match config::read_limited(&self.path) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(BTreeMap::new()),
            Err(error) => return Err(error),
        };
        let file: TrustFile = config::decode_json(&bytes)?;
        if file.schema_version != 1 {
            return Err(config::invalid("unsupported trust schema"));
        }
        validate_peers(&file.peers)?;
        Ok(file.peers)
    }

    /// Only for migrating the historical single outbound edge, never authorization.
    pub fn only_outbound_peer(&self) -> Option<Uuid> {
        let peers = self.load().ok()?;
        let mut outbound = peers
            .into_iter()
            .filter(|(_, record)| record.outbound_control);
        let (peer, _) = outbound.next()?;
        outbound.next().is_none().then_some(peer)
    }

    pub fn allow(&self, id: Uuid, peer: Peer) -> io::Result<()> {
        let mut peers = self.load()?;
        if let Some(existing) = peers.get_mut(&id) {
            if existing.leaf_sha256 != peer.leaf_sha256 {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "pin changed",
                ));
            }
            existing.inbound_control |= peer.inbound_control;
            existing.outbound_control |= peer.outbound_control;
        } else {
            peers.insert(id, peer);
        }
        self.save(peers)
    }

    pub(crate) fn set_enabled(
        &self,
        id: Uuid,
        enabled: bool,
    ) -> io::Result<Option<BTreeMap<Uuid, Peer>>> {
        let mut peers = self.load()?;
        let Some(peer) = peers.get_mut(&id) else {
            return Ok(None);
        };
        if peer.enabled != enabled {
            peer.enabled = enabled;
            self.save(peers.clone())?;
        }
        Ok(Some(peers))
    }

    pub fn revoke(&self, id: Uuid) -> io::Result<bool> {
        let mut peers = self.load()?;
        let existed = peers.remove(&id).is_some();
        if existed {
            self.save(peers)?;
        }
        Ok(existed)
    }

    fn save(&self, peers: BTreeMap<Uuid, Peer>) -> io::Result<()> {
        validate_peers(&peers)?;
        config::write_json(
            &self.path,
            &TrustFile {
                schema_version: 1,
                peers,
            },
        )
    }
}

fn validate_peers(peers: &BTreeMap<Uuid, Peer>) -> io::Result<()> {
    if peers.len() > MAX_PEERS
        || peers.iter().any(|(id, peer)| {
            id.is_nil()
                || !wire::valid_name(&peer.display_name)
                || OffsetDateTime::parse(&peer.paired_at, &Rfc3339).is_err()
        })
    {
        return Err(config::invalid("invalid trust record"));
    }
    Ok(())
}

pub(crate) fn random_bytes<const N: usize>() -> io::Result<[u8; N]> {
    let mut bytes = [0; N];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| io::Error::other("system random unavailable"))?;
    Ok(bytes)
}

pub(crate) fn random_id() -> io::Result<Uuid> {
    Ok(uuid::Builder::from_random_bytes(random_bytes()?).into_uuid())
}
