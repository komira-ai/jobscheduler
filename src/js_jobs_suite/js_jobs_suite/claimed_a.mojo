# =============================================================================
# claimed_a.mojo: the first checks of placements decided on the rows their own
# transaction has locked (`JobStore.place_claimed`), and the helpers the checks
# of claimed_b.mojo share.
#
# The port of the first half of crates/js-jobs/src/suite/claimed.rs: the checks
# `a_claimed_placement_books_only_what_the_host_has_room_for`,
# `a_claimed_placement_refuses_a_host_placed_on_since_its_picture`,
# `a_whole_host_and_a_share_exclude_each_other_in_the_placement` and
# `a_job_another_writer_placed_is_not_placed_again`, with `two_shares`. The
# other checks of the file are in claimed_b.mojo.
#
# Differences from the Rust code:
# - A check takes its back end by value, as `def <check>[B: Backend](backend:
#   B) raises`; an assertion failure raises an `Error` whose text starts with
#   the check's name (say.mojo).
# - A `Result` of a store call is an `Optional[JobStoreError]` (nothing when the
#   call succeeded); `_expect_refused` is `assert_eq!(result, Err(..), msg)`.
# - The closure of `rig.store.before_next` that makes the other writer place
#   the job is the hook `Hook.place_claimed` (HOOKS.md, claimed.rs:244); the
#   other writer's placement runs on the inner store when the hook runs.
# - `Placement { seen: Some(..), ..Placement::default() }` is `_picture`; the
#   `Debug` text of a capacity in a message is written by `_debug_room`.
# - Assertions that Rust makes without a message get one that starts with the
#   check's name.
# =============================================================================

from js_jobs.error import JobStoreError
from js_jobs.ids import AllocationId, IdSource
from js_jobs.record import Booked, Capacity, HostBooking
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.states import EndReason, JobState
from js_jobs.store.job_store import JobStore
from js_jobs.store.whole import Placement
from js_jobs._ordered import OrderedSet
from js_state import Store
from js_state_conformance import Backend
from js_types import HostId, JobId

from .common_attempts import job_of
from .fixtures import cancelled, host, share
from .harness import rig
from .hooks import Hook
from .say import check, expect_eq, expect_opt_eq


def _two_shares() -> Capacity:
    """A host that holds two `share`s and no more."""
    return Capacity(
        cpu_millis=4000,
        memory_bytes=UInt64(2) << 30,
        disk_bytes=UInt64(2) << 32,
        accelerators=2,
        open_files=None,
    )


def _some(capacity: Capacity) -> Optional[Capacity]:
    """`Some(&capacity)`."""
    return Optional[Capacity](capacity.copy())


def _no_room() -> Optional[Capacity]:
    """`None`: a placement given no capacity."""
    return Optional[Capacity]()


def _debug_room(room: Optional[Capacity]) -> String:
    """`room` as Rust's `{:?}` writes an `Option<&Capacity>`."""
    if room is None:
        return String("None")
    ref c = room.value()
    var open = String("None")
    if c.open_files is not None:
        open = "Some(" + String(c.open_files.value()) + ")"
    return (
        "Some(Capacity { cpu_millis: "
        + String(c.cpu_millis)
        + ", memory_bytes: "
        + String(c.memory_bytes)
        + ", disk_bytes: "
        + String(c.disk_bytes)
        + ", accelerators: "
        + String(c.accelerators)
        + ", open_files: "
        + open
        + " })"
    )


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _picture(var seen: OrderedSet[AllocationId]) -> Placement:
    """The default placement given the picture `seen`."""
    var placement = Placement()
    placement.seen = Optional[OrderedSet[AllocationId]](seen^)
    return placement^


def _refused[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    id: JobId,
    at: HostId,
    booked: Booked,
    placement: Placement,
    room: Optional[Capacity],
) -> Optional[JobStoreError]:
    """What `jobs.place_claimed(..).map(drop)` answered: the error, or nothing
    when it placed the job."""
    try:
        _ = jobs.place_claimed(id, at, booked, placement, room)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def _expect_refused(
    got: Optional[JobStoreError],
    want: JobStoreError,
    name: String,
    what: String,
) raises:
    """`assert_eq!(got, Err(want), "{name}: {what}")`."""
    if got is None:
        raise Error(
            name
            + ": "
            + what
            + " (left: Ok(()), right: Err("
            + String(want)
            + "))"
        )
    if not (got.value() == want):
        raise Error(
            name
            + ": "
            + what
            + " (left: Err("
            + String(got.value())
            + "), right: Err("
            + String(want)
            + "))"
        )


