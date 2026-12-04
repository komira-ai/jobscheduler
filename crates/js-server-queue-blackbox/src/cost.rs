//! Q3, the store's cost: what the server's Postgres work must show while hosts heartbeat over
//! a short queue and over a long one.
//!
//! The contract: a heartbeat that changes nothing costs the same number of statements whatever
//! the queue's length, the passes it starts write no job's queue status again, and no store
//! call starts a thread of its own (the server burned 8-9 cores starting 10,400 threads a
//! second when each statement did). The server counts all three on `/metrics`; a release from
//! before the counters has none, so the threads are also counted from outside: the thread ids
//! the system handed out over the window ([`Window::ids_taken`]): a server that starts a thread
//! for each statement takes one id for each statement.
//!
//! Every pass condition is a count; none is a time.

use crate::metrics::Scrape;

/// The store's threads (`js_store_call_threads_total`): none on a server whose every store call
/// runs on its runtime.
pub const STORE_CALL_THREADS: &str = "js_store_call_threads_total";

/// Heartbeats the server answered.
pub const HEARTBEATS: &str = "js_requests_total{route=\"/v1/agent/heartbeat\"}";

/// The statements the heartbeats sent.
pub const HEARTBEAT_STATEMENTS: &str = "js_request_statements_total{route=\"/v1/agent/heartbeat\"}";

/// SubmitJob calls the server answered.
pub const SUBMITS: &str = "js_requests_total{route=\"SubmitJob\"}";

/// The statements the SubmitJob calls sent.
pub const SUBMIT_STATEMENTS: &str = "js_request_statements_total{route=\"SubmitJob\"}";

/// The queue statuses the passes wrote.
pub const QUEUE_STATUS_WRITES: &str = "js_queue_status_writes_total";

/// At most this many thread ids (on average) may be taken for each heartbeat of a window: a
/// server that starts a thread for each statement takes one for each of the dozens a heartbeat
/// and the passes it starts send; one that starts none takes them only for its pool's own
/// threads.
pub const IDS_PER_HEARTBEAT: u64 = 4;

/// One window of heartbeats that changed nothing, sent at one length of the queue.
#[derive(Debug, Clone, PartialEq)]
pub struct Window {
    /// How many jobs were queued.
    pub queued: u64,
    /// The scrape before the first heartbeat.
    pub before: Scrape,
    /// The scrape after the last one was answered.
    pub after: Scrape,
    /// How many heartbeats the stand-in hosts sent.
    pub heartbeats: u64,
    /// How many thread ids the system handed out from just before the first heartbeat to just
    /// after the last: the id of a thread the driver started after the window less that of one
    /// it started before it, less one. The farm's job runs in a process namespace of its own,
    /// so the ids are those of its own processes' threads.
    pub ids_taken: u64,
}

/// A few SubmitJob calls at one length of the queue.
#[derive(Debug, Clone, PartialEq)]
pub struct Submits {
    /// How many jobs were queued before them.
    pub queued: u64,
    /// The scrape before the first call.
    pub before: Scrape,
    /// The scrape after the last one was answered.
    pub after: Scrape,
}

/// What a count of `series` from `before` to `after` was, or the line that says it is missing.
fn risen(window: (&Scrape, &Scrape), series: &str, queued: u64) -> Result<u64, String> {
    window.1.rise(window.0, series).ok_or_else(|| {
        format!(
            "at {queued} queued jobs the server's /metrics has no count {series}: a release from before it does not count it"
        )
    })
}

/// The statements the counted requests of one route sent over `window`, and how many requests
/// there were, as `(statements, requests)`; refused when no request was counted.
fn per_request(
    window: (&Scrape, &Scrape),
    requests: &str,
    statements: &str,
    queued: u64,
) -> Result<(u64, u64), String> {
    let calls = risen(window, requests, queued)?;
    let sent = risen(window, statements, queued)?;
    match calls {
        0 => Err(format!(
            "at {queued} queued jobs the server counted no request of {requests}"
        )),
        _ => Ok((sent, calls)),
    }
}

