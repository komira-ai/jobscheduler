# =============================================================================
# dispatch_a.mojo: the dispatch queue, first half: two servers claiming at
# once, a claim that lapses, an acknowledgement, the start a placement queues
# and the start a whole-host job queues when it moves to starting.
#
# The port of the first five checks of crates/js-jobs/src/suite/dispatch.rs
# (the rest are in dispatch_b.mojo, the helpers in dispatch_support.mojo): the
# dispatch queue (`JobStore::claim_dispatch`, `JobStore::ack_dispatch`): two
# servers never hand out one message at once, a claim that lapses is handed
# out again by the store's clock, an acknowledgement deletes what was handed
# out and nothing else, and the placement that books a host queues its start in
# its own transaction.
#
# Differences from the Rust code:
# - A `Duration` is a `UInt64` of nanoseconds (`LEASE` is `LEASE_NS`).
# - The closures given to `before_next` are `Hook` values: the closure that
#   takes the messages as `server-2` is `Hook.claim_dispatch(..)`, whose
#   messages `Interfere.take_hook_dispatched` returns, and the one that places
#   a job first is `Hook.place_claimed(..)`; the second server they use is
#   opened when they run.
# - The two claiming threads are `fork_join` threads (dispatch_support.mojo).
# - The start body of a placement is compared with `job_start_spec_eq`, since
#   `JobStartSpec` has no `==`.
# - An error that a helper of the harness raises (Rust's `expect`) reaches the
#   caller of a check as `"<check name>: <text>"`.
# =============================================================================

from js_jobs._ordered import OrderedSet
from js_jobs._wire_eq import job_start_spec_eq
from js_jobs.codec.core import Carried
from js_jobs.error import JobStoreError
from js_jobs.ids import AllocationId
from js_jobs.record import Booked, Capacity
from js_jobs.record_rows import AllocationRecord, DispatchMessage, JobRecord
from js_jobs.states import DispatchKind, JobState
from js_jobs.store.whole import Placement
from js_state import StoreTime
from js_state_conformance import Backend
from js_types import HostId, JobId
from js_types.cordon import Asker
from js_wire import JobStartSpec

from .common_attempts import job_of, messages_of
from .common_whole import placed_whole
from .cordons_support import named
from .dispatch_support import (
    LEASE_NS,
    ack,
    acks_none,
    acks_of,
    acks_of_two,
    allocations,
    claim_all,
    claim_at_once,
    claim_by,
    expect_claimed_by,
    expect_ids,
    expect_messages,
    held_by,
    messages,
    no_messages,
    one_share,
    only,
    placed_on,
    queue,
    start,
    unknown_allocation,
)
from .fixtures import secs, host, share, start_body, whole_host_spec
from .harness import Rig
from .harness import rig as make_rig
from .hooks import Hook
from .host_support import expect_refusal_kind
from .say import check, expect_eq, expect_opt_eq


