//! The lease port of the hook on a machine ([`MachineLease`]) when the transport fails or the
//! server answers what is not a reading: the request limit it is given and its range, a server
//! that is down, one that stalls before the head, in the middle of the body or in the TLS
//! handshake, a call answered after a timeout on the same port, the answers that are and are not
//! the typed unknown host, an older server's reading, and a server that drops the connection
//! while it restarts. The steps that loop on the server run over the fakes' clock: their bound
//! is the step's, and no test waits for it or measures it.

use std::net::TcpStream;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::time::Duration;

use js_agent::own_host::{
    HostReading, Lease, LeaseError, MAX_REQUEST_LIMIT, RequestLimit, RequestLimitOutOfRange,
};
use js_agent::update_hook::{Class, Outcome, POLL_SECS, Reason, step};

use super::lease_port::{
    all_unreachable, all_unusable, cut_over, lease, reach, short, unreachable, with_lease,
};
use super::lease_stub::{Reply, Stub, closed};
use super::step_rig::Rig;
use crate::cordon::http::enrol;
use crate::jobs::private;
use crate::support::Scratch;

/// A host reading of every field, as a current server sends it.
const READING: &str = r#"{"id":"mac-1","state":"live","epoch":3,"session_started_ms":5000,"leases":0,"releasing":false,"agent_version":"1.4.0","runtime":"crun"}"#;

/// A host reading with only the fields every server has sent.
const OLDER: &str = r#"{"id":"mac-1","state":"awaiting","epoch":0,"leases":0,"releasing":false}"#;

/// [`READING`], read.
fn reading() -> HostReading {
    HostReading {
        id: "mac-1".to_owned(),
        state: "live".to_owned(),
        epoch: 3,
        session_started_ms: Some(5000),
        leases: 0,
        lease: None,
        releasing: false,
        mark: None,
        cordon: None,
        taint: None,
        agent_version: Some("1.4.0".to_owned()),
        runtime: Some("crun".to_owned()),
    }
}

/// A token file with a token in it: the stub servers take any bearer.
fn token(files: &Scratch) -> std::path::PathBuf {
    files.write("token", "token-0123456789abcdef", 0o600)
}

/// What a call that ran out of its limit says.
fn timed_out(url: &str) -> String {
    format!("cannot talk to {url}: timeout: global")
}

/// Asserts that the limit the port is given is the one each call is held to, against a live
/// server that answers well within the default: with a limit of 1 ns the read, the cordon and
/// the uncordon each time out and the server shows no cordon; with the default limit the same
/// params read the host. No time is measured: 1 ns is over before any request can be answered.
/// It catches a port that ignores the limit it is given for a default of its own.
#[test]
fn the_limit_the_port_is_given_is_the_one_every_call_is_held_to() {
    let enrolled = enrol("hook_lease_limit_live");
    let url = enrolled.server.url();
    let params = reach(&url, Some(enrolled.state.clone()), None);
    let instant = RequestLimit::new(Duration::from_nanos(1)).unwrap();
    for text in all_unreachable(&lease(&params, instant)) {
        assert_eq!(text, timed_out(&url));
    }
    assert!(enrolled.server.host("mac-1").get("cordon").is_none());
    assert_eq!(
        lease(&params, RequestLimit::DEFAULT).host().unwrap().id,
        "mac-1"
    );
}

