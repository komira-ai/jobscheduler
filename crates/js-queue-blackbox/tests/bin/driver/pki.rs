//! The run's certificates: a CA in hostkeeper's place, which issues each stand-in host's
//! certificate, and the server's own certificate, each minted when the run starts and kept in
//! memory and in the scratch directories alone.

use rcgen::string::Ia5String;
use rcgen::{
    BasicConstraints, CertificateParams, CertifiedIssuer, DistinguishedName, DnType,
    ExtendedKeyUsagePurpose, IsCa, KeyPair, SanType,
};

/// The URI SAN hostkeeper puts in a host certificate beside the host's DNS name.
const HOST_ROLE_URI: &str = "urn:hostkeeper:host-role:host";

/// A certificate and its key, as PEM.
#[derive(Clone)]
pub struct Identity {
    /// The certificate.
    pub cert: String,
    /// Its private key.
    pub key: String,
}

/// The CA of the hosts' certificates and the server's identity.
pub struct Pki {
    ca: CertifiedIssuer<'static, KeyPair>,
    /// The server's certificate (self-signed, for `localhost` and `127.0.0.1`) and key.
    pub server: Identity,
}

impl Pki {
    /// A new CA and server identity.
    pub fn new() -> Result<Pki, String> {
        let fail = |what: &str, e: rcgen::Error| format!("{what}: {e}");
        let mut params =
            CertificateParams::new(Vec::<String>::new()).map_err(|e| fail("CA params", e))?;
        params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        params.distinguished_name = DistinguishedName::new();
        params
            .distinguished_name
            .push(DnType::CommonName, "test-only hostkeeper CA");
        let key = KeyPair::generate().map_err(|e| fail("a CA key", e))?;
        let ca = CertifiedIssuer::self_signed(params, key).map_err(|e| fail("the CA", e))?;
        let made = rcgen::generate_simple_self_signed(vec![
            "localhost".to_owned(),
            "127.0.0.1".to_owned(),
        ])
        .map_err(|e| fail("the server's certificate", e))?;
        Ok(Pki {
            ca,
            server: Identity {
                cert: made.cert.pem(),
                key: made.signing_key.serialize_pem(),
            },
        })
    }

    /// The CA's certificate, as PEM: what the server's `--agent-client-ca` holds.
    pub fn ca_pem(&self) -> String {
        self.ca.pem()
    }

    /// The certificate of the host `host` in the shape hostkeeper issues: one DNS name, the
    /// host id, and client authentication alone.
    pub fn host(&self, host: &str) -> Result<Identity, String> {
        let fail = |what: &str, e: rcgen::Error| format!("{what} of {host}: {e}");
        let key = KeyPair::generate().map_err(|e| fail("a key", e))?;
        let mut params =
            CertificateParams::new(vec![host.to_owned()]).map_err(|e| fail("the params", e))?;
        let uri = Ia5String::try_from(HOST_ROLE_URI.to_owned())
            .map_err(|e| format!("the role URI: {e}"))?;
        params.subject_alt_names.push(SanType::URI(uri));
        params.distinguished_name = DistinguishedName::new();
        params
            .distinguished_name
            .push(DnType::CommonName, format!("host:{host}"));
        params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ClientAuth];
        let cert = params
            .signed_by(&key, &self.ca)
            .map_err(|e| fail("the certificate", e))?;
        Ok(Identity {
            cert: cert.pem(),
            key: key.serialize_pem(),
        })
    }
}
