//! The agent against a real server in the test process: registration, refusals, a server
//! restart, the stop request, and the rate limit.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use js_agent::{Connector, Dialer, Login, Session, Step};
use js_agent_wire::ProtocolRange;
use serde_json::json;

use crate::server::{CLIENT_TOKEN, OtherMajors, Redirect, Server, Spy};
use crate::support::{AMD_MAC, Host, PROFILER_CMD, code, hello, lowest, mac_host};

fn secs(n: u64) -> Duration {
    Duration::from_secs(n)
}

/// A Mac without an Apple GPU: a host that offers no GPU at all.
fn mac_without_gpu() -> Host {
    let mut host = mac_host();
    host.commands = host.commands.with(PROFILER_CMD, Ok(AMD_MAC));
    host
}

/// Asserts the whole path of a host with no GPU: before the agent runs the server lists no
/// host; once the agent has said hello (admitted because its detected `os` is the pool's
/// `macos`) the host is live, serving and listed with its source, its detected capabilities
/// and its label; and after the agent is stopped the host stays listed. It proves a machine
/// with no GPU registers through the ordinary hello with no new selector, and catches an
/// agent whose hello the server does not accept.
#[test]
fn agent_registers_and_the_host_is_listed() {
    let server = Server::start("e2e_listed", &[]);
    assert!(
        server.get("/v1/hosts")["hosts"]
            .as_array()
            .unwrap()
            .is_empty()
    );

    let flags = ["--host-id", "mac-1", "--label", "rack=r1"];
    let agent = crate::server::Agent::spawn(
        server.url(),
        server.identities(),
        &flags,
        mac_without_gpu,
        Dialer,
    );
    assert_eq!(agent.next_wait(), secs(5));

    let host = server.host("mac-1");
    assert_eq!(host["source"], "registered");
    assert_eq!(
        (host["state"].clone(), host["phase"].clone()),
        (json!("live"), json!("serving"))
    );
    assert_eq!(
        host["capabilities"],
        json!({ "arch": "arm64", "compressor": "true", "os": "macos" })
    );
    assert_eq!(host["labels"], json!({ "rack": "r1" }));

    agent.elapse();
    assert_eq!(agent.next_wait(), secs(5));
    let ran = agent.stop();
    assert_eq!(ran.status(), code(0), "{}", ran.err);
    assert_eq!(server.host("mac-1")["source"], "registered");
}

/// Asserts that a Mac with an Apple GPU, whose hello says one GPU of class `apple-m`, is
/// admitted by the same pool and listed live with its GPU: the GPU facts the Mac probe found
/// are accepted by the server's wire checks and reach the host listing.
#[test]
fn an_apple_gpu_host_is_admitted_and_listed() {
    let server = Server::start("e2e_apple", &[]);
    let agent = crate::server::Agent::spawn(
        server.url(),
        server.identities(),
        &["--host-id", "mac-gpu"],
        mac_host,
        Dialer,
    );
    agent.next_wait();
    let host = server.host("mac-gpu");
    assert_eq!(host["state"], "live");
    assert_eq!(
        host["capabilities"],
        json!({ "arch": "arm64", "compressor": "true", "os": "macos" })
    );
    agent.stop();
}

/// Asserts what each refusal of the real server does to the agent: a hello for a host id other
/// than the one its certificate names (403 `certificate-host-mismatch`), a pool the server does
/// not have (403 `unknown-pool`), a Linux host for a pool that asks for `os=macos` (403
/// `shape-not-accepted`) and a second agent claiming a host id that is live (409 `host-live`,
/// which is waited out, not fatal). The first three end the program with status 2 after one
/// request and register nothing.
#[test]
fn refused_hello_is_fatal_per_code() {
    let server = Server::start("e2e_refused", &[]);

    let agent = crate::server::Agent::spawn_certified_as(
        "mac-2",
        server.url(),
        server.identities(),
        &["--host-id", "mac-1"],
        mac_host,
        Dialer,
    );
    let ran = agent.finish();
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let said = format!(
        "{}\njs-agent: the server refused the hello with status 403 \
         (certificate-host-mismatch); not retrying\n",
        crate::running::fresh_start_line()
    );
    assert_eq!(ran.err, said);
    assert!(
        server.get("/v1/hosts")["hosts"]
            .as_array()
            .unwrap()
            .is_empty()
    );

    let nowhere = crate::server::Agent::spawn(
        server.url(),
        server.identities(),
        &["--host-id", "mac-1", "--pool", "nowhere"],
        mac_host,
        Dialer,
    );
    let ran = nowhere.finish();
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    assert!(ran.err.contains("status 403 (unknown-pool)"), "{}", ran.err);

    let linux = crate::server::Agent::spawn(
        server.url(),
        server.identities(),
        &["--host-id", "linux-1"],
        crate::support::linux_host,
        Dialer,
    );
    let ran = linux.finish();
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    assert!(
        ran.err
            .contains("status 403 (shape-not-accepted, reason below-floor)"),
        "{}",
        ran.err
    );
    assert!(
        server.get("/v1/hosts")["hosts"]
            .as_array()
            .unwrap()
            .is_empty()
    );

    let first = crate::server::Agent::spawn(
        server.url(),
        server.identities(),
        &["--host-id", "mac-1"],
        mac_host,
        Dialer,
    );
    first.next_wait();
    let second = crate::server::Agent::spawn(
        server.url(),
        server.identities(),
        &["--host-id", "mac-1"],
        mac_host,
        Dialer,
    );
    assert_eq!(second.next_wait(), Duration::from_millis(500));
    let ran = second.stop();
    assert_eq!(ran.status(), code(0), "{}", ran.err);
    assert!(
        ran.err.contains("hello failed: status 409 (host-live)"),
        "{}",
        ran.err
    );
    first.stop();
}

