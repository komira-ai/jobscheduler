# =============================================================================
# placement_b.mojo: the requeue after a failed whole-host prepare, the
# allocation ids a placement draws, what a host's allocations book, and the
# host ports a placement books.
#
# The port of the last four checks of crates/js-jobs/src/suite/placement.rs:
# `a_requeued_job_gets_a_new_allocation`,
# `a_repeated_allocation_id_is_drawn_again`,
# `booked_on_sums_the_live_allocations_of_a_host` and
# `placement_books_the_jobs_host_ports`. The first four checks of the file are
# in placement_a.mojo and the calls they share in placement_support.mojo.
#
# Differences from the Rust code:
# - A `[0x11; 16]` id is `_bits(0x11)`, a `List[UInt8]`; `ScriptedIds(first,
#   rest)` takes the ids after the first as a list.
# - An answer that Rust compares as a whole `Result` is compared as the error
#   that was raised (`Optional[JobStoreError]`), or as the value the call
#   answered.
# - `HostBooking` and the records are compared with `==` where the message
#   does not print them.
# =============================================================================

from js_state_conformance import Backend
from js_types import JobId

from js_jobs._eq import _opt_eq
from js_jobs.codec.fixtures import LATER_FORMAT, set_field
from js_jobs.codec.tags import ALLOC_STEP
from js_jobs.error import JobStoreError
from js_jobs.ids import AllocationId, ScriptedIds
from js_jobs.record import Booked, DeclaredPort, HostBooking
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.result import JobEnd
from js_jobs.states import AllocationStep, EndReason, JobState
from js_jobs.store.core import MINT_TRIES
from js_jobs.store.hosts import LiveJob

from .fixtures import cancelled, full_spec, host, share, whole_host_spec
from .harness import rig as open_rig
from .placement_support import (
    allocation_of_id,
    booked_error,
    booked_of,
    end_of,
    free_of,
    place_error,
    place_of,
    requeue_error,
    requeue_of,
)
from .say import check, expect_eq, expect_opt_eq


def _bits(byte: UInt8) -> List[UInt8]:
    """Sixteen bytes of `byte`: the bits of an allocation id."""
    var out = List[UInt8]()
    for _ in range(16):
        out.append(byte)
    return out^


