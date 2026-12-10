//! A placement decided on the rows its own transaction has locked
//! ([`crate::JobStore::place_claimed`]): the capacity check and the booking are one
//! transaction, a job is placed by one of two writers, and the host's reservation row moves.

use std::collections::BTreeSet;

use js_state::Store;
use js_state::conformance::Backend;

use super::{cancelled, host, rig, share};
use crate::interfere::Read;
use crate::keys;
use crate::{Booked, Capacity, EndReason, JobState, JobStoreError, Placement};

/// A host that holds two [`share`]s and no more.
fn two_shares() -> Capacity {
    Capacity {
        cpu_millis: 4000,
        memory_bytes: 2 << 30,
        disk_bytes: 2 << 32,
        accelerators: 2,
        open_files: None,
    }
}

/// Placements on one host from two writers, each decided on what the host holds when it
/// commits: two shares fit and book (the second beside one the other writer made), the third is
/// `HostFull` and its job stays queued with nothing written, another host and a placement given
/// no capacity are not held to this one, and a free gives the room back. Catches a placement that
/// books past the capacity on a stale picture, a refusal that still moves the job, and room that
/// a free does not give back.
pub fn a_claimed_placement_books_only_what_the_host_has_room_for<B: Backend>(backend: &B) {
    let name = "a_claimed_placement_books_only_what_the_host_has_room_for";
    let rig = rig(backend);
    let capacity = two_shares();
    let a = host("host-a");
    let first = rig.queue("c-first");
    let second = rig.queue_portless("c-second");
    let third = rig.queue_portless("c-third");
    let plain = Placement::default();

    rig.other()
        .place_claimed(&first, &a, share(), &plain, Some(&capacity))
        .expect("the first share fits");
    rig.jobs
        .place_claimed(&second, &a, share(), &plain, Some(&capacity))
        .expect("the second share fits beside the first, which another writer made");
    let before = rig.snapshot().0;
    let refused = rig
        .other()
        .place_claimed(&third, &a, share(), &plain, Some(&capacity))
        .map(drop);
    assert_eq!(
        refused,
        Err(JobStoreError::HostFull {
            id: third.clone(),
            host: a.clone()
        }),
        "{name}: a third share was booked on a host with room for two"
    );
    assert_eq!(
        rig.snapshot().0,
        before,
        "{name}: a refused placement wrote"
    );
    let queued = rig.jobs.get_job(&third).expect("reads").expect("a job");
    assert_eq!(
        queued.state,
        JobState::Queued,
        "{name}: the job that was refused left the queue"
    );
    let booked = rig.jobs.booked_on(&a).expect("sums");
    assert_eq!(
        (booked.allocations, booked.cpu_millis),
        (2, 4000),
        "{name}: the host books more than its two shares"
    );

    rig.jobs
        .place_claimed(&third, &host("host-b"), share(), &plain, Some(&capacity))
        .expect("another host has room");
    let fourth = rig.queue_portless("c-fourth");
    rig.jobs
        .place_claimed(&fourth, &a, share(), &plain, None)
        .expect("a placement given no capacity is not held to one");

    let fifth = rig.queue("c-fifth");
    rig.jobs
        .end_and_free(&first, cancelled(), EndReason::Cancelled)
        .expect("the first job's allocation is freed");
    let still = rig
        .jobs
        .place_claimed(&fifth, &a, share(), &plain, Some(&capacity))
        .map(drop);
    assert_eq!(
        still,
        Err(JobStoreError::HostFull {
            id: fifth.clone(),
            host: a.clone()
        }),
        "{name}: the room of a freed share was not counted (the fourth, made with no capacity, holds it)"
    );
    rig.jobs
        .end_and_free(&fourth, cancelled(), EndReason::Cancelled)
        .expect("the fourth job's allocation is freed");
    rig.jobs
        .place_claimed(&fifth, &a, share(), &plain, Some(&capacity))
        .expect("the room two frees gave back is booked");
}

