# =============================================================================
# retire.mojo: the operator's retirement of a host's row
# (`JobStore.retire_node`): a lost host's row is deleted, so a pool at its cap
# admits a new id, while a live host's row, and the row of a host that holds or
# is owed work, are kept.
#
# The port of crates/js-jobs/src/suite/retire.rs
# (`retire_node_deletes_a_lost_row_so_a_full_pool_admits_a_new_id`,
# `retire_node_keeps_the_row_of_a_host_that_holds_or_is_owed_work`,
# `retire_node_gives_up_the_unconfirmed_stops_of_ended_jobs` and
# `retire_node_judges_again_a_row_that_moved_or_went_and_deletes_nothing_on_a_failure`).
#
# Differences from the Rust code:
# - A `Duration` is a `UInt64` of nanoseconds (`GRACE_NS`); the clock moves
#   with `advance_ns`.
# - The two second-writer races of the last check are the hooks
#   `Hook.beat_node` (retire.rs:263) and `Hook.forget_node` (retire.rs:282),
#   which open the second writer themselves (HOOKS.md).
# - A `Result` that Rust compares is a `Tried` (retention_support.mojo).
# - The Rust list of hosts and the reasons they are kept for is two lists.
# - A check is generic over the back end only; Rust's `B::Store: 'static`
#   bound has no Mojo counterpart.
# =============================================================================

from js_jobs.codec.host_fields import encode_cordon, encode_taint
from js_jobs.error import JobStoreError
from js_jobs.node import Kept, NodeRow, Retire
from js_jobs.record import HostTaint
from js_jobs.result import JobEnd, Retention
from js_jobs.states import AllocationStep, EndReason, ScaleMark
from js_state import Version
from js_state_conformance import Backend
from js_types import CordonHolder, JobId

from .common_marks import now
from .common_pools import hello_in
from .common_whole import injected
from .fixtures import cancelled, host, secs, share
from .harness import Rig, rig
from .hooks import Hook
from .retention_support import (
    Tried,
    bytes_of,
    ended_job,
    ids_ok,
    place_on,
    try_allocation,
    try_hello_in_pool,
    try_retire,
    try_tick,
)
from .say import check, debug_quoted

# The grace the tests judge a row live by, in nanoseconds.
comptime GRACE_NS: UInt64 = 30_000_000_000


def _hello_of[B: Backend](r: Rig[B], text: String, name: String) raises:
    """Says the hello of `text` on `r`, as a host of `pool-a`."""
    try:
        _ = r.jobs.hello_node(host(text), hello_in("pool-a"))
    except e:
        raise Error(name + ": a hello: " + String(e))


def _has_row[B: Backend](r: Rig[B], text: String, name: String) raises -> Bool:
    """Whether the row of `text` is there."""
    try:
        var row = r.jobs.read_node(host(text))
        return row is not None
    except e:
        raise Error(name + ": reads: " + String(e))


def _answers(got: Tried[Retire], want: Retire) -> Bool:
    """Whether `retire_node` answered exactly `want`."""
    return got.has_value() and got.value.value() == want


def _placed_on[
    B: Backend
](r: Rig[B], job: String, on: String, name: String) raises -> JobId:
    """Records the queued job `job` and places it on the host `on`."""
    var id = r.queue(job)
    place_on(r.jobs, id, host(on), share(), name)
    return id^