def a_requeued_job_gets_a_new_allocation[B: Backend](backend: B) raises:
    """A failed whole-host prepare frees the allocation with `FailedPrepare` and
    requeues the job; its next placement writes a new booked allocation with a
    new allocation id. A job that is not whole-host, or whose cancel was asked
    for, or that is not placed, is not requeued. Catches a requeue that leaves
    the first allocation booking its host, a second placement that reuses the
    first allocation's id, and a requeue of a job it must refuse or of one whose
    allocation already ended or began to release."""
    var name = String("a_requeued_job_gets_a_new_allocation")
    var rig = open_rig(backend)
    var id = rig.queue_spec("w", whole_host_spec())
    var made = place_of(rig.jobs, id, host("host-a"), Booked.whole_host())
    var first = made[1].copy()
    rig.tick()
    var requeued: Tuple[JobRecord, AllocationRecord]
    try:
        requeued = rig.jobs.requeue_failed_prepare(id)
    except e:
        raise Error(name + ": a failed prepare requeues: " + String(e))
    var job = requeued[0].copy()
    var freed = requeued[1].copy()
    check(
        job.state == JobState.Queued
        and job.host is None
        and job.placed_at is None,
        name,
        "the requeued job is not queued and unplaced",
    )
    check(
        freed.step == AllocationStep.Freed
        and _opt_eq(freed.end_reason, Optional[EndReason](EndReason.FailedPrepare))
        and freed.allocation_id == first.allocation_id,
        name,
        "the first allocation was not freed by the prepare",
    )
    check(
        freed.freed_at is not None
        and freed.freed_at.value() > first.created_at,
        name,
        "the free has no time after the placement",
    )
    var stored: Optional[JobRecord]
    try:
        stored = rig.jobs.get_job(id)
    except e:
        raise Error("reads: " + String(e))
    check(
        _opt_eq(stored, Optional[JobRecord](job.copy())),
        name,
        "the requeue is not what the store holds",
    )
    check(
        booked_of(rig.jobs, host("host-a")) == HostBooking.default(),
        name,
        "the freed allocation still books its host",
    )

    rig.tick()
    var again: Tuple[JobRecord, AllocationRecord]
    try:
        again = rig.jobs.place(id, host("host-b"), Booked.whole_host())
    except e:
        raise Error(
            name + ": a requeued job is placed again: " + String(e)
        )
    var placed = again[0].copy()
    var second = again[1].copy()
    check(
        second.allocation_id != first.allocation_id,
        name,
        "the new allocation reused the old id",
    )
    check(
        placed.state == JobState.Placed
        and second.step == AllocationStep.Booked
        and second.host == host("host-b"),
        name,
        "the second placement is not booked",
    )
    check(
        _opt_eq(allocation_of_id(rig.jobs, id), Optional[AllocationRecord](second.copy())),
        name,
        "the new allocation is not the stored one",
    )

    var not_whole = rig.placed("w-share")
    var cancelling = rig.queue_spec("w-cancel", whole_host_spec())
    _ = place_of(rig.jobs, cancelling, host("host-c"), Booked.whole_host())
    try:
        _ = rig.jobs.request_cancel(cancelling)
    except e:
        raise Error("an intent: " + String(e))
    var before = rig.snapshot()
    var refusals = List[JobId]()
    refusals.append(not_whole.copy())
    refusals.append(cancelling.copy())
    for i in range(len(refusals)):
        expect_opt_eq(
            requeue_error(rig.jobs, refusals[i]),
            Optional[JobStoreError](
                JobStoreError.illegal_transition(
                    refusals[i].copy(), JobState.Placed, JobState.Queued
                )
            ),
            name,
            refusals[i].as_str() + " was requeued",
        )
    expect_eq(rig.snapshot(), before, name, "a refused requeue wrote")
    var queued = rig.queue_spec("w-queued", whole_host_spec())
    expect_opt_eq(
        requeue_error(rig.jobs, queued),
        Optional[JobStoreError](
            JobStoreError.unexpected_state(
                queued.copy(), JobState.Placed, JobState.Queued
            )
        ),
        name,
        "a queued job was requeued",
    )

    # A placed whole-host job whose allocation already ended (the host read
    # absent) or began to release: a requeue would overwrite how it ended.
    var absent = rig.queue_spec("w-absent", whole_host_spec())
    _ = place_of(rig.jobs, absent, host("host-d"), Booked.whole_host())
    _ = free_of(rig.jobs, absent, EndReason.HostAbsent)
    var releasing = rig.queue_spec("w-releasing", whole_host_spec())
    _ = place_of(rig.jobs, releasing, host("host-e"), Booked.whole_host())
    var row = rig.raw("alloc/w-releasing")
    if row is None:
        raise Error("an allocation")
    var releasing_step = List[UInt8]()
    releasing_step.append(1)
    var released = set_field(row.value().value, ALLOC_STEP, releasing_step)
    if released is None:
        raise Error("the row parses")
    rig.put_raw("alloc/w-releasing", released.take())
    before = rig.snapshot()
    for which in range(2):
        var held = absent.copy()
        var step = AllocationStep.Freed
        if which == 1:
            held = releasing.copy()
            step = AllocationStep.Releasing
        expect_opt_eq(
            requeue_error(rig.jobs, held),
            Optional[JobStoreError](
                JobStoreError.allocation_not_booked(held.copy(), step)
            ),
            name,
            "a job whose allocation is "
            + String(step)
            + " was requeued",
        )
    expect_eq(rig.snapshot(), before, name, "a refused requeue wrote")
    var absent_allocation = allocation_of_id(rig.jobs, absent)
    check(
        absent_allocation is not None
        and _opt_eq(
            absent_allocation.value().end_reason,
            Optional[EndReason](EndReason.HostAbsent),
        ),
        name,
        "the first end of the allocation did not stand",
    )

    var lost_row = rig.queue_spec("w-no-row", whole_host_spec())
    _ = place_of(rig.jobs, lost_row, host("host-f"), Booked.whole_host())
    rig.delete_raw("alloc/w-no-row")
    expect_opt_eq(
        requeue_error(rig.jobs, lost_row),
        Optional[JobStoreError](JobStoreError.no_allocation(lost_row.copy())),
        name,
        "a job with no allocation row was requeued",
    )