/// A placement given the picture its caller decided on ([`Placement::seen`]) books the host only
/// while every live allocation of the host is one the picture names: an empty host with an
/// empty picture books, another writer's placement whose picture names the host's one
/// allocation books beside it, a placement whose picture missed that second allocation is
/// `HostMoved` with a capacity that has room for it and with none, with its job left queued and
/// nothing written, and once that allocation is freed the same picture books. Catches a picture
/// the store does not check, one checked only beside a capacity, and a freed allocation counted
/// against it.
pub fn a_claimed_placement_refuses_a_host_placed_on_since_its_picture<B: Backend>(backend: &B) {
    let name = "a_claimed_placement_refuses_a_host_placed_on_since_its_picture";
    let rig = rig(backend);
    let capacity = Capacity {
        cpu_millis: 6000,
        memory_bytes: 3 << 30,
        disk_bytes: 3 << 32,
        accelerators: 3,
        open_files: None,
    };
    let a = host("host-a");
    let first = rig.queue_portless("s-first");
    let second = rig.queue_portless("s-second");
    let third = rig.queue_portless("s-third");
    let picture = |seen: BTreeSet<_>| Placement {
        seen: Some(seen),
        ..Placement::default()
    };

    let (_, held) = rig
        .jobs
        .place_claimed(&first, &a, share(), &picture(BTreeSet::new()), None)
        .expect("an empty host is as an empty picture shows it");
    let named = picture(BTreeSet::from([held.allocation_id]));
    rig.other()
        .place_claimed(&second, &a, share(), &named, Some(&capacity))
        .expect("a picture that names the host's one allocation books beside it");
    let before = rig.snapshot().0;
    for room in [Some(&capacity), None] {
        let refused = rig
            .jobs
            .place_claimed(&third, &a, share(), &named, room)
            .map(drop);
        assert_eq!(
            refused,
            Err(JobStoreError::HostMoved {
                id: third.clone(),
                host: a.clone()
            }),
            "{name}: a placement decided without the other writer's allocation booked (capacity {room:?})"
        );
    }
    assert_eq!(
        rig.snapshot().0,
        before,
        "{name}: a refused placement wrote"
    );
    let queued = rig.jobs.get_job(&third).expect("reads").expect("a job");
    assert_eq!(
        queued.state,
        JobState::Queued,
        "{name}: the job that was refused left the queue"
    );

    rig.jobs
        .end_and_free(&second, cancelled(), EndReason::Cancelled)
        .expect("the second job's allocation is freed");
    rig.jobs
        .place_claimed(&third, &a, share(), &named, Some(&capacity))
        .expect("an allocation freed since the picture was read is no bar");
}

/// A whole host books only a host nothing is live on, and a share only a host no allocation
/// books whole. Catches a whole-host placement beside a share, and a share beside a whole host.
pub fn a_whole_host_and_a_share_exclude_each_other_in_the_placement<B: Backend>(backend: &B) {
    let name = "a_whole_host_and_a_share_exclude_each_other_in_the_placement";
    let rig = rig(backend);
    let capacity = two_shares();
    let a = host("host-a");
    let plain = Placement::default();
    let (shared, whole, other) = (
        rig.queue("w-shared"),
        rig.queue("w-whole"),
        rig.queue("w-other"),
    );

    rig.jobs
        .place_claimed(&shared, &a, share(), &plain, Some(&capacity))
        .expect("a share fits an empty host");
    let beside = rig
        .jobs
        .place_claimed(&whole, &a, Booked::WholeHost, &plain, Some(&capacity))
        .map(drop);
    assert_eq!(
        beside,
        Err(JobStoreError::HostFull {
            id: whole.clone(),
            host: a.clone()
        }),
        "{name}: a whole host was booked beside a share"
    );
    rig.jobs
        .end_and_free(&shared, cancelled(), EndReason::Cancelled)
        .expect("freed");
    rig.jobs
        .place_claimed(&whole, &a, Booked::WholeHost, &plain, Some(&capacity))
        .expect("a whole host books an empty host");
    let under = rig
        .jobs
        .place_claimed(&other, &a, share(), &plain, Some(&capacity))
        .map(drop);
    assert_eq!(
        under,
        Err(JobStoreError::HostFull {
            id: other.clone(),
            host: a
        }),
        "{name}: a share was booked on a host a job books whole"
    );
}

/// A job another writer placed between this writer's read and its placement is not placed
/// twice: the decision reads the job as the claim finds it, so the second writer is told the
/// job is no longer queued, writes nothing, and the job stays where the first put it. Catches a
/// job placed on two hosts and a second placement that overwrites the first.
pub fn a_job_another_writer_placed_is_not_placed_again<B: Backend>(backend: &B)
where
    B::Store: 'static,
{
    let name = "a_job_another_writer_placed_is_not_placed_again";
    let rig = rig(backend);
    let id = rig.queue("r-once");
    let plain = Placement::default();
    let other = rig.other();
    let (placing, on) = (id.clone(), host("host-a"));
    rig.store.before_next(move || {
        other
            .place_claimed(&placing, &on, share(), &Placement::default(), None)
            .expect("the other writer places the job first");
    });
    let lost = rig
        .jobs
        .place_claimed(&id, &host("host-b"), share(), &plain, None)
        .map(drop);
    assert_eq!(
        lost,
        Err(JobStoreError::UnexpectedState {
            id: id.clone(),
            expected: JobState::Queued,
            found: JobState::Placed
        }),
        "{name}: a job placed by one writer was placed again by another"
    );
    let job = rig.jobs.get_job(&id).expect("reads").expect("a job");
    assert_eq!(
        job.host,
        Some(host("host-a")),
        "{name}: the first placement did not stand"
    );
    assert_eq!(
        rig.jobs
            .booked_on(&host("host-b"))
            .expect("sums")
            .allocations,
        0,
        "{name}: the host the loser named holds the job"
    );
}

