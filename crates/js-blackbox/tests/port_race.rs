//! The servers the black-box drivers start come up whatever else on the host binds a port. A
//! driver that picks a port number (a socket bound to port 0, its number read, the socket closed)
//! and hands it to a server that binds it later leaves a window in which any other program (another
//! black-box test on the same farm host, a connection's source port) can take that number, and the
//! server's start then fails with `Address already in use`.
//!
//! Each test here is that program: it binds, at the worst moment, every port the driver tells
//! its clients to dial (`Files::agent_port`, `Files::job_port`) that it still can, and the server
//! must start all the same and answer on those ports. The same holds for as long as the server
//! runs, even once the driver has let its files go. The driver's own module (tests/bin/driver/)
//! is the code under test, with the farm's command line and a SQLite store, as the black-box test
//! runs it.

#![cfg(target_os = "linux")]

use std::net::{Ipv4Addr, TcpListener};
use std::path::Path;
use std::time::Duration;

use js_client::Client;
use js_testkit::dir::TestDir;

#[allow(
    dead_code,
    reason = "the black-box driver's module; these tests use its names alone"
)]
#[path = "bin/driver/agent.rs"]
mod agent;
#[allow(
    dead_code,
    reason = "the black-box driver's module; these tests use its files alone"
)]
#[path = "bin/driver/host.rs"]
mod host;
#[allow(
    dead_code,
    reason = "the black-box driver's module; these tests take the server's identity alone"
)]
#[path = "bin/driver/pki.rs"]
mod pki;
#[allow(
    dead_code,
    reason = "the black-box driver's module; these tests start and stop a server of Files::write"
)]
#[path = "bin/driver/server.rs"]
mod server;

use server::{Files, Server};

/// How long one request of these tests may take: a bound, never a pass condition.
const LIMIT: Duration = Duration::from_secs(30);

/// The server's files under `dir`, as the black-box driver writes them.
fn files(dir: &Path) -> Files {
    let ca = pki::ca();
    let identity = pki::server_identity();
    Files::write(dir, &ca.pem(), (&identity.pem, &identity.key_pem))
}

/// The ports the driver gives the server's clients (`files`): the agents' and the job service's.
fn dialed(files: &Files) -> [u16; 2] {
    [files.agent_port, files.job_port]
}

/// Binds each of `ports` that is free now: what any other program on the host can do while
/// nothing is listening on it. The listeners it got.
fn take_ports(ports: [u16; 2]) -> Vec<TcpListener> {
    ports
        .into_iter()
        .filter_map(|port| TcpListener::bind((Ipv4Addr::LOCALHOST, port)).ok())
        .collect()
}

/// The job service answers on the port the driver gives its clients: its host list, 200.
fn answers(files: &Files) -> Result<(), String> {
    let client = Client::connect(
        &format!("https://127.0.0.1:{}", files.job_port),
        &files.client_token,
        Some(files.pem.as_path()),
        LIMIT,
    )
    .map_err(|e| format!("the job service's client: {e}"))?;
    let reply = client
        .get("/v1/hosts")
        .map_err(|e| format!("GET /v1/hosts: {e}"))?;
    match reply.status {
        200 => Ok(()),
        status => Err(format!("GET /v1/hosts: {status} {}", reply.body)),
    }
}

/// Another program binds the ports between the driver's files and the server's first start: the
/// server starts, no port the clients dial was free to take, and the job service answers there.
/// Catches a driver that picks the numbers before the server binds them: its start panics with
/// `the server does not start: --listen: Address already in use (os error 98)`, as the release
/// run's `install_smoke` did.
#[test]
fn a_program_that_binds_the_ports_before_the_server_starts_does_not_stop_it() {
    let dir = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "port-race-start");
    let files = files(dir.path());
    let taken = take_ports(dialed(&files));
    let _server = Server::start(&files);
    assert!(
        taken.is_empty(),
        "another program bound a port the driver gives the clients: {taken:?}"
    );
    answers(&files).expect("the job service, on the port the driver gives its clients");
}

/// Another program binds the ports while the server restarts (after its stop, before its next
/// start over the same files): the server starts again, no port the clients dial was free to
/// take, and the job service answers on the same port as before the restart. Catches a driver
/// whose restart hands the server the numbers it had again, which any program may have bound
/// since the stop.
#[test]
fn a_program_that_binds_the_ports_while_the_server_restarts_does_not_stop_it() {
    let dir = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "port-race-restart");
    let files = files(dir.path());
    let server = Server::start(&files);
    answers(&files).expect("the job service before the restart");
    drop(server);
    let taken = take_ports(dialed(&files));
    let _server = Server::start(&files);
    assert!(
        taken.is_empty(),
        "another program bound a port the driver gives the clients: {taken:?}"
    );
    answers(&files).expect("the job service after the restart, on the same port");
}

/// The driver keeps the server and lets the files it was started from go, as a rig that keeps
/// only the server does: for as long as the server runs, no other program can bind a port the
/// clients dial, and the job service still answers there. Catches a server that leaves its
/// clients' relays to the files alone: their drop closes both ports, and every call of the
/// agent and the job service's client is refused, as the release run's `update_hook` was.
#[test]
fn the_ports_the_clients_dial_stay_held_while_the_server_runs_without_its_files() {
    let dir = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "port-race-files-dropped");
    let files = files(dir.path());
    let server = Server::start(&files);
    let (ports, token, pem) = (
        dialed(&files),
        files.client_token.clone(),
        files.pem.clone(),
    );
    drop(files);
    let taken = take_ports(ports);
    assert!(
        taken.is_empty(),
        "another program bound a port the driver gives the clients: {taken:?}"
    );
    let client = Client::connect(
        &format!("https://127.0.0.1:{}", ports[1]),
        &token,
        Some(pem.as_path()),
        LIMIT,
    )
    .expect("the job service's client");
    let reply = client.get("/v1/hosts").expect("GET /v1/hosts");
    assert_eq!(reply.status, 200, "GET /v1/hosts: {}", reply.body);
    drop(server);
}
