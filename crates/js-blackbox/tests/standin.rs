//! The wire stand-in the VM drivers put in the job service's place (tests/bin/guest/standin.rs),
//! asked on its loopback port the way the released agent asks it: by js-client with a host
//! identity, which the client presents to an `https://` server alone, trusting the stand-in's
//! CA as the agent's `--ca-cert` makes it. A stand-in the agent cannot reach this way never
//! hears a hello, and every VM test that uses it fails before its first check.

#![cfg(target_os = "linux")]

use std::fs;
use std::os::unix::fs::PermissionsExt as _;
use std::path::Path;
use std::time::Duration;

use js_client::{Client, HostIdentity};
use js_testkit::dir::TestDir;
use rcgen::{
    BasicConstraints, CertificateParams, CertifiedIssuer, DistinguishedName, DnType,
    ExtendedKeyUsagePurpose, IsCa, KeyPair,
};
use serde_json::json;

#[allow(
    dead_code,
    reason = "the drivers' module; these tests ask its wire and read what it heard, and set no mark"
)]
#[path = "bin/guest/standin.rs"]
mod standin;

use standin::Standin;

/// How long one request of these tests may take: a bound, never a pass condition.
const LIMIT: Duration = Duration::from_secs(30);

/// Writes a host certificate and key of a CA made here (the stand-in asks for none, so any CA
/// will do) into `dir`, and the stand-in's CA, and gives the identity and the CA's file.
fn identity(dir: &Path, standin: &Standin) -> (HostIdentity, std::path::PathBuf) {
    let mut ca = CertificateParams::new(Vec::<String>::new()).expect("CA");
    ca.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    let ca = CertifiedIssuer::self_signed(ca, KeyPair::generate().expect("CA key")).expect("CA");
    let key = KeyPair::generate().expect("host key");
    let mut host = CertificateParams::new(vec!["blackbox-vm-1".to_owned()]).expect("host");
    host.distinguished_name = DistinguishedName::new();
    host.distinguished_name
        .push(DnType::CommonName, "host:blackbox-vm-1");
    host.extended_key_usages = vec![ExtendedKeyUsagePurpose::ClientAuth];
    let cert = host.signed_by(&key, &ca).expect("host certificate");
    let (cert_file, key_file, ca_file) = (
        dir.join("host.crt"),
        dir.join("host.key"),
        dir.join("ca.pem"),
    );
    fs::write(&cert_file, cert.pem()).expect("write the certificate");
    fs::write(&key_file, key.serialize_pem()).expect("write the key");
    fs::set_permissions(&key_file, fs::Permissions::from_mode(0o600)).expect("chmod the key");
    fs::write(&ca_file, standin.ca_pem()).expect("write the stand-in's CA");
    (HostIdentity::new(cert_file, key_file), ca_file)
}

#[test]
fn the_agents_client_with_a_host_identity_says_hello_and_beats_to_the_stand_in() {
    let dir = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "standin");
    let standin = Standin::start().expect("the stand-in");
    let (identity, ca) = identity(dir.path(), &standin);
    let client = Client::connect_with_identity(&standin.url(), &identity, Some(&ca), LIMIT)
        .expect("a client of the stand-in");

    let welcome = client
        .post("/v1/agent/hello", &json!({"pool": "blackbox"}))
        .expect("the hello's answer");
    assert_eq!(welcome.status, 200, "{:?}", welcome.body);
    assert_eq!(welcome.body["session"], "blackbox-standin");
    assert_eq!(welcome.body["pool"], "blackbox");

    let result =
        json!({"job_id": "j1", "allocation_id": "j1-1", "outcome": "succeeded", "exit_code": 0});
    let beat = client
        .post(
            "/v1/agent/heartbeat",
            &json!({
                "session": "blackbox-standin",
                "epoch": 1,
                "jobs": [{"job_id": "j1", "state": "exited_unacked", "result": result}],
                "providers_down": ["tierstore"],
            }),
        )
        .expect("the heartbeat's answer");
    assert_eq!(beat.status, 200, "{:?}", beat.body);
    assert_eq!(
        beat.body["job_acks"],
        json!([{"job_id": "j1", "ack": "ACCEPTED"}])
    );

    let heard = standin.heard();
    assert_eq!(heard.hellos, 1);
    assert_eq!(heard.ends, [result]);
    assert_eq!(heard.providers_down, [vec!["tierstore".to_owned()]]);
    assert_eq!(heard.listed, [vec!["j1".to_owned()]]);
}

#[test]
fn the_stand_in_is_named_by_an_https_url_the_agent_presents_its_identity_to() {
    let dir = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "standin");
    let standin = Standin::start().expect("the stand-in");
    let (identity, ca) = identity(dir.path(), &standin);
    assert!(
        standin.url().starts_with("https://127.0.0.1:"),
        "{}",
        standin.url()
    );
    // The stand-in's address over plain http, as it was named before it served TLS: the agent's
    // client refuses it at once, so the agent never starts.
    let plain = standin.url().replacen("https://", "http://", 1);
    let refused = Client::connect_with_identity(&plain, &identity, Some(&ca), LIMIT)
        .err()
        .map(|e| e.to_string());
    assert_eq!(
        refused.as_deref(),
        Some("--server: the host identity is a client certificate, presented only over https://")
    );
}