/// Asserts that after the server restarts (a new process over the same files) the agent keeps
/// its session: the restarted server serves its next heartbeat from the host's row (the wait
/// stays the heartbeat interval, not the immediate retry of a refused beat), the agent says no
/// second hello, and the host is live in the new server's listing. It catches an agent that
/// heartbeats a dead session for ever, and a restarted server that refuses a beat of a session
/// its rows hold (409 unknown-host), which would cost a second hello. That the server's answer
/// for a host its tables do not hold is still the agent's cue to say hello again is asserted
/// in `server_that_lost_the_host_makes_the_agent_say_hello_again`. That a running job outlives
/// the restart is asserted with a container agent in `jobs/e2e.rs`.
#[test]
fn server_restart_agent_keeps_its_session() {
    let server = Server::start("e2e_restart", &[]);
    let address = Arc::new(Mutex::new(server.url()));
    let agent = crate::server::Agent::spawn(
        server.url(),
        server.identities(),
        &["--host-id", "mac-1"],
        mac_host,
        Redirect(address.clone()),
    );
    agent.next_wait();
    agent.elapse();
    agent.next_wait();

    let server = server.restart();
    *address.lock().unwrap() = server.url();
    agent.elapse();
    assert_eq!(agent.next_wait(), secs(5), "the beat is served");
    assert_eq!(server.host("mac-1")["state"], "live");
    agent.elapse();
    assert_eq!(agent.next_wait(), secs(5));
    let ran = agent.stop();
    assert_eq!(ran.status(), code(0), "{}", ran.err);
    assert!(!ran.err.contains("unknown-host"), "{}", ran.err);
}

/// Asserts that when the server restarts and its job tables are gone, so it holds no row of
/// the host, the agent's next heartbeat is refused as an unknown host, it says hello again at
/// once and is admitted, and the host is live again. It catches an agent that heartbeats a
/// dead session for ever.
#[cfg(target_os = "linux")]
#[test]
fn server_that_lost_the_host_makes_the_agent_say_hello_again() {
    let server = Server::start("e2e_restart_lost", &[]);
    let address = Arc::new(Mutex::new(server.url()));
    let agent = crate::server::Agent::spawn(
        server.url(),
        server.identities(),
        &["--host-id", "mac-1"],
        mac_host,
        Redirect(address.clone()),
    );
    agent.next_wait();
    agent.elapse();
    agent.next_wait();

    let server = server.restart_forgetting_jobs();
    *address.lock().unwrap() = server.url();
    let hosts = server.get("/v1/hosts");
    assert!(hosts["hosts"].as_array().unwrap().is_empty(), "{hosts}");
    agent.elapse();
    assert_eq!(agent.next_wait(), Duration::ZERO);
    agent.elapse();
    assert_eq!(agent.next_wait(), secs(5));

    assert_eq!(server.host("mac-1")["state"], "live");
    agent.elapse();
    assert_eq!(agent.next_wait(), secs(5));
    let ran = agent.stop();
    assert_eq!(ran.status(), code(0), "{}", ran.err);
    assert!(
        ran.err
            .contains("the server lost the session (unknown-host)"),
        "{}",
        ran.err
    );
}

