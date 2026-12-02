//! The silence limit a hello is answered with, as the host's row `node/<host>` keeps it: only an
//! agent that reports `silence-bound`, on a server that holds the job tables, is sent a limit,
//! and the row and the welcome carry the same number; a later hello answers for itself, and a
//! changed `server.silence_limit` reaches a host at its next hello.

use js_agent_wire::Welcome;

use super::*;
use crate::job_expiry::JobLimits;

/// The hello of `host` through the route of `server`, its agent reporting `silence-bound` as
/// `value` (not reporting it for `None`); the welcome it was answered with.
async fn said(server: &Server, host: &str, value: Option<&str>) -> Welcome {
    let mut hello: Value = serde_json::from_slice(&hello_body(host)).unwrap();
    if let Some(value) = value {
        hello["capabilities"]["silence-bound"] = json!(value);
    }
    let body = Ok(Bytes::from(hello.to_string()));
    let Json(welcome) = serve_hello(&server.agents, host, body, &|| ())
        .await
        .unwrap();
    welcome
}

/// Asserts that a host reporting `silence-bound` is sent the server's limit in its welcome and
/// has the same limit on its row, in milliseconds; that a host reporting it as anything but
/// `true`, or not at all, is sent none and has none on its row; and that a server without the
/// job tables sends none to a host that reports it. Catches a limit sent to an agent that never
/// said it stops its own jobs, a row that holds another number than the welcome, and a limit
/// sent by a server that has no row to remember it by.
#[tokio::test]
async fn only_a_host_reporting_silence_bound_is_sent_a_limit_and_its_row_keeps_it() {
    let world = World::new();
    let server = world.server("rows_silence_sent", Kind::JOBS);
    let limit = u64::try_from(JobLimits::DEFAULT.silence_limit.as_millis()).unwrap();

    let welcome = said(&server, "host-a", Some("true")).await;
    assert_eq!(welcome.silence_limit_ms, Some(limit));
    assert_eq!(world.row("host-a").record.silence_limit_ms, Some(limit));
    for (host, value) in [("host-b", None), ("host-c", Some("false"))] {
        let welcome = said(&server, host, value).await;
        assert_eq!(welcome.silence_limit_ms, None, "{host}");
        assert_eq!(world.row(host).record.silence_limit_ms, None, "{host}");
    }

    let bare = world.server("rows_silence_bare", Kind::BINDINGS);
    let welcome = said(&bare, "host-d", Some("true")).await;
    assert_eq!(
        welcome.silence_limit_ms, None,
        "a server without job tables"
    );
}

/// Asserts that a hello's limit is the row's from that hello on, so that a hello of the same
/// host that reports no `silence-bound` clears it, and that a changed `server.silence_limit`
/// applies to a host at its next hello: the row keeps the limit the host was sent until then,
/// and the welcome and the row carry the new one after. Catches a limit kept across a hello
/// that sent none, and a row that follows the server's setting before the host was told.
#[tokio::test]
async fn a_hello_replaces_the_limit_and_a_changed_setting_reaches_a_host_at_its_next_hello() {
    let world = World::new();
    let server = world.server("rows_silence_replaced", Kind::JOBS);
    let first = u64::try_from(JobLimits::DEFAULT.silence_limit.as_millis()).unwrap();
    said(&server, "host-a", Some("true")).await;
    assert_eq!(world.row("host-a").record.silence_limit_ms, Some(first));

    let hour = Duration::from_secs(3600);
    let agents = Arc::try_unwrap(server.agents).ok().unwrap();
    let limits = JobLimits::DEFAULT.with_silence_limit(hour);
    let server = Server {
        agents: Arc::new(agents.with_job_limits(limits)),
        ..server
    };
    assert_eq!(
        world.row("host-a").record.silence_limit_ms,
        Some(first),
        "the row before the host's next hello"
    );
    // The host has been silent since: its row is no live session, and a hello is admitted.
    world.advance(hour);
    let welcome = said(&server, "host-a", Some("true")).await;
    assert_eq!(welcome.silence_limit_ms, Some(3_600_000));
    assert_eq!(world.row("host-a").record.silence_limit_ms, Some(3_600_000));

    world.advance(hour);
    let welcome = said(&server, "host-a", None).await;
    assert_eq!(welcome.silence_limit_ms, None);
    assert_eq!(world.row("host-a").record.silence_limit_ms, None);
}