def retire_node_deletes_a_lost_row_so_a_full_pool_admits_a_new_id[
    B: Backend
](backend: B) raises:
    """A pool at its cap of one refuses a new id while the row of its one host
    stands; that row is kept while it is heard within the grace (the boundary
    included) and is retired once it is silent past it, and then the pool
    admits the new id; a second retirement of the same host finds no row and
    deletes nothing. Catches a retirement of a live host, a full pool that
    still counts a retired row, and a repeat that fails or writes."""
    var name = String(
        "retire_node_deletes_a_lost_row_so_a_full_pool_admits_a_new_id"
    )
    var r = rig(backend)
    var old = host("node-old")
    var fresh = host("node-new")
    var hello = hello_in("pool-a")
    var first = try_hello_in_pool(r.jobs, old, hello, 1, GRACE_NS)
    check(first.has_value(), name, "below the cap: " + first.show())
    var refused = try_hello_in_pool(r.jobs, fresh, hello, 1, GRACE_NS)
    check(
        refused.failed_with(JobStoreError.pool_full(fresh, String("pool-a"))),
        name,
        "a full pool admitted a new id (got " + refused.show() + ")",
    )

    var row: Optional[NodeRow]
    try:
        row = r.jobs.read_node(old)
    except e:
        raise Error(name + ": reads: " + String(e))
    check(row is not None, name, "a row")
    var heard = row.value().record.heard_at
    var current = now(r)
    r.clock.advance_ns(heard.saturating_add(GRACE_NS).since(current))
    var live = try_retire(r.jobs, old, GRACE_NS)
    check(
        _answers(live, Retire.refused(Kept.Live)),
        name,
        "a row heard exactly the grace ago (got " + live.show() + ")",
    )
    check(_has_row(r, "node-old", name), name, "a live row was deleted")

    r.clock.advance_ns(secs(1))
    var lost = try_retire(r.jobs, old, GRACE_NS)
    check(
        _answers(lost, Retire.retired()),
        name,
        "a lost row that holds nothing (got " + lost.show() + ")",
    )
    check(not _has_row(r, "node-old", name), name, "the row was kept")
    var before = r.snapshot()
    var repeat = try_retire(r.jobs, old, GRACE_NS)
    check(
        _answers(repeat, Retire.absent()),
        name,
        "a repeat (got " + repeat.show() + ")",
    )
    check(r.snapshot() == before, name, "a repeat wrote")
    var admitted = try_hello_in_pool(r.jobs, fresh, hello, 1, GRACE_NS)
    check(
        admitted.has_value() and admitted.value.value().record.epoch == 1,
        name,
        "the new id after the retirement (got " + admitted.show() + ")",
    )


def retire_node_keeps_the_row_of_a_host_that_holds_or_is_owed_work[
    B: Backend
](backend: B) raises:
    """A lost host's row is kept, with the reason, while the host holds a live
    allocation (a job placed there), a `taint/<host>` row, a binding with a
    taint, a cordon or a scale-down mark, and an allocation that holds a job
    and a taint is refused for the job; a host whose only allocation was freed
    is retired. Catches a retirement under a job the host still holds or a
    taint it still owes checks for, one that counts a freed allocation as
    held, and a refusal that names the wrong reason."""
    var name = String(
        "retire_node_keeps_the_row_of_a_host_that_holds_or_is_owed_work"
    )
    var r = rig(backend)
    var texts = List[String]()
    var reasons = List[Kept]()
    texts.append(String("host-alloc"))
    reasons.append(Kept.HoldsJobs)
    texts.append(String("host-both"))
    reasons.append(Kept.HoldsJobs)
    texts.append(String("host-taint"))
    reasons.append(Kept.Tainted)
    texts.append(String("host-binding"))
    reasons.append(Kept.Tainted)
    texts.append(String("host-cordon"))
    reasons.append(Kept.Cordoned)
    texts.append(String("host-mark"))
    reasons.append(Kept.Marked)
    for i in range(len(texts)):
        _hello_of(r, texts[i], name)
    _hello_of(r, "host-freed", name)
    var live = r.queue("rt-live")
    place_on(r.jobs, live, host("host-alloc"), share(), name)
    var both = r.queue("rt-both")
    place_on(r.jobs, both, host("host-both"), share(), name)
    var ended = r.queue("rt-ended")
    place_on(r.jobs, ended, host("host-freed"), share(), name)
    _ = ended_job(r.jobs, ended, cancelled(), name)
    try:
        _ = r.jobs.free(ended, EndReason.Cancelled)
    except e:
        raise Error(name + ": frees: " + String(e))
    var taint_keys = List[String]()
    var taint_jobs = List[JobId]()
    taint_keys.append(String("taint/host-taint"))
    taint_jobs.append(live.copy())
    taint_keys.append(String("taint/host-both"))
    taint_jobs.append(both.copy())
    for i in range(len(taint_keys)):
        var taint: List[UInt8]
        try:
            taint = encode_taint(HostTaint(job=taint_jobs[i].copy()))
        except e:
            raise Error(name + ": encodes: " + String(e))
        r.put_raw(taint_keys[i], taint)
    var binding = bytes_of(String('{"version":1,"taint_reason":"residue"}'))
    r.put_raw("hosts/binding/host-binding", binding)
    var cordon: List[UInt8]
    try:
        cordon = encode_cordon(Optional[CordonHolder]())
    except e:
        raise Error(name + ": encodes: " + String(e))
    r.put_raw("cordon/host-cordon", cordon)
    var marked = False
    try:
        marked = r.jobs.mark_host(
            host("host-mark"), ScaleMark.Draining, Optional[Version]()
        )
    except e:
        raise Error(name + ": marks: " + String(e))
    check(marked, name, "the host was marked")
    r.clock.advance_ns(GRACE_NS + secs(1))

    var before = r.snapshot().rows.copy()
    for i in range(len(texts)):
        var kept = try_retire(r.jobs, host(texts[i]), GRACE_NS)
        check(
            _answers(kept, Retire.refused(reasons[i])),
            name,
            "the answer for " + texts[i] + " (got " + kept.show() + ")",
        )
    check(r.snapshot().rows == before, name, "a refusal wrote")
    var freed = try_retire(r.jobs, host("host-freed"), GRACE_NS)
    check(
        _answers(freed, Retire.retired()),
        name,
        "a host whose allocation was freed (got " + freed.show() + ")",
    )
    check(
        not _has_row(r, "host-freed", name),
        name,
        "the freed host's row",
    )


