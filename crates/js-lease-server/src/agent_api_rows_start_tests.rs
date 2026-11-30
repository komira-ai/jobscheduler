//! The agent start time a hello gave, as the host's row `node/<host>` keeps it: the server that
//! took the hello lists it, a server that did not lists it from the row alone, and once a
//! heartbeat of the session reaches it, from its registry; the heartbeats keep it in the row,
//! and a hello that gives none leaves none.

use super::*;
use crate::api::Shared;
use crate::config::parse_token;
use crate::job_api::fleet::Hosts;

/// The start time the hellos here give, in seconds since the Unix epoch.
const STARTED: u64 = 1_700_000_000;

/// The hello of `host` through the route of `server`, giving the start time `start` (none for
/// `None`), as the session it opened.
async fn join_with(server: &Server, host: &str, start: Option<u64>) -> Sess {
    let mut hello: Value = serde_json::from_slice(&hello_body(host)).unwrap();
    if let Some(start) = start {
        hello["agent_start_secs"] = json!(start);
    }
    let body = Ok(Bytes::from(hello.to_string()));
    let welcome = serve_hello(&server.agents, server.who.clone(), None, body, &|| ());
    let Json(welcome) = welcome.await.unwrap();
    Sess {
        host: host.to_owned(),
        epoch: welcome.epoch,
        secret: welcome.session,
    }
}

/// The start time the registry of `server` lists for `host`, which it must list.
fn in_registry(server: &Server, host: &str) -> Option<u64> {
    let hosts = server.agents.registry.hosts();
    let view = hosts.into_iter().find(|view| view.id == id(host));
    view.expect("the registry lists the host").agent_start_secs
}

/// The start time the job service's hosts listing (`ListHosts`, `GET /v1/hosts`) of `server`
/// gives `host`, which it must list, and whether the registry of `server` holds the host.
async fn in_listing(server: &Server, host: &str) -> (Option<u64>, bool) {
    let shared = Shared::new(
        parse_token(&[b'q'; 40]).unwrap(),
        Arc::clone(&server.agents),
    );
    let listed = Hosts::hosts(&shared).await.hosts;
    let entry = listed.into_iter().find(|entry| entry.id == id(host));
    let held = server.holds(host).is_some();
    (
        entry.expect("the listing lists the host").agent_start_secs,
        held,
    )
}

/// Asserts that the start time of a hello is in the host's row and listed by the server that
/// took it; that a server started after it lists it from the row alone before any heartbeat
/// reaches it, and from its registry once one does, with no new hello; that the row keeps it
/// through the heartbeats; and that a hello that gives no start time (an agent from before the
/// field, or one whose clock reads before the epoch) leaves the row and both servers' listings
/// with none. Catches a time listed only by the server that took the hello, one dropped by the
/// row or by a heartbeat, and a time invented for a host that gave none.
#[tokio::test]
async fn the_start_time_of_a_hello_is_listed_by_every_server() {
    let world = World::new();
    let before = world.server("rows_start_before", Kind::JOBS);
    let session = join_with(&before, "host-a", Some(STARTED)).await;
    let kept = |world: &World| world.row("host-a").record.agent_start_secs;
    assert_eq!(kept(&world), Some(STARTED), "the hello's row");
    assert_eq!(in_registry(&before, "host-a"), Some(STARTED));
    assert_eq!(in_listing(&before, "host-a").await, (Some(STARTED), true));

    let after = world.server("rows_start_after", Kind::JOBS);
    assert_eq!(in_listing(&after, "host-a").await, (Some(STARTED), false));
    after.beat(&session, Some(1), Vec::new()).await.unwrap();
    assert_eq!(in_registry(&after, "host-a"), Some(STARTED));
    assert_eq!(in_listing(&after, "host-a").await, (Some(STARTED), true));
    after.beat(&session, Some(2), Vec::new()).await.unwrap();
    assert_eq!(kept(&world), Some(STARTED), "after the beats");

    join_with(&before, "host-b", None).await;
    assert_eq!(
        world.row("host-b").record.agent_start_secs,
        None,
        "a hello with none"
    );
    assert_eq!(in_registry(&before, "host-b"), None);
    assert_eq!(in_listing(&before, "host-b").await, (None, true));
    assert_eq!(in_listing(&after, "host-b").await, (None, false));
}
