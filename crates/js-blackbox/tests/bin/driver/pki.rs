//! The test certificates of a black-box run: a CA in hostkeeper's place, the host's certificate it
//! issues, and the server's own certificate, each minted when the run starts and kept in its
//! scratch directory alone.

use rcgen::string::Ia5String;
use rcgen::{
    BasicConstraints, CertificateParams, CertifiedIssuer, DistinguishedName, DnType,
    ExtendedKeyUsagePurpose, IsCa, KeyPair, SanType,
};

use crate::agent::{HOST_ID, NAMED_SERVER, SERVER_NAME};

/// The URI SAN hostkeeper puts in a host certificate beside the host's DNS name.
const HOST_ROLE_URI: &str = "urn:hostkeeper:host-role:host";

/// The CA of the hosts' certificates: hostkeeper's CA as the server sees it.
pub fn ca() -> CertifiedIssuer<'static, KeyPair> {
    let mut params = CertificateParams::new(Vec::<String>::new()).expect("CA params");
    params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    params.distinguished_name = DistinguishedName::new();
    params
        .distinguished_name
        .push(DnType::CommonName, "test-only hostkeeper CA");
    let key = KeyPair::generate().expect("a CA key");
    CertifiedIssuer::self_signed(params, key).expect("the CA")
}

/// The host's certificate and key, as PEM, in the shape hostkeeper issues: one DNS name, the
/// host id, and client authentication alone.
pub fn host_identity(ca: &CertifiedIssuer<'static, KeyPair>) -> (String, String) {
    let key = KeyPair::generate().expect("a host key");
    let mut params = CertificateParams::new(vec![HOST_ID.to_owned()]).expect("host params");
    let uri = Ia5String::try_from(HOST_ROLE_URI.to_owned()).expect("an IA5 URI");
    params.subject_alt_names.push(SanType::URI(uri));
    params.distinguished_name = DistinguishedName::new();
    params
        .distinguished_name
        .push(DnType::CommonName, format!("host:{HOST_ID}"));
    params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ClientAuth];
    let cert = params.signed_by(&key, ca).expect("the host certificate");
    (cert.pem(), key.serialize_pem())
}

/// The server's own certificate and key, as PEM and as DER (the DER for a stand-in that answers
/// in the server's place, which the agent must trust as it trusts the server).
pub struct ServerIdentity {
    /// The certificate, PEM.
    pub pem: String,
    /// The key, PEM.
    pub key_pem: String,
    /// The certificate, DER.
    pub der: Vec<u8>,
    /// The key, PKCS #8 DER.
    pub key_der: Vec<u8>,
}

/// The server's own certificate and key: self-signed, for the names the agent reaches it by
/// ([`SERVER_NAME`], and [`NAMED_SERVER`] in a driver that gives the name in a hosts file of its
/// own) and the loopback address the driver's client calls.
pub fn server_identity() -> ServerIdentity {
    let made = rcgen::generate_simple_self_signed(vec![
        SERVER_NAME.to_owned(),
        NAMED_SERVER.to_owned(),
        "127.0.0.1".to_owned(),
    ])
    .expect("the server's certificate");
    ServerIdentity {
        pem: made.cert.pem(),
        key_pem: made.signing_key.serialize_pem(),
        der: made.cert.der().to_vec(),
        key_der: made.signing_key.serialize_der(),
    }
}