def retire_node_gives_up_the_unconfirmed_stops_of_ended_jobs[
    B: Backend
](backend: B) raises:
    """A lost host whose only allocations are releasing under jobs that have
    ended (lost to its silence, or ended and since deleted at their retention
    end) is retired, its allocations left releasing for the server to free; one
    releasing under a job that has not ended (a cancel sent whose stop the host
    never confirmed) keeps the row, as does a booked one beside the ended.
    Catches a retirement refused for a stop the host will never confirm, so a
    dead host's row is never retired, and one that drops a host still owed a
    cancel's stop or holding a booked job."""
    var name = String(
        "retire_node_gives_up_the_unconfirmed_stops_of_ended_jobs"
    )
    var r = rig(backend)
    _hello_of(r, "host-lost", name)
    _hello_of(r, "host-cancel", name)
    _hello_of(r, "host-mixed", name)
    var swept = _placed_on(r, "rt-swept", "host-lost", name)
    _ = ended_job(r.jobs, swept, cancelled(), name)
    r.clock.advance_ns(Retention.DEFAULT.window_ns() + secs(1))
    var want = List[JobId]()
    want.append(swept.copy())
    var ticked = try_tick(r.jobs)
    check(
        ids_ok(ticked, want), name, "the sweep (got " + ticked.show() + ")"
    )
    var lost = _placed_on(r, "rt-lost", "host-lost", name)
    _ = ended_job(r.jobs, lost, JobEnd.host_silent(), name)
    var asked = _placed_on(r, "rt-asked", "host-cancel", name)
    try:
        _ = r.jobs.request_cancel(asked)
    except e:
        raise Error(name + ": a cancel: " + String(e))
    try:
        _ = r.jobs.mark_releasing(asked)
    except e:
        raise Error(name + ": releasing: " + String(e))
    var ended = _placed_on(r, "rt-ended", "host-mixed", name)
    _ = ended_job(r.jobs, ended, JobEnd.host_silent(), name)
    _ = _placed_on(r, "rt-booked", "host-mixed", name)
    r.clock.advance_ns(GRACE_NS + secs(1))

    var hosts = List[String]()
    var whys = List[String]()
    hosts.append(String("host-cancel"))
    whys.append(String("a cancel's stop the host owes"))
    hosts.append(String("host-mixed"))
    whys.append(String("a booked job beside an ended one"))
    for i in range(len(hosts)):
        var held = try_retire(r.jobs, host(hosts[i]), GRACE_NS)
        check(
            _answers(held, Retire.refused(Kept.HoldsJobs)),
            name,
            whys[i] + " (got " + held.show() + ")",
        )
    var retired = try_retire(r.jobs, host("host-lost"), GRACE_NS)
    check(
        _answers(retired, Retire.retired()),
        name,
        "a host owed only the stops of ended jobs (got "
        + retired.show()
        + ")",
    )
    check(not _has_row(r, "host-lost", name), name, "the retired row")
    var ids = List[JobId]()
    ids.append(lost.copy())
    ids.append(swept.copy())
    for i in range(len(ids)):
        var allocation = try_allocation(r.jobs, ids[i])
        check(
            allocation.has_value()
            and allocation.value.value().step == AllocationStep.Releasing,
            name,
            String(ids[i]) + " was freed",
        )