def _placed[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    id: JobId,
    at: HostId,
    booked: Booked,
    placement: Placement,
    room: Optional[Capacity],
    what: String,
) raises -> Tuple[JobRecord, AllocationRecord]:
    """`jobs.place_claimed(..).expect(what)`."""
    try:
        return jobs.place_claimed(id, at, booked, placement, room)
    except e:
        raise Error(what + ": " + String(e))


def _end_and_free[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId, what: String) raises:
    """Ends the job `id` as cancelled and frees its allocation
    (`end_and_free(.., cancelled(), EndReason::Cancelled).expect(what)`)."""
    try:
        _ = jobs.end_and_free(id, cancelled(), EndReason.Cancelled)
    except e:
        raise Error(what + ": " + String(e))


def _booked_on[
    S: Store, I: IdSource
](jobs: JobStore[S, I], at: HostId) raises -> HostBooking:
    """What the live allocations on `at` book (`booked_on(..).expect("sums")`)."""
    try:
        return jobs.booked_on(at)
    except e:
        raise Error("sums: " + String(e))


def a_claimed_placement_books_only_what_the_host_has_room_for[
    B: Backend
](backend: B) raises:
    """Placements on one host from two writers, each decided on what the host
    holds when it commits: two shares fit and book (the second beside one the
    other writer made), the third is `HostFull` and its job stays queued with
    nothing written, another host and a placement given no capacity are not
    held to this one, and a free gives the room back. Catches a placement that
    books past the capacity on a stale picture, a refusal that still moves the
    job, and room that a free does not give back."""
    var name = String(
        "a_claimed_placement_books_only_what_the_host_has_room_for"
    )
    var rg = rig(backend)
    var capacity = _two_shares()
    var room = _some(capacity)
    var a = host("host-a")
    var first = rg.queue("c-first")
    var second = rg.queue_portless("c-second")
    var third = rg.queue_portless("c-third")
    var plain = Placement()

    _ = _placed(
        rg.other(), first, a, share(), plain, room, "the first share fits"
    )
    _ = _placed(
        rg.jobs,
        second,
        a,
        share(),
        plain,
        room,
        "the second share fits beside the first, which another writer made",
    )
    var before = rg.snapshot()
    var refused = _refused(rg.other(), third, a, share(), plain, room)
    _expect_refused(
        refused,
        JobStoreError.host_full(third, a),
        name,
        "a third share was booked on a host with room for two",
    )
    check(
        rg.snapshot().rows == before.rows,
        name,
        "a refused placement wrote",
    )
    var queued = job_of(rg, third)
    expect_eq(
        queued.state,
        JobState.Queued,
        name,
        "the job that was refused left the queue",
    )
    var booked = _booked_on(rg.jobs, a)
    check(
        booked.allocations == 2 and booked.cpu_millis == 4000,
        name,
        "the host books more than its two shares (allocations: "
        + String(booked.allocations)
        + ", cpu_millis: "
        + String(booked.cpu_millis)
        + ")",
    )

    _ = _placed(
        rg.jobs,
        third,
        host("host-b"),
        share(),
        plain,
        room,
        "another host has room",
    )
    var fourth = rg.queue_portless("c-fourth")
    _ = _placed(
        rg.jobs,
        fourth,
        a,
        share(),
        plain,
        _no_room(),
        "a placement given no capacity is not held to one",
    )

    var fifth = rg.queue("c-fifth")
    _end_and_free(rg.jobs, first, "the first job's allocation is freed")
    var still = _refused(rg.jobs, fifth, a, share(), plain, room)
    _expect_refused(
        still,
        JobStoreError.host_full(fifth, a),
        name,
        (
            "the room of a freed share was not counted (the fourth, made with"
            " no capacity, holds it)"
        ),
    )
    _end_and_free(rg.jobs, fourth, "the fourth job's allocation is freed")
    _ = _placed(
        rg.jobs,
        fifth,
        a,
        share(),
        plain,
        room,
        "the room two frees gave back is booked",
    )


