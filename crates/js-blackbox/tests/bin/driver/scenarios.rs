//! The driver: given the root the blackbox runner unpacked the released js-agent `.deb` onto,
//! it starts the server, the switch in front of it and the agent, runs each scenario and holds it
//! to its pass condition (the constants of `js_blackbox`), and says `PASS`, `FAIL` or `NOT RUN`
//! for each. The scenarios run in order on one agent and one server, each from a host in a
//! session; J1 is the start of every other, so when it fails the rest are reported not run. The
//! driver exits 1 when any scenario did not pass: the blackbox test is its status.

use std::path::Path;
use std::process::ExitCode;
use std::time::Duration;

use js_blackbox::{
    BACK_WITHIN, HostSeen, LIVE, LOST, OUTAGE, SESSION_WITHIN, Seen, host as host_of,
};
use js_client::Client;
use js_testkit::dir::TestDir;
use js_testkit::switch::Switch;
use rcgen::string::Ia5String;
use rcgen::{
    BasicConstraints, CertificateParams, CertifiedIssuer, DistinguishedName, DnType,
    ExtendedKeyUsagePurpose, IsCa, KeyPair, SanType,
};
use tokio::runtime::Runtime;

use crate::agent::{self, Agent, HOST_ID, SERVER_NAME};
use crate::host::watch;
use crate::server::{Files, Server};

/// The URI SAN hostkeeper puts in a host certificate beside the host's DNS name.
const HOST_ROLE_URI: &str = "urn:hostkeeper:host-role:host";

/// What every scenario works on.
struct Rig {
    agent: Agent,
    server: Server,
    files: Files,
    /// The forwarder in front of the server's agent port, which the agent reaches the server by.
    switch: Switch,
    /// The job service's client.
    client: Client,
    /// J1: how long after its start the agent was in a session, or why not.
    session: Result<Duration, String>,
    /// The switch's runtime, kept for as long as the switch forwards.
    _runtime: Runtime,
}

/// A scenario: what it found wrong, if anything.
type Scenario = fn(&mut Rig) -> Result<(), String>;

/// The scenarios, in the order they run.
const SCENARIOS: [(&str, Scenario); 3] = [
    ("j1", j1),
    ("server-unreachable", server_unreachable),
    ("server-restart", server_restart),
];

/// Runs the scenarios against the agent the package put under `root`.
pub fn run(root: &Path) -> ExitCode {
    let scratch = TestDir::under(std::env::temp_dir(), "js-blackbox");
    let mut rig = Rig::start(root, &scratch);
    let mut failed = 0u32;
    let mut started = true;
    for (name, scenario) in SCENARIOS {
        if !started {
            println!("NOT RUN {name}: j1, which every scenario starts from, did not pass");
            failed += 1;
            continue;
        }
        match scenario(&mut rig) {
            Ok(()) => println!("PASS {name}"),
            Err(why) => {
                println!("FAIL {name}: {why}\n{}", rig.agent.log());
                failed += 1;
                started &= name != "j1";
            }
        }
    }
    if failed == 0 {
        ExitCode::SUCCESS
    } else {
        println!("{failed} scenario(s) failed or did not run");
        ExitCode::FAILURE
    }
}

impl Rig {
    /// Mints the certificates, starts the server and the switch, and starts the agent, measuring
    /// how long it takes to be in a session.
    fn start(root: &Path, scratch: &Path) -> Rig {
        let (program, version) = agent::program(root);
        let ca = ca();
        let identity = host_identity(&ca);
        let made = rcgen::generate_simple_self_signed(vec![
            SERVER_NAME.to_owned(),
            "127.0.0.1".to_owned(),
        ])
        .expect("the server's certificate");
        let (server_pem, server_key_pem) = (made.cert.pem(), made.signing_key.serialize_pem());
        let files = Files::write(scratch, &ca.pem(), (&server_pem, &server_key_pem));
        let server = Server::start(&files);
        let runtime = Runtime::new().expect("the switch's runtime");
        let switch = runtime.block_on(Switch::start(std::net::SocketAddr::from((
            [127, 0, 0, 1],
            files.agent_port,
        ))));
        let client = Client::connect(
            &format!("https://127.0.0.1:{}", files.job_port),
            &files.client_token,
            Some(files.pem.as_path()),
            Duration::from_secs(10),
        )
        .expect("the job service's client");
        let agent = agent::start(
            &program,
            version,
            scratch,
            &server_pem,
            (&identity.0, &identity.1),
            switch.addr.port(),
        );
        let mut rig = Rig {
            agent,
            server,
            files,
            switch,
            client,
            session: Err("not measured".to_owned()),
            _runtime: runtime,
        };
        rig.session = rig.in_session(SESSION_WITHIN);
        rig
    }