/// Asserts the range of a request limit: zero, a nanosecond past the maximum, `u64::MAX`
/// seconds and `Duration::MAX` are each refused by `RequestLimitOutOfRange` with the value given,
/// in words that name the range; 1 ns, 1 ms and the maximum are kept as given, and the default
/// is the agent's own limit; and a port made with the maximum is answered (its deadline does
/// not overflow). It catches a limit that reaches the client unchecked: a huge one panics in
/// the client's deadline arithmetic, and zero fails every call unsent.
#[test]
fn a_request_limit_of_zero_or_past_the_maximum_is_refused_by_name() {
    for bad in [
        Duration::ZERO,
        MAX_REQUEST_LIMIT + Duration::from_nanos(1),
        Duration::from_secs(u64::MAX),
        Duration::MAX,
    ] {
        assert_eq!(RequestLimit::new(bad), Err(RequestLimitOutOfRange(bad)));
    }
    assert_eq!(
        RequestLimitOutOfRange(Duration::ZERO).to_string(),
        "a request limit must be more than zero and at most 3600s, not 0ns"
    );
    for good in [
        Duration::from_nanos(1),
        Duration::from_millis(1),
        MAX_REQUEST_LIMIT,
    ] {
        assert_eq!(RequestLimit::new(good).unwrap().get(), good);
    }
    assert_eq!(RequestLimit::DEFAULT.get(), js_agent::REQUEST_LIMIT);

    let files = Scratch::new("hook-lease-limit-range");
    let stub = Stub::start(&[Reply::Answer(200, READING)]);
    let longest = RequestLimit::new(MAX_REQUEST_LIMIT).unwrap();
    let port = lease(&reach(&stub.url, None, Some(token(&files))), longest);
    assert_eq!(port.host().unwrap(), reading());
    assert_eq!(stub.stop(), 1);
}

/// Asserts that a stall at each point of a call ends it at the limit as an unreachable lease,
/// and that the same port is answered on its next call: no head, then a body cut short after
/// its head declared more, each a timeout, then a reading; and over `https://`, a server that
/// takes the connection and never sends its hello times out each of the three calls. Each call
/// is one connection. It catches a limit that covers only part of a call (the head but not the
/// body, or not the handshake), and a port left unusable after a timeout.
#[test]
fn a_stall_at_any_point_of_a_call_is_a_timeout_and_the_same_port_is_answered_after_it() {
    let files = Scratch::new("hook-lease-stalls");
    let stub = Stub::start(&[Reply::Silent, Reply::Partial, Reply::Answer(200, READING)]);
    let port = lease(&reach(&stub.url, None, Some(token(&files))), short());
    assert_eq!(unreachable(port.host()), timed_out(&stub.url), "no head");
    assert_eq!(
        unreachable(port.host()),
        timed_out(&stub.url),
        "a short body"
    );
    assert_eq!(
        port.host().unwrap(),
        reading(),
        "answered after the timeouts"
    );
    assert_eq!(stub.stop(), 3);

    let tls = Stub::start(&[Reply::Silent]);
    let port = lease(&reach(&tls.https_url(), None, Some(token(&files))), short());
    for text in all_unreachable(&port) {
        assert_eq!(text, timed_out(&tls.https_url()));
    }
    assert_eq!(tls.stop(), 3);
}

/// Asserts that a server nothing listens on and one that takes the connection and never
/// answers both end each call of the port as an unreachable lease, the second as a timeout;
/// that `prepare` over either defers (75) with `lease_unreachable`, class environment, and
/// writes no record; and that `verify` over either looks once per poll and ends at its own bound
/// on the fakes' clock: 30 s of bound is three pauses and four looks, and it fails (it runs
/// after the stop, so it has no deferral). The silent server counts every connection, so the
/// three calls, the one look of `prepare` and the four of `verify` each reached it. It catches a
/// port with no request limit (a step would hang on a silent server past the updater's timeout),
/// a failure taken as an answer, and a step whose wait is not bounded by its clock.
#[test]
fn a_server_that_is_down_or_silent_is_a_bounded_unreachable_lease_and_the_steps_end_on_it() {
    let bound = 3 * POLL_SECS;
    let (_held, down) = closed();
    let silent = Stub::start(&[Reply::Silent]);
    let files = Scratch::new("hook-lease-port-down");
    for (url, timeout) in [(down.as_str(), false), (silent.url.as_str(), true)] {
        let port = lease(&reach(url, None, Some(token(&files))), short());
        for text in all_unreachable(&port) {
            assert!(
                text.starts_with(&format!("cannot talk to {url}: ")),
                "{text}"
            );
            assert_eq!(text == timed_out(url), timeout, "{text}");
        }

        let rig = Rig::new("hook-lease-port-down-prepare");
        let done = with_lease(&rig, &port, step::prepare);
        assert_eq!(done.outcome, Outcome::Deferred, "{done:?}");
        assert_eq!(done.report.reason, Some(Reason::LeaseUnreachable));
        assert_eq!(done.report.class, Class::Environment);
        assert!(rig.record().is_none(), "nothing was written");

        let rig = cut_over("hook-lease-port-down-verify", bound);
        let ticks = rig.world.ticks();
        let done = with_lease(&rig, &port, step::verify);
        assert_eq!(done.outcome, Outcome::Failure, "{done:?}");
        assert_eq!(done.report.reason, Some(Reason::LeaseUnreachable));
        assert_eq!(done.report.class, Class::Environment);
        let detail = done.report.detail.unwrap();
        assert!(
            detail.starts_with(&format!("cannot talk to {url}: ")),
            "{detail}"
        );
        assert_eq!(
            rig.world.ticks() - ticks,
            3,
            "one pause per look until the bound"
        );
        assert!(!rig.record().unwrap().verify_ok);
    }
    assert_eq!(silent.stop(), 3 + 1 + 4);
}