/// A claimed placement writes the host's reservation row (`hostbook/<host>`) in its own
/// transaction, with the allocation's id, and every placement on the host moves it; a placement
/// on another host does not touch it. Catches a placement that leaves the row alone, which a
/// reader working from a picture of the host would not see move.
pub fn a_claimed_placement_moves_the_hosts_reservation_row<B: Backend>(backend: &B) {
    let name = "a_claimed_placement_moves_the_hosts_reservation_row";
    let rig = rig(backend);
    let plain = Placement::default();
    let (a, b) = (host("host-a"), host("host-b"));
    let first = rig.queue("b-first");
    let second = rig.queue_portless("b-second");
    let third = rig.queue_portless("b-third");
    assert!(
        rig.raw("hostbook/host-a").is_none(),
        "{name}: a row before any placement"
    );

    let (_, one) = rig
        .jobs
        .place_claimed(&first, &a, share(), &plain, None)
        .expect("placed");
    let row = rig
        .raw("hostbook/host-a")
        .expect("the first placement writes the row");
    assert_eq!(
        row.value,
        one.allocation_id.to_string().into_bytes(),
        "{name}: the row does not name the allocation the placement made"
    );
    let (_, two) = rig
        .other()
        .place_claimed(&second, &a, share(), &plain, None)
        .expect("placed");
    let moved = rig.raw("hostbook/host-a").expect("the row stays");
    assert!(
        moved.version > row.version,
        "{name}: a second placement did not move the row"
    );
    assert_eq!(moved.value, two.allocation_id.to_string().into_bytes());
    rig.jobs
        .place_claimed(&third, &b, share(), &plain, None)
        .expect("placed");
    assert_eq!(
        rig.raw("hostbook/host-a").expect("the row stays").version,
        moved.version,
        "{name}: a placement on another host moved this host's row"
    );
}

/// A claimed placement reads the host's reservation row, which locks it, before it sums the
/// host's allocations: a placement ahead of it on the host has then committed when the sum is
/// taken, so two servers cannot each see room the other's booking takes. It asserts the order of
/// the decision's reads, since the interleaving it protects is not one a test can force on a
/// store that serializes its writers. Catches a sum taken before the row is locked.
pub fn a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host<B: Backend>(backend: &B) {
    let name = "a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host";
    let rig = rig(backend);
    let a = host("host-a");
    let id = rig.queue("o-first");
    let _ = rig.store.take_claim_reads();
    rig.jobs
        .place_claimed(&id, &a, share(), &Placement::default(), Some(&two_shares()))
        .expect("placed");
    let reads = rig.store.take_claim_reads();
    let at = |wanted: Read| reads.iter().position(|read| *read == wanted);
    let book = at(Read::Get(keys::hostbook(&a))).expect("the reservation row is read");
    let sum = at(Read::Scan(keys::on_host_prefix(&a))).expect("the host's entries are read");
    assert!(
        book < sum,
        "{name}: the host's allocations were summed before its row was read: {reads:?}"
    );
}

/// A claimed placement of a job that has a mark deletes the mark in its own transaction: the job
/// is placed, its mark row is gone, and the host's reservation row is written. Catches a claimed
/// placement that leaves the mark of the job it placed behind.
pub fn a_claimed_placement_deletes_the_marked_jobs_mark<B: Backend>(backend: &B) {
    let name = "a_claimed_placement_deletes_the_marked_jobs_mark";
    let rig = rig(backend);
    let (id, _) = super::marks::marked(&rig, "m-first");
    assert!(
        rig.jobs.get_mark(&id).expect("reads").is_some(),
        "{name}: the job has a mark before it is placed"
    );
    let (placed, _) = rig
        .jobs
        .place_claimed(
            &id,
            &host("host-a"),
            Booked::WholeHost,
            &Placement::default(),
            None,
        )
        .expect("placed");
    assert_eq!(placed.state, JobState::Placed, "{name}");
    assert!(
        rig.jobs.get_mark(&id).expect("reads").is_none(),
        "{name}: the placement left the mark"
    );
}

