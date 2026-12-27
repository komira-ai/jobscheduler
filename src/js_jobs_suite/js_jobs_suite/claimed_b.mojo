# =============================================================================
# claimed_b.mojo: the other checks of placements decided on the rows their own
# transaction has locked (`JobStore.place_claimed`).
#
# The port of the second half of crates/js-jobs/src/suite/claimed.rs: the
# checks `a_claimed_placement_moves_the_hosts_reservation_row`,
# `a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host`,
# `a_claimed_placement_deletes_the_marked_jobs_mark`,
# `a_claimed_placement_calls_the_store_only_through_its_transaction`,
# `a_claimed_placement_of_a_missing_job_is_stale`,
# `a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read` and
# `a_requeued_job_is_placed_again_over_its_freed_allocation`. The helpers are
# those of claimed_a.mojo.
#
# Differences from the Rust code:
# - A check takes its back end by value, as `def <check>[B: Backend](backend:
#   B) raises`; an assertion failure raises an `Error` whose text starts with
#   the check's name (say.mojo).
# - The stray index entry is put on the inner store with a `Txn` as Rust does;
#   the reads of the claimed decision are `Read`s of the interference
#   (`take_claim_reads`), compared with `==`, and the calls made while a
#   decision ran are names of `Store` methods (`take_calls_while_deciding`).
# - `rig.snapshot().0` is `rig.snapshot().rows`.
# - Assertions that Rust makes without a message get one that starts with the
#   check's name.
# =============================================================================

from js_jobs.error import JobStoreError
from js_jobs.keys import (
    hostbook as hostbook_key,
    on_host_prefix,
)
from js_jobs.record import Booked
from js_jobs.record_rows import MarkRecord
from js_jobs.states import JobState
from js_jobs.store.whole import Placement
from js_state import Cond, Outcome, Txn, Versioned
from js_state_conformance import Backend
from js_types import JobId

from .claimed_a import (
    _bytes,
    _no_room,
    _placed,
    _refused,
    _some,
    _two_shares,
    _expect_refused,
)
from .common_attempts import allocation_of
from .common_marks import marked
from .fixtures import host, job_id, secs, share, whole_host_spec
from .harness import Rig, rig
from .interfere import Read
from .say import check, debug_list, expect_eq, expect_ne


def _row[
    B: Backend
](rg: Rig[B], key: String, what: String) raises -> Versioned:
    """The row `key`, which must be there (`rig.raw(key).expect(what)`)."""
    var row = rg.raw(key)
    if row is None:
        raise Error(what)
    return row.take()


def _position(reads: List[Read], wanted: Read) -> Int:
    """Where in `reads` the read `wanted` is; -1 when it is not there."""
    for i in range(len(reads)):
        if reads[i] == wanted:
            return i
    return -1


def _has_mark[B: Backend](rg: Rig[B], id: JobId) raises -> Bool:
    """Whether the job `id` has a mark."""
    var mark: Optional[MarkRecord]
    try:
        mark = rg.jobs.get_mark(id)
    except e:
        raise Error("reads: " + String(e))
    return mark is not None


def _debug_reads(reads: List[Read]) -> String:
    """`reads` as Rust's `{:?}` writes a `Vec<Read>`."""
    var out = String("[")
    for i in range(len(reads)):
        if i > 0:
            out += ", "
        out += String(reads[i])
    out += "]"
    return out^


def a_claimed_placement_moves_the_hosts_reservation_row[
    B: Backend
](backend: B) raises:
    """A claimed placement writes the host's reservation row
    (`hostbook/<host>`) in its own transaction, with the allocation's id, and
    every placement on the host moves it; a placement on another host does not
    touch it. Catches a placement that leaves the row alone, which a reader
    working from a picture of the host would not see move."""
    var name = String("a_claimed_placement_moves_the_hosts_reservation_row")
    var rg = rig(backend)
    var plain = Placement()
    var a = host("host-a")
    var b = host("host-b")
    var first = rg.queue("b-first")
    var second = rg.queue_portless("b-second")
    var third = rg.queue_portless("b-third")
    var absent = rg.raw("hostbook/host-a")
    check(absent is None, name, "a row before any placement")

    var one = _placed(rg.jobs, first, a, share(), plain, _no_room(), "placed")
    var row = _row(rg, "hostbook/host-a", "the first placement writes the row")
    check(
        row.value == _bytes(String(one[1].allocation_id)),
        name,
        "the row does not name the allocation the placement made",
    )
    var two = _placed(
        rg.other(), second, a, share(), plain, _no_room(), "placed"
    )
    var moved = _row(rg, "hostbook/host-a", "the row stays")
    check(
        row.version < moved.version,
        name,
        "a second placement did not move the row",
    )
    check(
        moved.value == _bytes(String(two[1].allocation_id)),
        name,
        "the row does not name the second placement's allocation",
    )
    _ = _placed(rg.jobs, third, b, share(), plain, _no_room(), "placed")
    var kept = _row(rg, "hostbook/host-a", "the row stays")
    check(
        kept.version == moved.version,
        name,
        "a placement on another host moved this host's row",
    )