/// Asserts that a 403 `host-credential-required` to a call made with the token file, the state
/// root holding no host credential, is told with its cause on each of the three calls (the
/// server's code first, then that this host enrolled with the shared pool token and is to be
/// enrolled again with a join token), and that the same refusal to a call made with the state
/// root's host credential keeps the bare code: the cause is not the pool token there. It
/// catches a refusal that leaves the operator with a bare `lease_unreachable`, or that blames
/// the pool token of a host that has a credential.
#[test]
fn a_host_credential_required_to_the_token_file_names_the_pool_token_as_the_cause() {
    let files = Scratch::new("hook-lease-pool-token");
    let body = r#"{"error":"host-credential-required"}"#;
    let named = LeaseError::Refused(
        "host-credential-required: no host credential in the state root: this host enrolled with the shared pool token; re-enroll with a join token (docs/runbooks/farm-node-enroll.md)".to_owned(),
    );
    let stub = Stub::start(&[Reply::Answer(403, body)]);
    let port = lease(&reach(&stub.url, None, Some(token(&files))), short());
    assert_eq!(port.host().unwrap_err(), named);
    assert_eq!(port.cordon(60).unwrap_err(), named);
    assert_eq!(port.uncordon().unwrap_err(), named);
    assert_eq!(stub.stop(), 3);
    let state = private(&files, "state");
    files.write("state/host-credential", &"a".repeat(64), 0o600);
    let stub = Stub::start(&[Reply::Answer(403, body)]);
    let port = lease(&reach(&stub.url, Some(state), None), short());
    let bare = LeaseError::Refused("host-credential-required".to_owned());
    assert_eq!(port.host().unwrap_err(), bare);
    assert_eq!(port.cordon(60).unwrap_err(), bare);
    assert_eq!(port.uncordon().unwrap_err(), bare);
    assert_eq!(stub.stop(), 3);
}