    /// The host as the job service lists it, or why it cannot be read.
    fn host(&self) -> Result<HostSeen, String> {
        let reply = self
            .client
            .get("/v1/hosts")
            .map_err(|e| format!("GET /v1/hosts: {e}"))?;
        if reply.status != 200 {
            return Err(format!("GET /v1/hosts: {} {}", reply.status, reply.body));
        }
        host_of(&reply.body, HOST_ID).ok_or_else(|| format!("{HOST_ID} is not listed"))
    }

    /// Whether the host is in a session: listed live with the package's version, and the
    /// agent's health route 200.
    fn session_now(&self) -> Seen {
        match (self.host(), self.agent.healthy()) {
            (Ok(h), Ok(())) if h.state == LIVE && h.agent_version == self.agent.version => {
                Seen::Yes
            }
            (h, health) => Seen::No(format!("host {h:?}, health {health:?}")),
        }
    }

    /// Waits up to `limit` for the host to be in a session: how long it took, or why not.
    fn in_session(&self, limit: Duration) -> Result<Duration, String> {
        watch(|w| w.until(limit, &mut || self.session_now())).within(
            &format!("in a session with js-agent {}", self.agent.version),
            limit,
        )
    }

    /// The start of every scenario after J1: the host in a session.
    fn steady(&self) -> Result<(), String> {
        self.in_session(SESSION_WITHIN)
            .map(|_| ())
            .map_err(|e| format!("not in a session to start from: {e}"))
    }
}

/// J1. The released agent, with the farm's connection and identity flags, is in a session with
/// the server within 60 s of its start.
fn j1(rig: &mut Rig) -> Result<(), String> {
    let after = rig.session.clone()?;
    println!(
        "j1: in a session {} ms after the agent started",
        after.as_millis()
    );
    Ok(())
}

/// The server is unreachable for 60 s (the switch in front of its agent port closes every
/// connection and takes no new one): the agent is back in a session within 30 s of the server's
/// return.
fn server_unreachable(rig: &mut Rig) -> Result<(), String> {
    rig.steady()?;
    rig.switch.cut();
    let outage = watch(|w| w.hold(OUTAGE, &mut || Ok::<(), String>(())));
    rig.switch.restore();
    outage.kept("the outage")?;
    let back = rig
        .in_session(BACK_WITHIN)
        .map_err(|e| format!("after the server's return: {e}"))?;
    println!(
        "server-unreachable: back in a session {} ms after the server's return",
        back.as_millis()
    );
    Ok(())
}

/// The server is restarted (its stop, as a SIGTERM's drain, then a start over the same files):
/// no listing of the hosts read after the restart shows the host lost, until the host is in a
/// session again, which it is within 60 s; at least one listing is read.
fn server_restart(rig: &mut Rig) -> Result<(), String> {
    rig.steady()?;
    rig.server.restart(&rig.files);
    let mut seen = 0u32;
    let held = watch(|w| {
        w.hold_until(SESSION_WITHIN, &mut || -> Result<bool, String> {
            let Ok(h) = rig.host() else {
                return Ok(false);
            };
            seen += 1;
            if h.state == LOST {
                return Err(format!("the host is listed {LOST} ({h:?})"));
            }
            Ok(matches!(rig.session_now(), Seen::Yes))
        })
    });
    held.kept("the host is never shown lost, and is in a session again")?;
    if seen == 0 {
        return Err("the restarted server never listed the hosts".to_owned());
    }
    Ok(())
}

/// The CA of the hosts' certificates: hostkeeper's CA as the server sees it.
fn ca() -> CertifiedIssuer<'static, KeyPair> {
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
fn host_identity(ca: &CertifiedIssuer<'static, KeyPair>) -> (String, String) {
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