/// A claimed placement makes no call on the store while its decision runs: everything it reads,
/// and the store's time it stamps the placement with, comes through the transaction or from
/// before it. A call on the store itself from inside the decision needs a second connection of
/// the pool while the decision's transaction holds the first; with every other connection
/// waiting on that transaction's locks, the call waits for one that only comes back when their
/// statements time out. Catches a decision that reads the store's time (or anything else) on
/// the store instead of through its transaction.
pub fn a_claimed_placement_calls_the_store_only_through_its_transaction<B: Backend>(backend: &B) {
    let name = "a_claimed_placement_calls_the_store_only_through_its_transaction";
    let rig = rig(backend);
    let a = host("host-a");
    let shared = rig.queue("t-shared");
    let whole = rig.queue("t-whole");
    let _ = rig.store.take_calls_while_deciding();
    let placement = Placement {
        prepare_timeout: Some(std::time::Duration::from_secs(60)),
        ..Placement::default()
    };
    rig.jobs
        .place_claimed(&shared, &a, share(), &placement, Some(&two_shares()))
        .expect("placed");
    rig.jobs
        .place_claimed(&whole, &host("host-b"), Booked::WholeHost, &placement, None)
        .expect("placed");
    assert_eq!(
        rig.store.take_calls_while_deciding(),
        Vec::<&str>::new(),
        "{name}: the decision called the store outside its transaction"
    );
}

/// A job that does not exist is not claimed: the placement answers `Stale` and writes nothing.
/// Catches a placement of a missing job that creates rows.
pub fn a_claimed_placement_of_a_missing_job_is_stale<B: Backend>(backend: &B) {
    let name = "a_claimed_placement_of_a_missing_job_is_stale";
    let rig = rig(backend);
    let ghost = super::job_id("ghost");
    let before = rig.snapshot().0;
    let missing = rig
        .jobs
        .place_claimed(
            &ghost,
            &host("host-a"),
            share(),
            &Placement::default(),
            None,
        )
        .map(drop);
    assert_eq!(
        missing,
        Err(JobStoreError::Stale { id: ghost }),
        "{name}: a job that does not exist was claimed"
    );
    assert_eq!(
        rig.snapshot().0,
        before,
        "{name}: a missing job's placement wrote"
    );
}

/// A stray index entry (an on-host entry whose allocation row is gone) is passed over when the
/// host's bookings are counted, and an allocation row this build cannot read for the job being
/// placed is an error that writes nothing, not a placement over it. Catches a count that stops at
/// a stray entry, and a placement that overwrites a row it cannot read.
pub fn a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read<B: Backend>(
    backend: &B,
) where
    B::Store: 'static,
{
    let name = "a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read";
    let rig = rig(backend);
    let capacity = two_shares();
    let plain = Placement::default();
    let a = host("host-a");
    rig.store
        .inner()
        .txn(js_state::Txn::new().put(
            "idx/alloc/host/host-a/ghost",
            Vec::new(),
            js_state::Cond::Any,
        ))
        .expect("reachable")
        .expect("commits");
    let counted = rig.queue("s-counted");
    rig.jobs
        .place_claimed(&counted, &a, share(), &plain, Some(&capacity))
        .expect("the stray entry is not a booking");

    let unreadable = rig.queue("s-unreadable");
    rig.put_raw("alloc/s-unreadable", b"not an allocation".to_vec());
    let before = rig.snapshot().0;
    let refused = rig
        .jobs
        .place_claimed(&unreadable, &a, share(), &plain, Some(&capacity))
        .map(drop);
    assert!(
        matches!(
            refused,
            Err(JobStoreError::Corrupt { .. } | JobStoreError::UnknownRow { .. })
        ),
        "{name}: {refused:?}"
    );
    assert_eq!(
        rig.snapshot().0,
        before,
        "{name}: a refused placement wrote"
    );
}

/// A job requeued after a failed prepare is placed again by a claimed placement over its freed
/// allocation: the new allocation has an id of its own, is booked on the new host, and replaces
/// the freed one. Catches a claimed placement that cannot place a requeued job, and one that
/// reuses the freed allocation's id.
pub fn a_requeued_job_is_placed_again_over_its_freed_allocation<B: Backend>(backend: &B) {
    let name = "a_requeued_job_is_placed_again_over_its_freed_allocation";
    let rig = rig(backend);
    let plain = Placement::default();
    let id = rig.queue_spec("rq", super::whole_host_spec());
    let (_, first) = rig
        .jobs
        .place_claimed(&id, &host("host-a"), Booked::WholeHost, &plain, None)
        .expect("placed");
    rig.tick();
    rig.jobs
        .requeue_failed_prepare(&id)
        .expect("a failed prepare requeues the job");
    rig.tick();
    let (placed, second) = rig
        .jobs
        .place_claimed(&id, &host("host-b"), Booked::WholeHost, &plain, None)
        .expect("a requeued job is placed again");
    assert_ne!(
        second.allocation_id, first.allocation_id,
        "{name}: the new allocation reused the old id"
    );
    assert_eq!(
        (placed.state, second.host.clone()),
        (JobState::Placed, host("host-b")),
        "{name}: the second placement is not on the new host"
    );
    assert_eq!(
        rig.jobs.get_allocation(&id).expect("reads"),
        Some(second),
        "{name}: the freed allocation was not replaced"
    );
}