def retire_node_judges_again_a_row_that_moved_or_went_and_deletes_nothing_on_a_failure[
    B: Backend
](backend: B) raises:
    """A beat that lands between the read and the delete moves the row, and the
    retirement reads it again and finds the host live, keeping the row; a row
    another server deleted between the read and the delete is absent; a failed
    commit is the store's error and deletes nothing, and so is a clock that
    cannot be read; a binding that cannot be read keeps the row and is an
    error naming it. Catches a retirement that deletes a row a beat has just
    refreshed, one that reports a row it did not delete, and one that judges on
    a binding it could not read."""
    var name = String(
        "retire_node_judges_again_a_row_that_moved_or_went_and_deletes_nothing_on_a_failure"
    )
    var r = rig(backend)
    var a = host("host-a")
    var epoch = UInt64(0)
    try:
        epoch = r.jobs.hello_node(a, hello_in("pool-a")).record.epoch
    except e:
        raise Error(name + ": a hello: " + String(e))
    r.clock.advance_ns(GRACE_NS + secs(1))

    r.store[].before_next(Hook.beat_node(a, epoch, Optional[UInt64]()))
    var beaten = try_retire(r.jobs, a, GRACE_NS)
    check(
        _answers(beaten, Retire.refused(Kept.Live)),
        name,
        "a beat landed after the read (got " + beaten.show() + ")",
    )
    check(_has_row(r, "host-a", name), name, "the beaten row was deleted")

    r.clock.advance_ns(GRACE_NS + secs(1))
    var gone: Optional[NodeRow]
    try:
        gone = r.jobs.read_node(a)
    except e:
        raise Error(name + ": reads: " + String(e))
    check(gone is not None, name, "a row")
    var version = gone.value().version
    r.store[].before_next(Hook.forget_node(a, version))
    var forgotten = try_retire(r.jobs, a, GRACE_NS)
    check(
        _answers(forgotten, Retire.absent()),
        name,
        "another server deleted the row first (got " + forgotten.show() + ")",
    )

    _hello_of(r, "host-b", name)
    r.clock.advance_ns(GRACE_NS + secs(1))
    var b = host("host-b")
    r.store[].fail_next()
    var failed = try_retire(r.jobs, b, GRACE_NS)
    check(
        failed.failed_with(injected()),
        name,
        "a failed commit (got " + failed.show() + ")",
    )
    check(_has_row(r, "host-b", name), name, "a failed commit deleted")

    var not_json = bytes_of(String("not json"))
    r.put_raw("hosts/binding/host-b", not_json)
    var said = try_retire(r.jobs, b, GRACE_NS)
    var named = String("the row hosts/binding/host-b cannot be read: ")
    var text = String("")
    var shown = String("None")
    if said.error is not None:
        text = String(said.error.value())
        shown = String("Some(") + debug_quoted(text) + ")"
    check(
        said.error is not None and text.startswith(named),
        name,
        "a binding that cannot be read: " + shown,
    )
    check(
        _has_row(r, "host-b", name),
        name,
        "the row of an unreadable binding",
    )

    r.store[].fail_clock(True)
    var clockless = try_retire(r.jobs, b, GRACE_NS)
    check(
        clockless.failed_with(injected()),
        name,
        "a clock that cannot be read (got " + clockless.show() + ")",
    )
    r.store[].fail_clock(False)