def _once_each[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var placed = OrderedSet[AllocationId]()
    for n in range(6):
        var made = placed_on(rig, "race-" + String(n), "host-a")
        _ = placed.insert(made[1])
    var other = rig.other()
    var a = host("host-a")
    var pair = claim_at_once[B.S](rig.jobs, other, a)
    var first = pair[0].copy()
    var second = pair[1].copy()
    var mine = allocations(first)
    var theirs = allocations(second)
    expect_eq(
        len(first) + len(second),
        len(placed),
        name,
        "a message was handed out twice or not at all (first: "
        + String(len(first))
        + ", second: "
        + String(len(second))
        + ")",
    )
    var both = OrderedSet[AllocationId]()
    for i in range(len(mine)):
        check(not theirs.contains(mine.key_at(i)), name, "a message went to both")
        _ = both.insert(mine.key_at(i))
    for i in range(len(theirs)):
        _ = both.insert(theirs.key_at(i))
    expect_ids(both, placed, name, "a message went to neither")
    expect_claimed_by(first, "server-1", name)
    expect_claimed_by(second, "server-2", name)
    var stored = queue(rig, "host-a")
    expect_eq(
        held_by(stored, "server-1"),
        len(first),
        name,
        "the stored messages do not say what server-1 was handed",
    )
    expect_eq(
        held_by(stored, "server-2"),
        len(second),
        name,
        "the stored messages do not say what server-2 was handed",
    )

    var fresh = OrderedSet[AllocationId]()
    for n in range(2):
        var made = placed_on(rig, "late-" + String(n), "host-a")
        _ = fresh.insert(made[1])
    rig.store[].before_next(Hook.claim_dispatch(host("host-a"), "server-2", LEASE_NS))
    var late = claim_by(rig.jobs, a, "server-1")
    expect_eq(
        len(late),
        0,
        name,
        "messages another server took were handed out again",
    )
    var taken = rig.store[].take_hook_dispatched()
    expect_ids(
        allocations(taken),
        fresh,
        name,
        "the other server took the new messages",
    )


def two_servers_claiming_one_host_at_once_hand_out_each_message_once[
    B: Backend
](backend: B) raises:
    """Two servers that claim one host's messages at the same moment (two
    threads let go by one barrier) hand out each message to exactly one of
    them, and every message to one; and a claim whose messages another server
    takes between its read of the queue and its own claims hands out none of
    them, since each claim reads its message again on the locked row. Catches a
    message handed out twice at once, and a claim decided on the queue as first
    read."""
    var name = String("two_servers_claiming_one_host_at_once_hand_out_each_message_once")
    try:
        _once_each(backend, name)
    except e:
        raise named(name, String(e))


def _lapses[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var made = placed_on(rig, "lapse", "host-a")
    var allocation = made[1]
    var at = StoreTime(rig.clock.now_ns())
    var first = claim_all(rig)
    expect_ids(allocations(first), only(allocation), name, "the first claim")
    expect_opt_eq[StoreTime](
        first[0].claim_until,
        Optional[StoreTime](at.saturating_add(LEASE_NS)),
        name,
        "the hold of the first claim",
    )
    var other = rig.other()
    var held = claim_by(other, a, "server-2")
    expect_eq(len(held), 0, name, "handed out while held")
    var until = first[0].claim_until.value()
    rig.clock.advance_ns(until.since(StoreTime(rig.clock.now_ns())))
    expect_eq(StoreTime(rig.clock.now_ns()), until, name, "the clock is at the end of the hold")
    var at_end = claim_by(other, a, "server-2")
    expect_eq(len(at_end), 0, name, "handed out at its claim_until")
    rig.clock.advance_ns(1)
    var now = StoreTime(rig.clock.now_ns())
    var retaken = claim_by(other, a, "server-2")
    expect_eq(len(retaken), 1, name, "a lapsed claim was not handed out again")
    expect_opt_eq[String](
        retaken[0].claimed_by,
        Optional[String]("server-2"),
        name,
        "the server that handed it out again",
    )
    expect_opt_eq[StoreTime](
        retaken[0].claim_until,
        Optional[StoreTime](now.saturating_add(LEASE_NS)),
        name,
        "the new hold",
    )
    check(queue(rig, "host-a") == retaken, name, "the stored message")
    expect_eq(len(claim_all(rig)), 0, name, "the new hold is not kept")


def a_message_whose_claim_lapses_is_handed_out_again_by_the_store_clock[
    B: Backend
](backend: B) raises:
    """A message a server claimed and never acknowledged (it died) is not
    handed out again while the store's clock reads at or before its
    `claim_until`, and is handed out to another server once the clock passes
    it, with that server's name and a new hold. Catches a claim that ignores
    the hold, one that never lets it lapse, and a lapse judged on another
    clock."""
    var name = String(
        "a_message_whose_claim_lapses_is_handed_out_again_by_the_store_clock"
    )
    try:
        _lapses(backend, name)
    except e:
        raise named(name, String(e))


def _zero_ack[
    B: Backend
](
    rig: Rig[B],
    on: HostId,
    acks: List[Tuple[AllocationId, DispatchKind]],
    name: String,
    what: String,
) raises:
    """Asserts that acknowledging `acks` on `on` deletes nothing."""
    expect_eq(ack(rig, on, acks), 0, name, what)


def _acknowledgement[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var made = placed_on(rig, "ack-a", "host-a")
    var one = made[1]
    made = placed_on(rig, "ack-b", "host-a")
    var two = made[1]
    expect_eq(len(claim_all(rig)), 2, name, "both messages are handed out")
    var commits = rig.store[].commit_stats().txns
    expect_eq(
        ack(rig, a, acks_of_two(start(one), start(one))),
        1,
        name,
        "an acknowledgement named twice deletes the message once",
    )
    expect_eq(
        rig.store[].commit_stats().txns,
        commits + 1,
        name,
        "one commit",
    )
    expect_ids(
        allocations(queue(rig, "host-a")),
        only(two),
        name,
        "the message left",
    )

    made = placed_on(rig, "ack-c", "host-a")
    var three = made[1]
    var before = rig.snapshot()
    var unknown = unknown_allocation()
    _zero_ack(rig, a, acks_of(start(one)), name, "a start already acknowledged")
    _zero_ack(rig, a, acks_of(start(unknown)), name, "an unknown allocation")
    _zero_ack(rig, a, acks_of(start(three)), name, "a message never handed out")
    _zero_ack(
        rig,
        a,
        acks_of(Tuple[AllocationId, DispatchKind](two, DispatchKind.Stop)),
        name,
        "a stop that was never queued",
    )
    _zero_ack(rig, host("host-b"), acks_of(start(two)), name, "another host")
    _zero_ack(rig, a, acks_none(), name, "nothing")
    check(rig.snapshot() == before, name, "an ack of nothing wrote")
    expect_eq(
        ack(rig, a, acks_of_two(start(two), start(three))),
        1,
        name,
        "an acknowledgement of a message handed out and one never handed out",
    )
    expect_ids(
        allocations(queue(rig, "host-a")),
        only(three),
        name,
        "the message never handed out is kept",
    )

    var fourth = placed_on(rig, "ack-d", "host-a")
    var id = fourth[0].copy()
    var four = fourth[1]
    _ = claim_all(rig)
    try:
        _ = rig.jobs.request_cancel(id)
    except e:
        raise Error("asks for the cancel: " + String(e))
    var stop = Tuple[AllocationId, DispatchKind](four, DispatchKind.Stop)
    expect_eq(
        ack(rig, a, acks_of_two(start(four), stop)),
        0,
        name,
        "a stop not yet sent",
    )
    expect_messages(
        messages_of(rig, id),
        messages(DispatchKind.Stop, False),
        name,
        "the stop is kept",
    )
    expect_eq(len(claim_all(rig)), 1, name, "the stop is handed out")
    expect_eq(
        ack(rig, a, acks_of(start(four))),
        0,
        name,
        "the start's ack deleted a stop handed out since",
    )
    expect_eq(ack(rig, a, acks_of(stop)), 1, name, "the stop's own ack")
    expect_messages(messages_of(rig, id), no_messages(), name, "the queue of the job")


def an_ack_deletes_only_what_was_handed_out_and_a_repeat_changes_nothing[
    B: Backend
](backend: B) raises:
    """An acknowledgement deletes the named messages (allocation and kind) that
    were handed out, in one commit: a second acknowledgement, one of an unknown
    allocation, one on another host and an empty one change nothing and write
    nothing; a message never handed out is kept, and so is a stop queued after
    its start was handed out, whether or not a server has handed the stop out,
    when the agent acknowledges that start. Catches an acknowledgement that
    deletes what the agent never saw, and one that is not idempotent."""
    var name = String(
        "an_ack_deletes_only_what_was_handed_out_and_a_repeat_changes_nothing"
    )
    try:
        _acknowledgement(backend, name)
    except e:
        raise named(name, String(e))


def _placed_with[
    B: Backend
](
    rig: Rig[B], id: JobId, on: String, given: Placement
) raises -> Tuple[JobRecord, AllocationRecord]:
    """`place_with` of `id` on `on` with a share and `given`."""
    try:
        return rig.jobs.place_with(id, host(on), share(), given.copy())
    except e:
        raise Error("placed: " + String(e))


def _placed_claimed[
    B: Backend
](
    rig: Rig[B],
    id: JobId,
    on: String,
    booked: Booked,
    given: Placement,
    room: Optional[Capacity],
) raises -> Tuple[JobRecord, AllocationRecord]:
    """`place_claimed` of `id` on `on` booking `booked` as `given` says, with
    `room` the host's capacity."""
    try:
        return rig.jobs.place_claimed(id, host(on), booked, given, room)
    except e:
        raise Error("placed: " + String(e))


def _refused_claimed[
    B: Backend
](
    rig: Rig[B],
    id: JobId,
    on: String,
    given: Placement,
    room: Optional[Capacity],
) -> Optional[JobStoreError]:
    """The refusal of `place_claimed` of `id` on `on` with a share, if it was
    refused."""
    try:
        _ = rig.jobs.place_claimed(id, host(on), share(), given, room)
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def _refused_plain[B: Backend](rig: Rig[B], id: JobId, on: String) -> Optional[JobStoreError]:
    """The refusal of `place` of `id` on `on` with a share, if it was
    refused."""
    try:
        _ = rig.jobs.place(id, host(on), share())
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def _expect_start_of(
    message: DispatchMessage,
    job: JobRecord,
    allocation: AllocationRecord,
    name: String,
) raises:
    """Asserts that `message` is the start of `allocation` queued at the time
    `job` was placed, and carries the start body of the placement: the body it
    was given with the placement's own job id, allocation id and time."""
    check(job.placed_at is not None, name, "placed")
    var at = job.placed_at.value()
    check(
        message.job == job.id and message.queued_at == at,
        name,
        "the message names another job or time",
    )
    var body = start_body(job.id.as_str(), String(allocation.allocation_id))
    body.vm_outputs = List[String]()
    body.placed_at_ms = Optional[UInt64](at.ns // 1_000_000)
    check(
        message.start is not None
        and job_start_spec_eq(message.start.value(), body),
        name,
        "the start body",
    )


def _queues_its_start[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var made = placed_on(rig, "q-plain", "host-a")
    var id = made[0].copy()
    var allocation = made[1]
    var job = job_of(rig, id)
    var queued = queue(rig, "host-a")
    check(job.placed_at is not None, name, "placed")
    var expected = DispatchMessage(
        kind=DispatchKind.Start,
        job=id.copy(),
        allocation_id=allocation,
        host=host("host-a"),
        queued_at=job.placed_at.value(),
        start=Optional[JobStartSpec](),
        claimed_by=Optional[String](),
        claim_until=Optional[StoreTime](),
        carried=Carried(),
    )
    check(
        len(queued) == 1 and queued[0] == expected,
        name,
        "the start queued by a placement",
    )

    var given = Placement()
    given.start = Optional[JobStartSpec](start_body("someone-else", "not-this-one"))
    var with_id = rig.queue_portless("q-with")
    var placed_one = _placed_with(rig, with_id, "host-b", given)
    var claimed_id = rig.queue_portless("q-claimed")
    rig.tick()
    var placed_two = _placed_claimed(
        rig, claimed_id, "host-b", share(), given, Optional[Capacity]()
    )
    var on_b = queue(rig, "host-b")
    expect_eq(len(on_b), 2, name, "the starts of host-b")
    _expect_start_of(on_b[0], placed_one[0], placed_one[1], name)
    _expect_start_of(on_b[1], placed_two[0], placed_two[1], name)

    var whole = rig.queue_spec("q-whole", whole_host_spec())
    _ = _placed_claimed(
        rig, whole, "host-c", Booked.whole_host(), given, Optional[Capacity]()
    )
    expect_eq(
        len(queue(rig, "host-c")),
        0,
        name,
        "a whole-host placement queued a start",
    )

    var fits = rig.queue("q-fits")
    var full = rig.queue("q-full")
    var room = Optional[Capacity](one_share())
    _ = _placed_claimed(rig, fits, "host-d", share(), given, room)
    expect_refusal_kind(
        _refused_claimed(rig, full, "host-d", given, room),
        JobStoreError.HOST_FULL,
        name,
        "a placement with no room",
    )
    var on_d = queue(rig, "host-d")
    check(
        len(on_d) == 1 and on_d[0].job == fits,
        name,
        "a placement with no room queued a start",
    )

    var e = host("host-e")
    try:
        _ = rig.jobs.cordon_host(e, secs(600), Asker.Unnamed())
    except err:
        raise Error("cordons: " + String(err))
    var fenced = rig.queue("q-fenced")
    expect_refusal_kind(
        _refused_claimed(rig, fenced, "host-e", given, Optional[Capacity]()),
        JobStoreError.HOST_CORDONED,
        name,
        "a claimed placement on a cordoned host",
    )
    expect_refusal_kind(
        _refused_plain(rig, fenced, "host-e"),
        JobStoreError.STALE,
        name,
        "a placement on a cordoned host",
    )
    expect_eq(
        len(queue(rig, "host-e")),
        0,
        name,
        "a cordoned host was queued a start",
    )

    var raced = rig.queue("q-raced")
    rig.store[].before_next(Hook.place_claimed(raced, host("host-f"), share()))
    expect_refusal_kind(
        _refused_claimed(rig, raced, "host-g", given, Optional[Capacity]()),
        JobStoreError.UNEXPECTED_STATE,
        name,
        "the loser of a race",
    )
    expect_eq(
        len(queue(rig, "host-g")),
        0,
        name,
        "the loser of a race queued a start",
    )
    expect_eq(len(queue(rig, "host-f")), 1, name, "the winner's start")


def every_placement_that_books_a_host_queues_its_start_and_a_refused_one_none[
    B: Backend
](backend: B) raises:
    """Every placement that books a host for a job that starts on its placement
    queues one start in its own commit: for its job and allocation, at the
    placement's time, carrying the start body it was given with the
    placement's own job id, allocation id and time; a whole-host placement
    queues none. A placement that commits nothing (no room, a cordon, a job
    another server placed first) queues nothing. Catches a start written
    outside the placement's transaction, one a refused placement leaves, and a
    body that names another placement."""
    var name = String(
        "every_placement_that_books_a_host_queues_its_start_and_a_refused_one_none"
    )
    try:
        _queues_its_start(backend, name)
    except e:
        raise named(name, String(e))


def _move[
    B: Backend
](rig: Rig[B], id: JobId, expected: JobState, next: JobState, what: String) raises:
    """Moves the job `id` from `expected` to `next`; raises `what` and the
    refusal otherwise."""
    try:
        _ = rig.jobs.transition(id, expected, next)
    except e:
        raise Error(what + ": " + String(e))


def _whole_host_start[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var placed = placed_whole(rig, "w-start")
    var id = placed[0].copy()
    var allocation = placed[2].copy()
    expect_messages(
        messages_of(rig, id),
        no_messages(),
        name,
        "queued before its host is ready",
    )
    rig.tick()
    var commits = rig.store[].commit_stats().txns
    var at = StoreTime(rig.clock.now_ns())
    _move(rig, id, JobState.Placed, JobState.Starting, "starts")
    expect_eq(
        rig.store[].commit_stats().txns,
        commits + 1,
        name,
        "one commit",
    )
    var queued = queue(rig, "host-a")
    expect_eq(len(queued), 1, name, "the starts of host-a")
    check(
        queued[0].allocation_id == allocation.allocation_id,
        name,
        "the start is of another allocation",
    )
    expect_eq(queued[0].queued_at, at, name, "queued at the move")
    _move(rig, id, JobState.Starting, JobState.Running, "runs")
    expect_messages(
        messages_of(rig, id),
        messages(DispatchKind.Start, False),
        name,
        "the start after the move to running",
    )

    var shared = rig.running("w-share")
    expect_messages(
        messages_of(rig, shared),
        messages(DispatchKind.Start, False),
        name,
        "a job of a share",
    )


def a_whole_host_job_queues_its_start_when_it_moves_to_starting[
    B: Backend
](backend: B) raises:
    """A whole-host job's start is queued by the move from placed to starting,
    in that commit, once: none at its placement, one after the move, still one
    after the move to running; a job of a share is not queued a second start by
    its moves. Catches a whole-host start sent before its host is ready, and
    one never sent."""
    var name = String("a_whole_host_job_queues_its_start_when_it_moves_to_starting")
    try:
        _whole_host_start(backend, name)
    except e:
        raise named(name, String(e))
