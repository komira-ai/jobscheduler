//! The swap size a hello gave, as the host's row `node/<host>` keeps it: the server that took
//! the hello lists it, a server that did not lists it from the row alone, and once a heartbeat
//! of the session reaches it, from its registry; the heartbeats keep it in the row, and a hello
//! that gives none leaves none. A heartbeat that reports new swap facts writes them into the row's
//! claim and swap size, so a server that takes the host up from the row places it by them.

use super::*;
use crate::api::Shared;
use crate::config::parse_token;
use crate::job_api::fleet::Hosts;

/// The swap size the hellos here give: 32 GiB.
const SWAP: u64 = 32 << 30;

/// The hello of `host` through the route of `server`, giving the swap size `swap` (none for
/// `None`), as the session it opened.
async fn join_with(server: &Server, host: &str, swap: Option<u64>) -> Sess {
    let mut hello: Value = serde_json::from_slice(&hello_body(host)).unwrap();
    if let Some(swap) = swap {
        hello["swap_bytes"] = json!(swap);
    }
    let body = Ok(Bytes::from(hello.to_string()));
    let welcome = serve_hello(&server.agents, host, body, &|| ());
    let Json(welcome) = welcome.await.unwrap();
    Sess {
        host: host.to_owned(),
        epoch: welcome.epoch,
        secret: welcome.session,
    }
}

/// The swap size the registry of `server` lists for `host`, which it must list.
fn in_registry(server: &Server, host: &str) -> Option<u64> {
    let hosts = server.agents.registry.hosts();
    let view = hosts.into_iter().find(|view| view.id == id(host));
    view.expect("the registry lists the host").swap_bytes
}

/// The swap size the job service's hosts listing (`ListHosts`, `GET /v1/hosts`) of `server`
/// gives `host`, which it must list, and whether the registry of `server` holds the host.
async fn in_listing(server: &Server, host: &str) -> (Option<u64>, bool) {
    let shared = Shared::new(
        parse_token(&[b'q'; 40]).unwrap(),
        Arc::clone(&server.agents),
    );
    let listed = Hosts::hosts(&shared).await.hosts;
    let entry = listed.into_iter().find(|entry| entry.id == id(host));
    let held = server.holds(host).is_some();
    (entry.expect("the listing lists the host").swap_bytes, held)
}

/// Asserts that the swap size of a hello is in the host's row and listed by the server that took
/// it; that a server started after it lists it from the row alone before any heartbeat reaches
/// it, and from its registry once one does, with no new hello; that the row keeps it through the
/// heartbeats; and that a hello that gives no swap size (an agent from before the field, or one
/// that could not read it) leaves the row and both servers' listings with none. Catches a size
/// listed only by the server that took the hello, one dropped by the row or by a heartbeat, and
/// a size invented for a host that gave none.
#[tokio::test]
async fn the_swap_size_of_a_hello_is_listed_by_every_server() {
    let world = World::new();
    let before = world.server("rows_swap_before", Kind::JOBS);
    let session = join_with(&before, "host-a", Some(SWAP)).await;
    let kept = |world: &World| world.row("host-a").record.swap_bytes;
    assert_eq!(kept(&world), Some(SWAP), "the hello's row");
    assert_eq!(in_registry(&before, "host-a"), Some(SWAP));
    assert_eq!(in_listing(&before, "host-a").await, (Some(SWAP), true));

    let after = world.server("rows_swap_after", Kind::JOBS);
    assert_eq!(in_listing(&after, "host-a").await, (Some(SWAP), false));
    after.beat(&session, Some(1), Vec::new()).await.unwrap();
    assert_eq!(in_registry(&after, "host-a"), Some(SWAP));
    assert_eq!(in_listing(&after, "host-a").await, (Some(SWAP), true));
    after.beat(&session, Some(2), Vec::new()).await.unwrap();
    assert_eq!(kept(&world), Some(SWAP), "after the beats");

    join_with(&before, "host-b", None).await;
    assert_eq!(
        world.row("host-b").record.swap_bytes,
        None,
        "a hello with none"
    );
    assert_eq!(in_registry(&before, "host-b"), None);
    assert_eq!(in_listing(&before, "host-b").await, (None, true));
    assert_eq!(in_listing(&after, "host-b").await, (None, false));
}

/// Asserts that a heartbeat reporting 64 GiB of swap and zswap on writes both into the host's row
/// (its swap size and the `swap-bytes` and `zswap` of its claim) and the registry of the server
/// that took it; that a server started after it lists the new size from the row alone, and from
/// its registry once a beat of the session that reports nothing of swap reaches it; and that such
/// a beat keeps both in the row. Catches beat facts kept by one server's registry alone (every
/// other server would place the host by its hello's swap until the agent started again), and a
/// plain beat that writes the hello's facts back.
#[tokio::test]
async fn the_swap_facts_of_a_beat_reach_the_row_and_every_server() {
    let world = World::new();
    let before = world.server("rows_swap_beat_before", Kind::JOBS);
    let session = join_with(&before, "host-a", Some(SWAP)).await;
    let big = 64_u64 << 30;
    let facts = json!({"swap_bytes": big, "zswap": true});
    before
        .beat_with(&session, Some(1), Vec::new(), facts)
        .await
        .unwrap();
    let kept = |world: &World| {
        let record = world.row("host-a").record;
        let caps = record.claim.map(|claim| claim.capabilities().clone());
        let caps = caps.unwrap_or_default();
        let fact = |key: &str| caps.get(key).cloned();
        (record.swap_bytes, fact("swap-bytes"), fact("zswap"))
    };
    let wanted = (Some(big), Some(big.to_string()), Some("true".to_owned()));
    assert_eq!(kept(&world), wanted, "the beat's row");
    assert_eq!(in_registry(&before, "host-a"), Some(big));

    let after = world.server("rows_swap_beat_after", Kind::JOBS);
    assert_eq!(in_listing(&after, "host-a").await, (Some(big), false));
    after.beat(&session, Some(2), Vec::new()).await.unwrap();
    assert_eq!(in_registry(&after, "host-a"), Some(big));
    assert_eq!(kept(&world), wanted, "after a plain beat");
}