def a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host[
    B: Backend
](backend: B) raises:
    """A claimed placement reads the host's reservation row, which locks it,
    before it sums the host's allocations: a placement ahead of it on the host
    has then committed when the sum is taken, so two servers cannot each see
    room the other's booking takes. It asserts the order of the decision's
    reads, since the interleaving it protects is not one a test can force on a
    store that serializes its writers. Catches a sum taken before the row is
    locked."""
    var name = String(
        "a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host"
    )
    var rg = rig(backend)
    var a = host("host-a")
    var id = rg.queue("o-first")
    _ = rg.store[].take_claim_reads()
    _ = _placed(
        rg.jobs,
        id,
        a,
        share(),
        Placement(),
        _some(_two_shares()),
        "placed",
    )
    var reads = rg.store[].take_claim_reads()
    var book = _position(reads, Read.get(hostbook_key(a)))
    if book < 0:
        raise Error("the reservation row is read")
    var sum = _position(reads, Read.scan(on_host_prefix(a)))
    if sum < 0:
        raise Error("the host's entries are read")
    check(
        book < sum,
        name,
        "the host's allocations were summed before its row was read: "
        + _debug_reads(reads),
    )


def a_claimed_placement_deletes_the_marked_jobs_mark[
    B: Backend
](backend: B) raises:
    """A claimed placement of a job that has a mark deletes the mark in its own
    transaction: the job is placed, its mark row is gone, and the host's
    reservation row is written. Catches a claimed placement that leaves the
    mark of the job it placed behind."""
    var name = String("a_claimed_placement_deletes_the_marked_jobs_mark")
    var rg = rig(backend)
    var made = marked(rg, "m-first")
    var id = made[0].copy()
    check(
        _has_mark(rg, id),
        name,
        "the job has a mark before it is placed",
    )
    var placed = _placed(
        rg.jobs,
        id,
        host("host-a"),
        Booked.whole_host(),
        Placement(),
        _no_room(),
        "placed",
    )
    expect_eq(
        placed[0].state, JobState.Placed, name, "the job is not placed"
    )
    check(
        not _has_mark(rg, id),
        name,
        "the placement left the mark",
    )


def a_claimed_placement_calls_the_store_only_through_its_transaction[
    B: Backend
](backend: B) raises:
    """A claimed placement makes no call on the store while its decision runs:
    everything it reads, and the store's time it stamps the placement with,
    comes through the transaction or from before it. A call on the store itself
    from inside the decision needs a second connection of the pool while the
    decision's transaction holds the first; with every other connection waiting
    on that transaction's locks, the call waits for one that only comes back
    when their statements time out. Catches a decision that reads the store's
    time (or anything else) on the store instead of through its transaction."""
    var name = String(
        "a_claimed_placement_calls_the_store_only_through_its_transaction"
    )
    var rg = rig(backend)
    var a = host("host-a")
    var shared = rg.queue("t-shared")
    var whole = rg.queue("t-whole")
    _ = rg.store[].take_calls_while_deciding()
    var placement = Placement()
    placement.prepare_timeout_ns = Optional[UInt64](secs(60))
    _ = _placed(
        rg.jobs,
        shared,
        a,
        share(),
        placement,
        _some(_two_shares()),
        "placed",
    )
    _ = _placed(
        rg.jobs,
        whole,
        host("host-b"),
        Booked.whole_host(),
        placement,
        _no_room(),
        "placed",
    )
    var calls = rg.store[].take_calls_while_deciding()
    check(
        len(calls) == 0,
        name,
        "the decision called the store outside its transaction (left: "
        + debug_list(calls)
        + ", right: [])",
    )