def a_claimed_placement_refuses_a_host_placed_on_since_its_picture[
    B: Backend
](backend: B) raises:
    """A placement given the picture its caller decided on (`Placement.seen`)
    books the host only while every live allocation of the host is one the
    picture names: an empty host with an empty picture books, another writer's
    placement whose picture names the host's one allocation books beside it, a
    placement whose picture missed that second allocation is `HostMoved` with a
    capacity that has room for it and with none, with its job left queued and
    nothing written, and once that allocation is freed the same picture books.
    Catches a picture the store does not check, one checked only beside a
    capacity, and a freed allocation counted against it."""
    var name = String(
        "a_claimed_placement_refuses_a_host_placed_on_since_its_picture"
    )
    var rg = rig(backend)
    var capacity = Capacity(
        cpu_millis=6000,
        memory_bytes=UInt64(3) << 30,
        disk_bytes=UInt64(3) << 32,
        accelerators=3,
        open_files=None,
    )
    var a = host("host-a")
    var first = rg.queue_portless("s-first")
    var second = rg.queue_portless("s-second")
    var third = rg.queue_portless("s-third")

    var held = _placed(
        rg.jobs,
        first,
        a,
        share(),
        _picture(OrderedSet[AllocationId]()),
        _no_room(),
        "an empty host is as an empty picture shows it",
    )
    var one = OrderedSet[AllocationId]()
    _ = one.insert(held[1].allocation_id.copy())
    var named = _picture(one^)
    _ = _placed(
        rg.other(),
        second,
        a,
        share(),
        named,
        _some(capacity),
        "a picture that names the host's one allocation books beside it",
    )
    var before = rg.snapshot()
    for i in range(2):
        var room = _some(capacity)
        if i == 1:
            room = _no_room()
        var refused = _refused(rg.jobs, third, a, share(), named, room)
        _expect_refused(
            refused,
            JobStoreError.host_moved(third, a),
            name,
            (
                "a placement decided without the other writer's allocation"
                " booked (capacity "
                + _debug_room(room)
                + ")"
            ),
        )
    check(
        rg.snapshot().rows == before.rows,
        name,
        "a refused placement wrote",
    )
    var queued = job_of(rg, third)
    expect_eq(
        queued.state,
        JobState.Queued,
        name,
        "the job that was refused left the queue",
    )

    _end_and_free(rg.jobs, second, "the second job's allocation is freed")
    _ = _placed(
        rg.jobs,
        third,
        a,
        share(),
        named,
        _some(capacity),
        "an allocation freed since the picture was read is no bar",
    )


def a_whole_host_and_a_share_exclude_each_other_in_the_placement[
    B: Backend
](backend: B) raises:
    """A whole host books only a host nothing is live on, and a share only a
    host no allocation books whole. Catches a whole-host placement beside a
    share, and a share beside a whole host."""
    var name = String(
        "a_whole_host_and_a_share_exclude_each_other_in_the_placement"
    )
    var rg = rig(backend)
    var capacity = _two_shares()
    var room = _some(capacity)
    var a = host("host-a")
    var plain = Placement()
    var shared = rg.queue("w-shared")
    var whole = rg.queue("w-whole")
    var other = rg.queue("w-other")

    _ = _placed(
        rg.jobs,
        shared,
        a,
        share(),
        plain,
        room,
        "a share fits an empty host",
    )
    var beside = _refused(rg.jobs, whole, a, Booked.whole_host(), plain, room)
    _expect_refused(
        beside,
        JobStoreError.host_full(whole, a),
        name,
        "a whole host was booked beside a share",
    )
    _end_and_free(rg.jobs, shared, "freed")
    _ = _placed(
        rg.jobs,
        whole,
        a,
        Booked.whole_host(),
        plain,
        room,
        "a whole host books an empty host",
    )
    var under = _refused(rg.jobs, other, a, share(), plain, room)
    _expect_refused(
        under,
        JobStoreError.host_full(other, a),
        name,
        "a share was booked on a host a job books whole",
    )


def a_job_another_writer_placed_is_not_placed_again[
    B: Backend
](backend: B) raises:
    """A job another writer placed between this writer's read and its placement
    is not placed twice: the decision reads the job as the claim finds it, so
    the second writer is told the job is no longer queued, writes nothing, and
    the job stays where the first put it. Catches a job placed on two hosts and
    a second placement that overwrites the first."""
    var name = String("a_job_another_writer_placed_is_not_placed_again")
    var rg = rig(backend)
    var id = rg.queue("r-once")
    var plain = Placement()
    rg.store[].before_next(Hook.place_claimed(id, host("host-a"), share()))
    var lost = _refused(
        rg.jobs, id, host("host-b"), share(), plain, _no_room()
    )
    _expect_refused(
        lost,
        JobStoreError.unexpected_state(id, JobState.Queued, JobState.Placed),
        name,
        "a job placed by one writer was placed again by another",
    )
    var job = job_of(rg, id)
    expect_opt_eq(
        job.host,
        Optional[HostId](host("host-a")),
        name,
        "the first placement did not stand",
    )
    check(
        _booked_on(rg.jobs, host("host-b")).allocations == 0,
        name,
        "the host the loser named holds the job",
    )
