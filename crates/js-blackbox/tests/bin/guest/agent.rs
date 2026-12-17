//! The released agent as the guest's host runs it: its identity (a host certificate of a test
//! CA, as hostkeeper issues one), its flags file pointed at the stand-in, its unit started, and the
//! bounded waits the drivers make on what the stand-in hears.

use std::fs;
use std::os::unix::fs::PermissionsExt as _;
use std::time::Duration;

use js_blackbox::{PROBE_EVERY, Seen, Watch};
use rcgen::{
    BasicConstraints, CertificateParams, CertifiedIssuer, DistinguishedName, DnType,
    ExtendedKeyUsagePurpose, IsCa, KeyPair,
};

use crate::standin::Standin;
use crate::system;

/// The id the agent registers under.
pub const HOST_ID: &str = "blackbox-vm-1";

/// The pool it joins.
pub const POOL: &str = "blackbox";

/// Where its certificate and key are written (below the package's `/etc/js-agent`, 0700 root).
const IDENTITY: &str = "/etc/js-agent/identity";

/// The file of its certificate, in [`IDENTITY`].
const HOST_CERT_FILE: &str = "/etc/js-agent/identity/host.crt";

/// The file of its key, in [`IDENTITY`].
const HOST_KEY_FILE: &str = "/etc/js-agent/identity/host.key";

/// The file of the CA it trusts the stand-in's certificate by: its `--ca-cert`.
const CA_FILE: &str = "/etc/js-agent/ca.pem";

/// How long the agent has, from its unit's start, to say hello: its start check and its first
/// request.
pub const HELLO_WITHIN: Duration = Duration::from_secs(180);

/// A host certificate and key for [`HOST_ID`] of a CA made here and dropped: the agent requires
/// one to start, and presents it only to an `https://` server. The stand-in asks for none.
fn identity() -> Result<(String, String), String> {
    let mut ca = CertificateParams::new(Vec::<String>::new()).map_err(|e| format!("CA: {e}"))?;
    ca.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    ca.distinguished_name = DistinguishedName::new();
    ca.distinguished_name
        .push(DnType::CommonName, "test-only hostkeeper CA");
    let ca_key = KeyPair::generate().map_err(|e| format!("CA key: {e}"))?;
    let ca = CertifiedIssuer::self_signed(ca, ca_key).map_err(|e| format!("CA: {e}"))?;
    let key = KeyPair::generate().map_err(|e| format!("host key: {e}"))?;
    let mut host =
        CertificateParams::new(vec![HOST_ID.to_owned()]).map_err(|e| format!("host: {e}"))?;
    host.distinguished_name = DistinguishedName::new();
    host.distinguished_name
        .push(DnType::CommonName, format!("host:{HOST_ID}"));
    host.extended_key_usages = vec![ExtendedKeyUsagePurpose::ClientAuth];
    let cert = host
        .signed_by(&key, &ca)
        .map_err(|e| format!("host certificate: {e}"))?;
    Ok((cert.pem(), key.serialize_pem()))
}

/// Writes the agent's identity and the CA of the stand-in's certificate, then its flags file (the
/// stand-in as its server, trusted by that CA, the test's pool and host id, the identity, and
/// `extra`), and starts its unit.
///
/// # Errors
///
/// A line naming the step that failed.
pub fn start(standin: &Standin, extra: &[String]) -> Result<(), String> {
    let (cert, key) = identity()?;
    fs::create_dir_all(IDENTITY).map_err(|e| format!("make {IDENTITY}: {e}"))?;
    // An error names the file by what it is, never by the path or bytes written to it.
    for (what, at, text, mode) in [
        ("the host's certificate", HOST_CERT_FILE, cert, 0o644),
        ("the host's key", HOST_KEY_FILE, key, 0o600),
        (
            "the stand-in's CA",
            CA_FILE,
            standin.ca_pem().to_owned(),
            0o644,
        ),
    ] {
        fs::write(at, text).map_err(|e| format!("write {what}: {e}"))?;
        fs::set_permissions(at, fs::Permissions::from_mode(mode))
            .map_err(|e| format!("set the mode of {what}: {e}"))?;
    }
    let mut flags = vec![
        format!("--server={}", standin.url()),
        format!("--ca-cert={CA_FILE}"),
        format!("--pool={POOL}"),
        format!("--host-id={HOST_ID}"),
        format!("--host-cert={HOST_CERT_FILE}"),
        format!("--host-key={HOST_KEY_FILE}"),
    ];
    flags.extend_from_slice(extra);
    system::start_agent(&flags)
}

/// Probes `probe` every [`PROBE_EVERY`] on the system's monotonic clock until it sees what is
/// waited for, or for `limit`.
///
/// # Errors
///
/// A line naming `what`, the limit and what was seen last, when it was not seen in time.
pub fn wait(what: &str, limit: Duration, probe: &mut dyn FnMut() -> Seen) -> Result<(), String> {
    let clock = js_system_clock::SystemMonotonic::default();
    let mut pause = std::thread::sleep;
    let mut watch = Watch::new(&clock, &mut pause, PROBE_EVERY);
    watch.until(limit, probe).within(what, limit).map(|_| ())
}

/// Waits for the agent's first hello.
///
/// # Errors
///
/// A line, when none came within [`HELLO_WITHIN`].
pub fn hello(standin: &Standin) -> Result<(), String> {
    wait(
        "the agent's hello to the stand-in",
        HELLO_WITHIN,
        &mut || match standin.heard().hellos {
            0 => Seen::No("no hello".to_owned()),
            _ => Seen::Yes,
        },
    )
}
