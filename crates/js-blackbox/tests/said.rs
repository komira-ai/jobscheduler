//! The readers of where a program under test says it listens, held to the lines the released
//! js-agent and js-lease-server write: a driver that misread them would dial a port the program
//! is not on, or wait for a line that came.

use std::net::SocketAddr;

use js_blackbox::{Listens, health_route, server_listens};

fn addr(text: &str) -> SocketAddr {
    text.parse().expect("an address")
}

/// What a js-lease-server with every listener on the farm's command line writes at its start,
/// its standard output and its log in one file, with lines that name no listener between them.
const SERVER_STARTED: &str = "\
ready on 127.0.0.1:40104
2026-12-23T10:15:02.120001Z  INFO js_lease_server::server: serving the readiness route addr=127.0.0.1:40104
2026-12-23T10:15:02.123456Z  INFO js_lease_server::server: listening for agents addr=127.0.0.2:40105
2026-12-23T10:15:02.123457Z  INFO js_lease_server::server: listening for the job service addr=127.0.0.1:40102 tls=true
2026-12-23T10:15:02.123458Z  INFO js_lease_server::server: serving the metrics addr=127.0.0.1:40103
2026-12-23T10:15:02.123459Z  INFO js_lease_server::server: listening addr=127.0.0.1:40101 hosts=0 tls=true logs=memory
listening on 127.0.0.1:40101
";

/// Catches a reader that misses or mixes up a listener: each of the five is where its own line
/// says, and the log's line of the `--listen` listener, and of the readiness route, do not count.
#[test]
fn every_listener_of_the_server_is_where_its_line_says() {
    assert_eq!(
        server_listens(SERVER_STARTED),
        Listens {
            listen: Some(addr("127.0.0.1:40101")),
            agents: Some(addr("127.0.0.2:40105")),
            job: Some(addr("127.0.0.1:40102")),
            metrics: Some(addr("127.0.0.1:40103")),
            ready: Some(addr("127.0.0.1:40104")),
        }
    );
}

/// Catches a reader that takes the first start's ports after a restart: a listener named again
/// is where its last line says.
#[test]
fn a_listener_named_again_is_where_its_last_line_says() {
    let restarted = format!("{SERVER_STARTED}listening on 127.0.0.1:40201\n");
    assert_eq!(
        server_listens(&restarted).listen,
        Some(addr("127.0.0.1:40201"))
    );
}

/// Catches a reader that makes an address up: nothing written, a log line with no address, an
/// address that does not read, and a line that only looks like one, name no listener.
#[test]
fn a_line_without_a_readable_address_names_no_listener() {
    assert_eq!(server_listens(""), Listens::default());
    let unreadable = "\
2026-12-23T10:15:02.123457Z  INFO js_lease_server::server: listening for the job service tls=true
2026-12-23T10:15:02.123458Z  INFO js_lease_server::server: serving the metrics addr=nowhere
listening on 127.0.0.1
ready on
the server is listening on 127.0.0.1:40101
";
    assert_eq!(server_listens(unreadable), Listens::default());
}

/// Catches a reader of the agent's health route that misses it among the agent's other lines,
/// or takes an address that does not read: the first line that names a readable one counts.
#[test]
fn the_agent_names_its_health_route_in_its_log() {
    let log = "\
js-agent: version 0.1.711
js-agent: health route: http:///healthz
js-agent: health route: http://127.0.0.1:40301/healthz
js-agent: health route: http://127.0.0.1:40302/healthz
js-agent: session: welcome
";
    assert_eq!(health_route(log), Some(addr("127.0.0.1:40301")));
}

/// Catches a reader that makes the health route up before the agent wrote it.
#[test]
fn an_agent_that_has_not_named_its_health_route_has_none() {
    assert_eq!(health_route(""), None);
    assert_eq!(
        health_route("js-agent: version 0.1.711\nhealth route: http://127.0.0.1:40301/healthz\n"),
        None
    );
}