def a_claimed_placement_of_a_missing_job_is_stale[
    B: Backend
](backend: B) raises:
    """A job that does not exist is not claimed: the placement answers `Stale`
    and writes nothing. Catches a placement of a missing job that creates
    rows."""
    var name = String("a_claimed_placement_of_a_missing_job_is_stale")
    var rg = rig(backend)
    var ghost = job_id("ghost")
    var before = rg.snapshot()
    var missing = _refused(
        rg.jobs,
        ghost,
        host("host-a"),
        share(),
        Placement(),
        _no_room(),
    )
    _expect_refused(
        missing,
        JobStoreError.stale(ghost),
        name,
        "a job that does not exist was claimed",
    )
    check(
        rg.snapshot().rows == before.rows,
        name,
        "a missing job's placement wrote",
    )


def a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read[
    B: Backend
](backend: B) raises:
    """A stray index entry (an on-host entry whose allocation row is gone) is
    passed over when the host's bookings are counted, and an allocation row
    this build cannot read for the job being placed is an error that writes
    nothing, not a placement over it. Catches a count that stops at a stray
    entry, and a placement that overwrites a row it cannot read."""
    var name = String(
        "a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read"
    )
    var rg = rig(backend)
    var capacity = _two_shares()
    var room = _some(capacity)
    var plain = Placement()
    var a = host("host-a")
    var inner = rg.store[].inner()
    var outcome = Optional[Outcome]()
    try:
        outcome = Optional[Outcome](
            inner[].txn(
                Txn().put(
                    String("idx/alloc/host/host-a/ghost"),
                    List[UInt8](),
                    Cond.any(),
                )
            )
        )
    except e:
        raise Error("reachable: " + String(e))
    if not outcome.value().is_ok():
        raise Error("commits")
    var counted = rg.queue("s-counted")
    _ = _placed(
        rg.jobs,
        counted,
        a,
        share(),
        plain,
        room,
        "the stray entry is not a booking",
    )

    var unreadable = rg.queue("s-unreadable")
    rg.put_raw("alloc/s-unreadable", _bytes(String("not an allocation")))
    var before = rg.snapshot()
    var refused = _refused(rg.jobs, unreadable, a, share(), plain, room)
    var wrong = refused is None
    if refused is not None:
        wrong = not (
            refused.value().is_corrupt() or refused.value().is_unknown_row()
        )
    if wrong:
        var shown = String("Ok(())")
        if refused is not None:
            shown = "Err(" + String(refused.value()) + ")"
        raise Error(name + ": " + shown)
    check(
        rg.snapshot().rows == before.rows,
        name,
        "a refused placement wrote",
    )


def a_requeued_job_is_placed_again_over_its_freed_allocation[
    B: Backend
](backend: B) raises:
    """A job requeued after a failed prepare is placed again by a claimed
    placement over its freed allocation: the new allocation has an id of its
    own, is booked on the new host, and replaces the freed one. Catches a
    claimed placement that cannot place a requeued job, and one that reuses the
    freed allocation's id."""
    var name = String("a_requeued_job_is_placed_again_over_its_freed_allocation")
    var rg = rig(backend)
    var plain = Placement()
    var id = rg.queue_spec("rq", whole_host_spec())
    var first = _placed(
        rg.jobs,
        id,
        host("host-a"),
        Booked.whole_host(),
        plain,
        _no_room(),
        "placed",
    )
    rg.tick()
    try:
        _ = rg.jobs.requeue_failed_prepare(id)
    except e:
        raise Error("a failed prepare requeues the job: " + String(e))
    rg.tick()
    var second = _placed(
        rg.jobs,
        id,
        host("host-b"),
        Booked.whole_host(),
        plain,
        _no_room(),
        "a requeued job is placed again",
    )
    expect_ne(
        second[1].allocation_id,
        first[1].allocation_id,
        name,
        "the new allocation reused the old id",
    )
    check(
        second[0].state == JobState.Placed
        and second[1].host == host("host-b"),
        name,
        "the second placement is not on the new host",
    )
    check(
        allocation_of(rg, id) == second[1],
        name,
        "the freed allocation was not replaced",
    )
