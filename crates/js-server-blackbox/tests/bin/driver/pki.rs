//! The test certificates of a run: a CA in hostkeeper's place, each stand-in host's certificate
//! it issues, and the server's own certificate, minted when the run starts and kept in its scratch
//! directory alone.

use rcgen::string::Ia5String;
use rcgen::{
    BasicConstraints, CertificateParams, CertifiedIssuer, DistinguishedName, DnType,
    ExtendedKeyUsagePurpose, IsCa, KeyPair, SanType,
};

/// The name the stand-in agents and the gateway's client reach the server by: in the server's
/// certificate, and in the farm image's /etc/hosts.
pub const SERVER_NAME: &str = "localhost";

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

/// The certificate and key of the host `host`, as PEM, in the shape hostkeeper issues: one DNS
/// name, the host id, and client authentication alone.
pub fn host_identity(ca: &CertifiedIssuer<'static, KeyPair>, host: &str) -> (String, String) {
    let key = KeyPair::generate().expect("a host key");
    let mut params = CertificateParams::new(vec![host.to_owned()]).expect("host params");
    let uri = Ia5String::try_from(HOST_ROLE_URI.to_owned()).expect("an IA5 URI");
    params.subject_alt_names.push(SanType::URI(uri));
    params.distinguished_name = DistinguishedName::new();
    params
        .distinguished_name
        .push(DnType::CommonName, format!("host:{host}"));
    params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ClientAuth];
    let cert = params.signed_by(&key, ca).expect("the host certificate");
    (cert.pem(), key.serialize_pem())
}

/// The server's own certificate and key, as PEM: self-signed, for [`SERVER_NAME`] and the
/// loopback address.
pub fn server_identity() -> (String, String) {
    let made =
        rcgen::generate_simple_self_signed(vec![SERVER_NAME.to_owned(), "127.0.0.1".to_owned()])
            .expect("the server's certificate");
    (made.cert.pem(), made.signing_key.serialize_pem())
}