/// Asserts how each refusal is told on each of the three calls: only a 409 whose code is
/// `unknown-host` is the typed `UnknownHost`; another 409 code and `unknown-host` under another
/// status are refusals by their code; a code that is not a string, an empty body and a body
/// that is not JSON are refusals by `http-<status>`; and a 200 whose body is an error is not
/// understood. It catches a port that takes every 409 for an unknown host, ignores the status,
/// or invents a code from a body that has none.
#[test]
fn only_a_409_unknown_host_is_the_unknown_host_and_every_other_refusal_keeps_its_code() {
    let files = Scratch::new("hook-lease-refusals");
    let refused = |code: &str| LeaseError::Refused(code.to_owned());
    for (status, body, want) in [
        (409, r#"{"error":"unknown-host"}"#, LeaseError::UnknownHost),
        (409, r#"{"error":"host-live"}"#, refused("host-live")),
        (404, r#"{"error":"unknown-host"}"#, refused("unknown-host")),
        (409, r#"{"error":5}"#, refused("http-409")),
        (409, "", refused("http-409")),
        (500, "not json", refused("http-500")),
    ] {
        let stub = Stub::start(&[Reply::Answer(status, body)]);
        let port = lease(&reach(&stub.url, None, Some(token(&files))), short());
        assert_eq!(port.host().unwrap_err(), want, "{status} {body}");
        assert_eq!(port.cordon(60).unwrap_err(), want, "{status} {body}");
        assert_eq!(port.uncordon().unwrap_err(), want, "{status} {body}");
        assert_eq!(stub.stop(), 3);
    }
    let stub = Stub::start(&[Reply::Answer(200, r#"{"error":"unknown-host"}"#)]);
    let port = lease(&reach(&stub.url, None, Some(token(&files))), short());
    for text in all_unusable(&port) {
        assert!(text.starts_with("the answer is not understood: "), "{text}");
    }
    assert_eq!(stub.stop(), 3);
}

/// A reading that is also the reply to a cordon: the host, idle and live, not cordoned before.
const CORDONABLE: &str = r#"{"id":"mac-1","state":"live","epoch":3,"session_started_ms":5000,"leases":0,"releasing":false,"agent_version":"1.4.0","runtime":"crun","already_cordoned":false}"#;

/// What a deferral on a server that dropped the connection says after the client's words.
const NO_ANSWER: &str = ": the lease server did not answer (it may be restarting); nothing was \
     stopped, and the step can run again once it answers";

/// Asserts the deferral of a `prepare` over a server that drops the connection, as the job
/// service's server does while it restarts: exit 75, `lease_unreachable`, class environment, the
/// params' retry, reversible, and a detail that is the client's words and then [`NO_ANSWER`].
fn deferred_on(done: &js_agent::update_hook::Done, rig: &Rig, url: &str) {
    assert_eq!(done.outcome, Outcome::Deferred, "{done:?}");
    assert_eq!(done.report.reason, Some(Reason::LeaseUnreachable));
    assert_eq!(done.report.class, Class::Environment);
    assert_eq!(
        done.report.retry_after_secs,
        Some(rig.params.defer_retry_secs)
    );
    assert!(done.report.reversible);
    let detail = done.report.detail.as_deref().unwrap_or_default();
    assert!(
        detail.starts_with(&format!("cannot talk to {url}: ")),
        "{detail}"
    );
    assert!(detail.ends_with(NO_ANSWER), "{detail}");
}

/// Asserts that a server that reads the request and closes the connection without answering is
/// an unreachable lease on each of the three calls; that `prepare` over it defers with nothing
/// recorded, both when the first reading is dropped and when the cordon is (the record then
/// holds the cordon marked before the ask, unconfirmed); and that a rerun over the same port,
/// once the server answers, places the cordon, confirms it and succeeds. The server counts each
/// connection: one dropped reading, then the reading, the cordon and the wait's reading; then a
/// reading answered, a dropped cordon, and the cordon and the wait's reading of the rerun. It
/// catches an update that fails, and needs a person to retry it, when the job service's server
/// restarts in the same release as the agent.
#[test]
fn a_server_that_drops_the_connection_defers_prepare_and_the_rerun_succeeds_once_it_answers() {
    let files = Scratch::new("hook-lease-dropped");
    let dropping = Stub::start(&[Reply::Dropped]);
    let port = lease(&reach(&dropping.url, None, Some(token(&files))), short());
    for text in all_unreachable(&port) {
        assert!(
            text.starts_with(&format!("cannot talk to {}: ", dropping.url)),
            "{text}"
        );
    }
    assert_eq!(dropping.stop(), 3);

    let stub = Stub::start(&[Reply::Dropped, Reply::Answer(200, CORDONABLE)]);
    let port = lease(&reach(&stub.url, None, Some(token(&files))), short());
    let rig = Rig::new("hook-lease-dropped-reading");
    deferred_on(&with_lease(&rig, &port, step::prepare), &rig, &stub.url);
    assert!(rig.record().is_none(), "nothing was written");
    let done = with_lease(&rig, &port, step::prepare);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    let cordon = rig.record().unwrap().cordon;
    assert!(cordon.placed && !cordon.provisional, "{cordon:?}");
    assert_eq!(stub.stop(), 4);

    let stub = Stub::start(&[
        Reply::Answer(200, CORDONABLE),
        Reply::Dropped,
        Reply::Answer(200, CORDONABLE),
    ]);
    let port = lease(&reach(&stub.url, None, Some(token(&files))), short());
    let rig = Rig::new("hook-lease-dropped-cordon");
    deferred_on(&with_lease(&rig, &port, step::prepare), &rig, &stub.url);
    let cordon = rig.record().unwrap().cordon;
    assert!(cordon.placed && cordon.provisional, "{cordon:?}");
    let done = with_lease(&rig, &port, step::prepare);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    let cordon = rig.record().unwrap().cordon;
    assert!(cordon.placed && !cordon.provisional, "{cordon:?}");
    assert_eq!(stub.stop(), 2 + 3);
}

/// Asserts that a server that answers `prepare`'s reading with a refusal fails the step (exit 1,
/// `lease_unreachable`, class environment, the refusal's code in the detail) and writes no
/// record, for a refused credential, a host the server does not know and a server error: a
/// server that answered is not restarting, and retrying would not change its answer. It catches
/// a deferral that would retry a live server's refusal for ever.
#[test]
fn a_server_that_answers_prepare_with_a_refusal_fails_it() {
    let files = Scratch::new("hook-lease-refused-prepare");
    for (status, body, detail) in [
        (
            403,
            r#"{"error":"join-token-not-admitted"}"#,
            "refused: join-token-not-admitted",
        ),
        (
            409,
            r#"{"error":"unknown-host"}"#,
            "unknown host (409 unknown-host): the lease server has not heard this host say hello since it started",
        ),
        (500, "", "refused: http-500"),
    ] {
        let stub = Stub::start(&[Reply::Answer(status, body)]);
        let port = lease(&reach(&stub.url, None, Some(token(&files))), short());
        let rig = Rig::new("hook-lease-refused-prepare");
        let done = with_lease(&rig, &port, step::prepare);
        assert_eq!(done.outcome, Outcome::Failure, "{done:?}");
        assert_eq!(done.report.reason, Some(Reason::LeaseUnreachable));
        assert_eq!(done.report.class, Class::Environment);
        assert_eq!(done.report.detail.as_deref(), Some(detail));
        assert!(rig.record().is_none(), "nothing was written");
        assert_eq!(stub.stop(), 1);
    }
}

/// Asserts that a reading from a server that sends only the fields every server has sent (a
/// host still awaiting its hello: no session, mark, cordon, taint, version or runtime) is read
/// with each of those absent, not refused. It catches a port that requires a field an older
/// server leaves out.
#[test]
fn an_older_servers_reading_of_an_awaiting_host_is_read_with_its_absent_fields() {
    let files = Scratch::new("hook-lease-older");
    let stub = Stub::start(&[Reply::Answer(200, OLDER)]);
    let port = lease(&reach(&stub.url, None, Some(token(&files))), short());
    assert_eq!(
        port.host().unwrap(),
        HostReading {
            id: "mac-1".to_owned(),
            state: "awaiting".to_owned(),
            epoch: 0,
            session_started_ms: None,
            leases: 0,
            lease: None,
            releasing: false,
            mark: None,
            cordon: None,
            taint: None,
            agent_version: None,
            runtime: None,
        }
    );
    assert_eq!(stub.stop(), 1);
}

/// Asserts that a stub dropped by a failing assertion, while it holds a connection, shuts down
/// all the same: once the panic has unwound, its accept thread has ended, and with it the
/// listener and the connection it held. It catches a stand-in that would keep a thread and its
/// sockets for the rest of the test process after a failure.
#[test]
fn a_stub_dropped_by_a_failed_assertion_stops_its_thread_and_sockets() {
    let mut alive = None;
    let failed = catch_unwind(AssertUnwindSafe(|| {
        let stub = Stub::start(&[Reply::Silent]);
        alive = Some(stub.alive());
        let _held = TcpStream::connect(stub.url.trim_start_matches("http://")).unwrap();
        assert_eq!(1, 2, "an assertion that fails while the stub runs");
    }));
    assert!(failed.is_err());
    let alive = alive.unwrap();
    assert!(
        alive.upgrade().is_none(),
        "the thread and its sockets are gone"
    );
}