def a_repeated_allocation_id_is_drawn_again[B: Backend](backend: B) raises:
    """A source that repeats the freed allocation's id is drawn again, so a
    placement after a requeue never reuses the id the agent's fence knows the
    old placement by; a source that only repeats it is given up on, writing
    nothing. Catches a placement that takes the earlier allocation id again, and
    a source that is drawn without end or whose give-up writes."""
    var name = String("a_repeated_allocation_id_is_drawn_again")
    var rig = open_rig(backend)
    var first = _bits(0x11)
    var other = _bits(0x22)
    var rest = List[List[UInt8]]()
    rest.append(first.copy())
    rest.append(other.copy())
    var jobs = rig.minting(ScriptedIds(first.copy(), rest^))
    var id = rig.queue_spec("rep", whole_host_spec())
    var made = place_of(jobs, id, host("host-a"), Booked.whole_host())
    check(
        made[1].allocation_id == AllocationId.from_bits(first),
        name,
        "the first placement did not take the first id",
    )
    _ = requeue_of(jobs, id)
    var again: Tuple[JobRecord, AllocationRecord]
    try:
        again = jobs.place(id, host("host-a"), Booked.whole_host())
    except e:
        raise Error(name + ": placed again: " + String(e))
    check(
        again[1].allocation_id == AllocationId.from_bits(other),
        name,
        "the placement after a requeue reused the earlier allocation id",
    )

    var stuck = rig.minting(ScriptedIds(first.copy(), List[List[UInt8]]()))
    id = rig.queue_spec("rep-stuck", whole_host_spec())
    _ = place_of(stuck, id, host("host-a"), Booked.whole_host())
    _ = requeue_of(stuck, id)
    var before = rig.snapshot()
    expect_opt_eq(
        place_error(stuck, id, host("host-a"), Booked.whole_host()),
        Optional[JobStoreError](JobStoreError.id_space_exhausted(MINT_TRIES)),
        name,
        "a source of only the earlier id was not given up on",
    )
    expect_eq(rig.snapshot(), before, name, "giving up wrote")


def booked_on_sums_the_live_allocations_of_a_host[B: Backend](backend: B) raises:
    """What a host's live allocations book: shares and the whole host summed,
    releasing ones counted, freed ones and other hosts' left out; a sum that
    overflows, and an allocation row this build cannot read, are errors rather
    than a smaller number. Catches a sum that leaves out a releasing allocation,
    counts a freed one or another host's, wraps on overflow, or skips a row it
    cannot read."""
    var name = String("booked_on_sums_the_live_allocations_of_a_host")
    var rig = open_rig(backend)
    _ = rig.placed("h-one")
    _ = rig.placed("h-two")
    var whole = rig.queue_spec("h-whole", whole_host_spec())
    _ = place_of(rig.jobs, whole, host("host-a"), Booked.whole_host())
    var elsewhere = rig.queue("h-elsewhere")
    _ = place_of(rig.jobs, elsewhere, host("host-b"), share())
    var freed = rig.placed("h-freed")
    end_of(rig.jobs, freed, cancelled())
    _ = free_of(rig.jobs, freed, EndReason.Cancelled)
    var releasing = rig.placed("h-releasing")
    end_of(rig.jobs, releasing, JobEnd.lost())

    var want = HostBooking(
        cpu_millis=3 * 2000,
        memory_bytes=UInt64(3) << 30,
        disk_bytes=UInt64(3) << 32,
        accelerators=3,
        open_files=0,
        whole_host=True,
        allocations=4,
    )
    check(
        booked_of(rig.jobs, host("host-a")) == want,
        name,
        "the sum of host-a is wrong",
    )
    check(
        booked_of(rig.jobs, host("host-z")) == HostBooking.default(),
        name,
        "a host with no allocation books",
    )

    var huge = Booked.shape(UInt64.MAX, 0, 0, 0, 0)
    for text in ["h-huge-1", "h-huge-2"]:
        var id = rig.queue(String(text))
        _ = place_of(rig.jobs, id, host("host-d"), huge)
    expect_opt_eq(
        booked_error(rig.jobs, host("host-d")),
        Optional[JobStoreError](JobStoreError.booking_overflow(host("host-d"))),
        name,
        "an overflowing sum was answered",
    )

    var newer = List[UInt8]()
    newer.append(LATER_FORMAT)
    rig.put_raw("alloc/h-newer", newer^)
    expect_opt_eq(
        booked_error(rig.jobs, host("host-a")),
        Optional[JobStoreError](
            JobStoreError.unknown_row(String("alloc/h-newer"))
        ),
        name,
        "a row it cannot read was taken as none",
    )


