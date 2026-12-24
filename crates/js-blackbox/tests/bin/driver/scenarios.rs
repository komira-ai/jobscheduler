//! The driver: given the root the blackbox runner unpacked the released js-agent `.deb` onto,
//! it starts the server, the router in front of it, the stand-in that answers in its place while
//! a fault lasts, and the agent, runs each scenario and holds it to its pass condition (the
//! constants of `js_blackbox`), and says `PASS`, `FAIL` or `NOT RUN` for each. The scenarios run
//! in order on one agent and one server, each from a host in a session; J1 is the start of every
//! other, so when it fails the rest are reported not run. The driver exits 1 when any scenario
//! did not pass: the blackbox test is its status. The scenarios of the server's errors, its
//! busy span and its name not found are in faults.rs.

use std::path::Path;
use std::process::ExitCode;
use std::time::Duration;

use js_blackbox::{
    BACK_WITHIN, Heard, HostSeen, LIVE, LOST, OUTAGE, SESSION_WITHIN, Seen, agent_answers,
    host as host_of,
};
use js_client::Client;
use js_testkit::dir::TestDir;
use js_testkit::relay::Relay;

use crate::agent::{self, Agent, HOST_ID, NAMED_SERVER};
use crate::faults::{name_not_found, server_busy, server_errors};
use crate::host::{http_get, watch};
use crate::namespace::Hosts;
use crate::pki::{ca, host_identity, server_identity};
use crate::server::{Files, Server};
use crate::stub::Answering;

/// What every scenario works on.
pub struct Rig {
    pub agent: Agent,
    pub server: Server,
    pub files: Files,
    /// The relay in front of the server's agent port, which the agent reaches the server by: it
    /// passes each connection on to the server, to the stand-in that answers in the server's
    /// place, or to nothing, and a change of where it goes ends the connections it holds, so the
    /// agent's next request is the first to go the new way.
    pub router: Relay,
    /// The stand-in the router sends the agent to while the server's errors last.
    pub stub: Answering,
    /// The hosts file that names the server ([`NAMED_SERVER`]) for the agent.
    pub hosts: Hosts,
    /// The job service's client.
    client: Client,
    /// J1: how long after its start the agent was in a session, or why not.
    session: Result<Duration, String>,
}

/// A scenario: what it found wrong, if anything.
type Scenario = fn(&mut Rig) -> Result<(), String>;

/// The scenarios, in the order they run.
const SCENARIOS: [(&str, Scenario); 6] = [
    ("j1", j1),
    ("server-unreachable", server_unreachable),
    ("server-restart", server_restart),
    ("server-errors", server_errors),
    ("server-busy", server_busy),
    ("name-not-found", name_not_found),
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
        // A scenario that ended the agent (it exited on an error it should have retried) fails
        // alone: the next one starts from the same program started again.
        if let Some(how) = rig.agent.exited() {
            println!("driver: the agent had exited ({how}); started again for {name}");
            rig.agent.restart();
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
    /// Mints the certificates, names the server in the hosts file, starts the server, the router
    /// and the stand-in, and starts the agent, measuring how long it takes to be in a session.
    fn start(root: &Path, scratch: &Path) -> Rig {
        let (program, version) = agent::program(root);
        let hosts = Hosts::bind(scratch, NAMED_SERVER);
        let ca = ca();
        let identity = host_identity(&ca);
        let server_id = server_identity();
        let (server_pem, server_key_pem) = (server_id.pem.clone(), server_id.key_pem.clone());
        let files = Files::write(scratch, &ca.pem(), (&server_pem, &server_key_pem));
        let server = Server::start(&files);
        let router = Relay::start();
        router.to(files.agent_addr());
        let stub = Answering::start(&server_id.der, &server_id.key_der);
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
            router.addr().port(),
        );
        let mut rig = Rig {
            agent,
            server,
            files,
            router,
            stub,
            hosts,
            client,
            session: Err("not measured".to_owned()),
        };
        rig.session = rig.in_session(SESSION_WITHIN);
        rig
    }

    /// The host as the job service lists it, or why it cannot be read.
    pub fn host(&self) -> Result<HostSeen, String> {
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
    pub fn session_now(&self) -> Seen {
        match (self.host(), self.agent.healthy()) {
            (Ok(h), Ok(())) if h.state == LIVE && h.agent_version == self.agent.version => {
                Seen::Yes
            }
            (h, health) => Seen::No(format!("host {h:?}, health {health:?}")),
        }
    }

    /// Waits up to `limit` for the host to be in a session: how long it took, or why not.
    pub fn in_session(&self, limit: Duration) -> Result<Duration, String> {
        watch(|w| w.until(limit, &mut || self.session_now())).within(
            &format!("in a session with js-agent {}", self.agent.version),
            limit,
        )
    }

    /// How many hellos and heartbeats of agents the running server has answered, from its
    /// `/metrics`, or why that cannot be read.
    pub fn answered(&self) -> Result<u64, String> {
        let addr = self
            .server
            .metrics()
            .ok_or_else(|| "the server's command line names no metrics port".to_owned())?;
        let (status, body) = http_get(addr, "/metrics")?;
        if status != 200 {
            return Err(format!("GET /metrics: {status} {body}"));
        }
        agent_answers(&body)
            .ok_or_else(|| format!("GET /metrics: no count of the agents' requests in {body:?}"))
    }

    /// One probe of a wait for the server to have heard the agent since the wait began
    /// (`heard`, the wait's own) and then to list the host in a session ([`Rig::session_now`]).
    pub fn heard_now(&self, heard: &mut Heard) -> Seen {
        match heard.see(self.answered()) {
            Seen::Yes => self.session_now(),
            not_yet => not_yet,
        }
    }

    /// Waits up to `limit` for the server to answer a hello or heartbeat of the agent after this
    /// call, and then to list the host in a session: how long it took, or why not. Unlike
    /// [`Rig::in_session`], a listing that is still live only because the grace has not run out
    /// does not count.
    pub fn heard(&self, limit: Duration) -> Result<Duration, String> {
        let mut heard = Heard::default();
        watch(|w| w.until(limit, &mut || self.heard_now(&mut heard))).within(
            &format!(
                "heard by the server and in a session with js-agent {}",
                self.agent.version
            ),
            limit,
        )
    }

    /// The start of every scenario after J1: the host in a session, heard by the server since
    /// this call ([`Rig::heard`]), so a scenario's fault never starts from a host the server has
    /// not heard for most of the grace.
    pub fn steady(&self) -> Result<(), String> {
        self.heard(SESSION_WITHIN)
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

/// The server is unreachable for 60 s (the router in front of its agent port closes every
/// connection and takes no new one): the agent is back in a session within 30 s of the server's
/// return.
fn server_unreachable(rig: &mut Rig) -> Result<(), String> {
    rig.steady()?;
    rig.router.cut();
    let outage = watch(|w| w.hold(OUTAGE, &mut || Ok::<(), String>(())));
    rig.router.to(rig.files.agent_addr());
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
