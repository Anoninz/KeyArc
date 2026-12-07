//! Mutual TLS 1.3. Pairing and pinned sessions have distinct verifiers and ALPN.

use crate::identity::{Fingerprint, Identity, Peer, certificate_id};
use rustls::{
    CertificateError, ClientConfig, ClientConnection, DigitallySignedStruct, DistinguishedName,
    Error, ServerConfig, SignatureScheme,
    client::{
        Resumption,
        danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    },
    crypto::{CryptoProvider, verify_tls13_signature},
    pki_types::{CertificateDer, ServerName, UnixTime},
    server::{
        NoServerSessionStorage,
        danger::{ClientCertVerified, ClientCertVerifier},
    },
};
use std::{collections::BTreeMap, sync::Arc};
use uuid::Uuid;

pub const SESSION_ALPN: &[u8] = b"keyarc-kvm/1";
pub const PAIR_ALPN: &[u8] = b"keyarc-pair/1";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Channel {
    Pair,
    Session,
}

impl Channel {
    pub fn alpn(self) -> &'static [u8] {
        match self {
            Self::Pair => PAIR_ALPN,
            Self::Session => SESSION_ALPN,
        }
    }

    pub fn from_offer<'a>(protocols: impl IntoIterator<Item = &'a [u8]>) -> Result<Self, Error> {
        let mut protocols = protocols.into_iter();
        let channel = match protocols.next() {
            Some(PAIR_ALPN) => Self::Pair,
            Some(SESSION_ALPN) => Self::Session,
            _ => return Err(Error::NoApplicationProtocol),
        };
        if protocols.next().is_some() {
            return Err(Error::NoApplicationProtocol);
        }
        Ok(channel)
    }
}

#[derive(Debug)]
pub(crate) struct PinMismatch;

impl std::fmt::Display for PinMismatch {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("certificate fingerprint changed")
    }
}

impl std::error::Error for PinMismatch {}

#[derive(Debug)]
struct Verifier {
    pins: Arc<BTreeMap<Uuid, Peer>>,
    channel: Channel,
    expected: Option<Uuid>,
    local: Uuid,
    provider: Arc<CryptoProvider>,
}

impl Verifier {
    fn leaf(
        &self,
        der: &CertificateDer<'_>,
        chain: &[CertificateDer<'_>],
        now: UnixTime,
    ) -> Result<(), Error> {
        if !chain.is_empty() {
            return Err(Error::InvalidCertificate(CertificateError::BadEncoding));
        }
        let id = certificate_id(der, now)
            .map_err(|_| Error::InvalidCertificate(CertificateError::BadEncoding))?;
        if id == self.local || self.expected.is_some_and(|expected| expected != id) {
            return Err(Error::InvalidCertificate(
                CertificateError::ApplicationVerificationFailure,
            ));
        }
        match self.pins.get(&id) {
            Some(peer) if peer.leaf_sha256 == Fingerprint::of(der) => Ok(()),
            Some(_) => Err(Error::InvalidCertificate(CertificateError::Other(
                rustls::OtherError(Arc::new(PinMismatch)),
            ))),
            None if self.channel == Channel::Pair => Ok(()),
            _ => Err(Error::InvalidCertificate(
                CertificateError::ApplicationVerificationFailure,
            )),
        }
    }

    fn signature(
        &self,
        msg: &[u8],
        leaf: &CertificateDer<'_>,
        sig: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        if sig.scheme != SignatureScheme::ECDSA_NISTP256_SHA256 {
            return Err(Error::InvalidCertificate(CertificateError::BadSignature));
        }
        verify_tls13_signature(
            msg,
            leaf,
            sig,
            &self.provider.signature_verification_algorithms,
        )
    }
}

impl ServerCertVerifier for Verifier {
    fn verify_server_cert(
        &self,
        leaf: &CertificateDer<'_>,
        chain: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, Error> {
        self.leaf(leaf, chain, now)?;
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        Err(Error::General(String::from("TLS 1.2 unavailable")))
    }

    fn verify_tls13_signature(
        &self,
        msg: &[u8],
        leaf: &CertificateDer<'_>,
        sig: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        self.signature(msg, leaf, sig)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ECDSA_NISTP256_SHA256]
    }
}

impl ClientCertVerifier for Verifier {
    fn root_hint_subjects(&self) -> &[DistinguishedName] {
        &[]
    }

    fn verify_client_cert(
        &self,
        leaf: &CertificateDer<'_>,
        chain: &[CertificateDer<'_>],
        now: UnixTime,
    ) -> Result<ClientCertVerified, Error> {
        self.leaf(leaf, chain, now)?;
        Ok(ClientCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        Err(Error::General(String::from("TLS 1.2 unavailable")))
    }

    fn verify_tls13_signature(
        &self,
        msg: &[u8],
        leaf: &CertificateDer<'_>,
        sig: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        self.signature(msg, leaf, sig)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ECDSA_NISTP256_SHA256]
    }
}

fn verifier(
    identity: &Identity,
    pins: Arc<BTreeMap<Uuid, Peer>>,
    channel: Channel,
    expected: Option<Uuid>,
) -> Arc<Verifier> {
    Arc::new(Verifier {
        pins,
        channel,
        expected,
        local: identity.id(),
        provider: Arc::new(ring_provider()),
    })
}

pub(crate) fn client(
    identity: &Identity,
    pins: Arc<BTreeMap<Uuid, Peer>>,
    channel: Channel,
    expected: Option<Uuid>,
) -> Result<ClientConnection, Error> {
    let verifier = verifier(identity, pins, channel, expected);
    let (cert, key) = identity.credentials();
    let mut config = ClientConfig::builder_with_provider(Arc::clone(&verifier.provider))
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_client_auth_cert(cert, key)?;
    config.alpn_protocols = vec![channel.alpn().to_vec()];
    config.resumption = Resumption::disabled();
    config.enable_early_data = false;
    config.enable_sni = false;
    // The verifier authenticates the URI SAN and fingerprint. IPs and DNS-SD
    // names are routing hints, so no name from the network goes into SNI.
    let name = ServerName::try_from("keyarc.invalid")
        .map_err(|_| Error::General("invalid internal name".into()))?;
    ClientConnection::new(Arc::new(config), name)
}

pub(crate) fn server(
    identity: &Identity,
    pins: Arc<BTreeMap<Uuid, Peer>>,
    channel: Channel,
) -> Result<Arc<ServerConfig>, Error> {
    let verifier = verifier(identity, pins, channel, None);
    let (cert, key) = identity.credentials();
    let mut config = ServerConfig::builder_with_provider(Arc::clone(&verifier.provider))
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .with_client_cert_verifier(verifier)
        .with_single_cert(cert, key)?;
    config.alpn_protocols = vec![channel.alpn().to_vec()];
    config.send_tls13_tickets = 0;
    config.max_early_data_size = 0;
    config.session_storage = Arc::new(NoServerSessionStorage {});
    Ok(Arc::new(config))
}

// The selected M1 provider is ring. rustls deprecates it because it
// does not offer post-quantum groups, not because TLS 1.3 is deprecated.
#[allow(deprecated)]
pub(crate) fn ring_provider() -> CryptoProvider {
    rustls::crypto::ring::default_provider()
}