def _ports(*values: UInt16) -> List[UInt16]:
    """The host ports `values`, in the order given."""
    var out = List[UInt16]()
    for value in values:
        out.append(value)
    return out^


def placement_books_the_jobs_host_ports[B: Backend](backend: B) raises:
    """Placement books the host ports the job declares, sorted and each once,
    on the allocation it returns and the one the store reads back; a job that
    declares none books none, and a freed allocation is no longer live. Catches
    ports that are left off the allocation, kept in declaration order or with a
    repeat, or still live after the free."""
    var name = String("placement_books_the_jobs_host_ports")
    var rig = open_rig(backend)
    var ported_spec = full_spec()
    ported_spec.ports = List[DeclaredPort]()
    ported_spec.ports.append(DeclaredPort(host=8080, container=9000))
    ported_spec.ports.append(DeclaredPort(host=80, container=9000))
    ported_spec.ports.append(DeclaredPort(host=8080, container=9000))
    var ported = rig.queue_spec("p-a-ported", ported_spec)
    var portless_spec = full_spec()
    portless_spec.ports = List[DeclaredPort]()
    var portless = rig.queue_spec("p-b-portless", portless_spec)
    var made = place_of(rig.jobs, ported, host("host-a"), share())
    var placed = made[1].copy()
    _ = place_of(rig.jobs, portless, host("host-a"), share())
    check(
        placed.host_ports == _ports(80, 8080),
        name,
        "the returned allocation",
    )
    check(
        _opt_eq(
            allocation_of_id(rig.jobs, ported),
            Optional[AllocationRecord](placed.copy()),
        ),
        name,
        "the stored allocation",
    )
    var live: List[AllocationRecord]
    try:
        live = rig.jobs.live_allocations()
    except e:
        raise Error("reads: " + String(e))
    check(
        len(live) == 2
        and live[0].job == ported
        and live[0].host_ports == _ports(80, 8080)
        and live[1].job == portless
        and len(live[1].host_ports) == 0,
        name,
        "the live allocations",
    )
    var on_host: List[LiveJob]
    try:
        on_host = rig.jobs.live_on(host("host-a"))
    except e:
        raise Error("reads: " + String(e))
    check(
        len(on_host) == 2
        and on_host[0].allocation.host_ports == _ports(80, 8080)
        and len(on_host[1].allocation.host_ports) == 0,
        name,
        "live on the host",
    )

    end_of(rig.jobs, ported, cancelled())
    _ = free_of(rig.jobs, ported, EndReason.Cancelled)
    try:
        live = rig.jobs.live_allocations()
    except e:
        raise Error("reads: " + String(e))
    check(
        len(live) == 1 and live[0].job == portless,
        name,
        "after the free",
    )