/// Whether `(sent, calls)` at the long queue costs more a call than at the short one.
fn grew(short: (u64, u64), long: (u64, u64)) -> bool {
    u128::from(long.0) * u128::from(short.1) > u128::from(short.0) * u128::from(long.1)
}

/// The line for a cost per call that grew with the queue.
fn growth(what: &str, short: (&Window, (u64, u64)), long: (&Window, (u64, u64))) -> String {
    format!(
        "{what} cost {}/{} statements at {} queued jobs and {}/{} at {}: the cost grows with the queue",
        short.1.0, short.1.1, short.0.queued, long.1.0, long.1.1, long.0.queued
    )
}

/// Every way the windows `short` and `long` (the same heartbeats over a short queue and a long
/// one) break the contract: a store thread counted, more thread ids taken than
/// [`IDS_PER_HEARTBEAT`] a heartbeat, a queue status written while nothing changed, a heartbeat
/// that costs more statements over the long queue, or a count the server does not have. Empty
/// when it holds.
#[must_use]
pub fn window_breaks(short: &Window, long: &Window) -> Vec<String> {
    let mut breaks = Vec::new();
    for window in [short, long] {
        let scrapes = (&window.before, &window.after);
        match window.after.count(STORE_CALL_THREADS) {
            None => breaks.push(format!(
                "at {} queued jobs the server's /metrics has no {STORE_CALL_THREADS}: a release from before it does not count the threads its store starts",
                window.queued
            )),
            Some(0) => {}
            Some(threads) => breaks.push(format!(
                "at {} queued jobs the store has started {threads} threads for its calls: it starts none",
                window.queued
            )),
        }
        if window.ids_taken >= IDS_PER_HEARTBEAT * window.heartbeats {
            breaks.push(format!(
                "at {} queued jobs {} thread ids were taken while {} heartbeats were answered: the server starts threads for its store calls",
                window.queued, window.ids_taken, window.heartbeats
            ));
        }
        match risen(scrapes, QUEUE_STATUS_WRITES, window.queued) {
            Err(missing) => breaks.push(missing),
            Ok(0) => {}
            Ok(writes) => breaks.push(format!(
                "at {} queued jobs the passes wrote {writes} queue statuses while only heartbeats that changed nothing came in",
                window.queued
            )),
        }
    }
    let costs = [short, long].map(|w| {
        per_request(
            (&w.before, &w.after),
            HEARTBEATS,
            HEARTBEAT_STATEMENTS,
            w.queued,
        )
    });
    match costs {
        [Ok(s), Ok(l)] if grew(s, l) => breaks.push(growth("a heartbeat", (short, s), (long, l))),
        [Ok(_), Ok(_)] => {}
        [s, l] => breaks.extend([s.err(), l.err()].into_iter().flatten()),
    }
    breaks
}

/// Every way `short` and `long` (SubmitJob calls over the short queue and the long one) break
/// the contract: a call that costs more statements over the long queue, or a count the server
/// does not have. Empty when it holds.
#[must_use]
pub fn submit_breaks(short: &Submits, long: &Submits) -> Vec<String> {
    let cost =
        |s: &Submits| per_request((&s.before, &s.after), SUBMITS, SUBMIT_STATEMENTS, s.queued);
    match (cost(short), cost(long)) {
        (Ok(s), Ok(l)) if grew(s, l) => vec![format!(
            "a SubmitJob call cost {}/{} statements at {} queued jobs and {}/{} at {}: the cost grows with the queue",
            s.0, s.1, short.queued, l.0, l.1, long.queued
        )],
        (Ok(_), Ok(_)) => Vec::new(),
        (s, l) => [s.err(), l.err()].into_iter().flatten().collect(),
    }
}