/// Asserts that a stop request makes the agent send the phase `draining` and exit 0, and
/// that the server then lists the host as draining. It catches an agent that exits without
/// telling the server (the host then looks live until its grace runs out). That a draining
/// host is placed nothing is asserted with a container agent in `jobs/e2e.rs`.
#[test]
fn sigterm_marks_the_host_draining() {
    let server = Server::start("e2e_drain", &[]);
    let agent = crate::server::Agent::spawn(
        server.url(),
        server.identities(),
        &["--host-id", "mac-1"],
        mac_host,
        Dialer,
    );
    agent.next_wait();
    assert_eq!(server.host("mac-1")["phase"], "serving");

    let ran = agent.stop();
    assert_eq!(ran.status(), code(0), "{}", ran.err);
    assert!(
        ran.err.contains("draining: the server was told"),
        "{}",
        ran.err
    );
    let host = server.host("mac-1");
    assert_eq!(
        (host["phase"].clone(), host["state"].clone()),
        (json!("draining"), json!("live"))
    );
}

/// Asserts that the hello rate limit is waited out as the server says. The limit is of a host
/// (the credential of its certificate): with a burst of one, a second hello for the host id
/// that is live is answered 429 with a `Retry-After` of the refill interval, the agent waits at
/// least that (not the half second of its own backoff), and once the server's clock has passed
/// it the hello is past the limit and meets the registry's answer (409 `host-live`, waited out
/// at the agent's own backoff, which has doubled once). It catches an agent that ignores the header and retries into the
/// limit, and a client that drops the header.
#[test]
fn a_rate_limited_hello_waits_for_retry_after() {
    let server = Server::start(
        "e2e_rate",
        &["--agent-hello-burst", "1", "--agent-hello-interval", "10s"],
    );
    let spawn = || {
        crate::server::Agent::spawn(
            server.url(),
            server.identities(),
            &["--host-id", "mac-1"],
            mac_host,
            Dialer,
        )
    };
    let first = spawn();
    assert_eq!(first.next_wait(), secs(5));
    let second = spawn();
    assert_eq!(second.next_wait(), secs(10));
    server.clock.advance(secs(10));
    second.elapse();
    // The backoff doubled at the 429 (500 ms, raised to the 10 s asked), so the 409 waits 1 s.
    assert_eq!(second.next_wait(), secs(1));
    assert_eq!(server.host("mac-1")["state"], "live");
    let ran = second.stop();
    assert!(
        ran.err.contains("hello failed: status 429 (rate-limited)"),
        "{}",
        ran.err
    );
    assert!(
        ran.err.contains("hello failed: status 409 (host-live)"),
        "{}",
        ran.err
    );
    first.stop();
}

/// Asserts, against the real server, that its refusal of a hello from an agent of other
/// majors is read as the server sends it: status 400, the code `unsupported-protocol` and
/// the majors the server speaks under `supported`. The scripted tests of the session use
/// bodies the agent's own authors wrote; this pins the shape to the server's type.
#[test]
fn the_servers_unsupported_protocol_refusal_reaches_the_session() {
    let server = Server::start("e2e_majors", &[]);
    let identities = server.identities();
    let mut transport = OtherMajors(ProtocolRange { min: 2, max: 3 })
        .connect(
            &server.url(),
            &Login::HostCertificate(identities.of("mac-1")),
            Some(identities.server_cert()),
        )
        .unwrap();
    let mut session = Session::new(hello("mac-1"), &mut *transport, lowest());
    let Step::Fatal(fatal) = session.tick() else {
        panic!("the server refuses the hello for good");
    };
    assert_eq!(
        (fatal.status, fatal.code.as_str()),
        (400, "unsupported-protocol")
    );
    assert_eq!(fatal.supported, Some(ProtocolRange::THIS));
}

/// Asserts that neither the client token nor the session secret the server issued appears on
/// stdout or stderr of a whole run.
#[test]
fn secrets_absent_from_stderr() {
    let server = Server::start("e2e_secrets", &[]);
    let spy = Spy::default();
    let agent = crate::server::Agent::spawn(
        server.url(),
        server.identities(),
        &["--host-id", "mac-1"],
        mac_host,
        spy.clone(),
    );
    agent.next_wait();
    agent.elapse();
    agent.next_wait();
    let ran = agent.stop();
    assert_eq!(ran.status(), code(0), "{}", ran.err);

    let seen = spy.0.lock().unwrap();
    let secret = seen[0]["session"].as_str().unwrap();
    assert!(
        secret.len() >= 32,
        "the welcome carried no secret: {}",
        seen[0]
    );
    for text in [&ran.err, &ran.out] {
        assert!(!text.contains(secret), "{text}");
        assert!(!text.contains(CLIENT_TOKEN), "{text}");
    }
    assert!(ran.err.contains("registered, epoch 1"), "{}", ran.err);
}
