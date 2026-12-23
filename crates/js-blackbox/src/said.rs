//! Where a program the drivers start says it listens. Every listener of a program under test
//! binds port 0, so the kernel picks its port when it binds and no other program can take the
//! port first, as it can a number the driver picked by binding port 0 and closing the socket
//! again; the driver then reads the port from what the program says:
//!
//! - js-agent, given `--health-listen 127.0.0.1:0`, writes `js-agent: health route:
//!   http://<addr>/healthz` on its standard error ([`health_route`]);
//! - js-lease-server writes `ready on <addr>` (`--ready-listen`) and `listening on <addr>`
//!   (`--listen`) on its standard output, and its log (standard error) has a line for each other
//!   listener, `... listening for agents addr=<addr>` (`server.agent_listen`), `... listening
//!   for the job service addr=<addr> ...` (`--job-listen`) and `... serving the metrics
//!   addr=<addr>` (`--metrics-listen`) ([`server_listens`]). Every release these drivers start
//!   says them in these words.
//!
//! A program started again writes to the end of the same file: a driver reads what was written
//! since that start.

use std::net::SocketAddr;

/// The start of js-agent's line that names its health route.
const HEALTH_ROUTE: &str = "js-agent: health route: http://";

/// The address of js-agent's health route, from the first line of `output` that names it;
/// `None` before the agent wrote it.
pub fn health_route(output: &str) -> Option<SocketAddr> {
    output.lines().find_map(|line| {
        let rest = line.strip_prefix(HEALTH_ROUTE)?;
        rest.split('/').next().and_then(|addr| addr.parse().ok())
    })
}

/// Where a js-lease-server said its listeners are, each `None` until its line is read.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Listens {
    /// `--listen` (`server.listen`): `listening on <addr>`, the agents' too without
    /// `server.agent_listen`.
    pub listen: Option<SocketAddr>,
    /// `server.agent_listen`, the agent routes alone.
    pub agents: Option<SocketAddr>,
    /// `--job-listen`, the job service.
    pub job: Option<SocketAddr>,
    /// `--metrics-listen`.
    pub metrics: Option<SocketAddr>,
    /// `--ready-listen`: `ready on <addr>`.
    pub ready: Option<SocketAddr>,
}

/// One of a js-lease-server's listeners.
#[derive(Clone, Copy)]
enum Listener {
    Listen,
    Agents,
    Job,
    Metrics,
    Ready,
}

/// The lines the server writes on its standard output, by their start.
const PRINTED: [(&str, Listener); 2] = [
    ("listening on ", Listener::Listen),
    ("ready on ", Listener::Ready),
];

/// The lines of the server's log, by their message, each with its `addr=` field.
const LOGGED: [(&str, Listener); 3] = [
    ("listening for agents", Listener::Agents),
    ("listening for the job service", Listener::Job),
    ("serving the metrics", Listener::Metrics),
];

/// Where a js-lease-server said its listeners are, from `output`: its standard output and its
/// log, in any order. A listener named twice is where its last line says.
pub fn server_listens(output: &str) -> Listens {
    let mut listens = Listens::default();
    for (listener, addr) in output.lines().filter_map(said) {
        let slot = match listener {
            Listener::Listen => &mut listens.listen,
            Listener::Agents => &mut listens.agents,
            Listener::Job => &mut listens.job,
            Listener::Metrics => &mut listens.metrics,
            Listener::Ready => &mut listens.ready,
        };
        *slot = Some(addr);
    }
    listens
}

/// The listener `line` names, and where it is; `None` for any other line, and for a line whose
/// address does not read.
fn said(line: &str) -> Option<(Listener, SocketAddr)> {
    let printed = PRINTED
        .iter()
        .find_map(|(start, listener)| Some((*listener, line.strip_prefix(start)?.trim())));
    let (listener, addr) = match printed {
        Some(found) => found,
        None => {
            let (_, listener) = LOGGED.iter().find(|(words, _)| line.contains(words))?;
            let addr = line
                .split_whitespace()
                .find_map(|word| word.strip_prefix("addr="))?;
            (*listener, addr)
        }
    };
    addr.parse().ok().map(|addr| (listener, addr))
}
