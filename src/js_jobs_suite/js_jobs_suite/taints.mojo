# =============================================================================
# taints.mojo: the taint table: a host-isolation job's placement puts
# `taint/<host>` in the transaction that places it, a contained one writes none,
# a failed or lost placement leaves none, a host is tainted by its first host
# job only, `JobStore.host_taints` lists the table or refuses a row that does
# not parse, the retention tick keeps every taint, and `JobStore.drop_taints`
# deletes only the rows it is given.
#
# The port of crates/js-jobs/src/suite/taints.rs: the checks
# `a_host_isolation_placement_taints_its_host_in_the_same_commit`,
# `a_contained_placement_writes_no_taint`,
# `a_failed_host_placement_writes_no_taint`,
# `a_second_host_job_on_a_tainted_host_is_stale`,
# `a_whole_host_job_in_host_isolation_taints_its_host`,
# `host_taints_lists_every_taint_and_refuses_a_bad_row`,
# `the_retention_tick_keeps_taint_rows` and
# `drop_taints_deletes_the_named_rows_in_one_commit`, with the helpers
# `taint_by`, `whole_host_job_spec`, `queue_host_job` and `refused`.
#
# Differences from the Rust code:
# - Every check is `def <name>[B: Backend](backend: B) raises`; a failed
#   assertion raises an `Error` whose text is `"<name>: <message of Rust>"`.
# - Rust's `Result` comparisons are made on the error a call raised: an
#   `Ok(x)` is the call returning `x`, an `Err(e)` is `expect_opt_eq` of the
#   raised error and `e`. The taint table is an `OrderedMap` compared with
#   `map_eq`. An assertion of Rust that has no message of its own raises
#   `"<name>: <the call>"`.
# - `field_of` and `set_field` are the ones of `js_jobs.codec.fixtures`, which
#   answer none when the row does not parse.
# =============================================================================

from js_jobs._ordered import OrderedMap, map_eq
from js_jobs.codec.core import FORMAT
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT, field_of, set_field
from js_jobs.codec.host_fields import JOB_HOST_ISOLATION
from js_jobs.error import JobStoreError
from js_jobs.record import Booked, HostTaint, JobSpec
from js_jobs.record_rows import AllocationRecord
from js_jobs.states import AllocationStep, EndReason, Isolation, JobState
from js_state import Versioned
from js_state_conformance import Backend
from js_types import HostId, JobId

from .common_attempts import job_of
from .common_whole import injected
from .fixtures import cancelled, full_spec, host, host_spec, secs, share, whole_host_spec
from .harness import Rig, rig
from .say import check, expect_opt_eq

# A tag no build has used, standing for a field a later build adds to a taint
# row.
comptime LATER_TAG: UInt16 = 903


def _taint_by(id: JobId) -> HostTaint:
    """The taint of a host by the job `id`."""
    return HostTaint(job=id.copy())


def _whole_host_job_spec() -> JobSpec:
    """The whole-host spec, run on the host itself."""
    var spec = whole_host_spec()
    spec.constraints.isolation = Isolation.Host
    return spec^


def _queue_host_job[B: Backend](rig: Rig[B], text: String) raises -> JobId:
    """Records the host-isolation job `text`."""
    return rig.queue_spec(text, host_spec())


def _place[
    B: Backend
](rig: Rig[B], id: JobId, on: String, booked: Booked, why: String) raises -> AllocationRecord:
    """Places the job `id` on the host `on`; raises `why` with the refusal."""
    try:
        return rig.jobs.place(id, host(on), booked)[1].copy()
    except e:
        raise Error(why + ": " + String(e))


def _place_error[
    B: Backend
](rig: Rig[B], id: JobId, on: String) -> Optional[JobStoreError]:
    """The error placing the job `id` on the host `on` with `share` raises;
    none when it was placed."""
    try:
        _ = rig.jobs.place(id, host(on), share())
    except e:
        return Optional[JobStoreError](e.copy())
    return None


def _taints[
    B: Backend
](rig: Rig[B]) raises JobStoreError -> OrderedMap[HostId, HostTaint]:
    """The table `host_taints` lists."""
    return rig.jobs.host_taints()


def _taints_error[B: Backend](rig: Rig[B]) -> Optional[JobStoreError]:
    """The error `host_taints` raises; none when it listed."""
    try:
        _ = _taints(rig)
    except e:
        return Optional[JobStoreError](e.copy())
    return None


def _list[
    B: Backend
](rig: Rig[B], name: String, what: String) raises -> OrderedMap[HostId, HostTaint]:
    """The table `host_taints` lists; raises the check's `what` with the
    refusal when it was refused."""
    try:
        return _taints(rig)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def _expect_taints[
    B: Backend
](
    rig: Rig[B],
    want: OrderedMap[HostId, HostTaint],
    name: String,
    what: String,
) raises:
    """Raises the check's `what` unless the table is `want`."""
    check(map_eq(_list(rig, name, what), want), name, what)


def _commits[B: Backend](rig: Rig[B]) -> UInt64:
    """How many transactions the store has committed."""
    return rig.store[].commit_stats().txns


def _no_allocation[
    B: Backend
](rig: Rig[B], id: JobId, name: String, what: String) raises:
    """Raises the check's `what` when the job `id` has an allocation."""
    var allocation: Optional[AllocationRecord]
    try:
        allocation = rig.jobs.get_allocation(id)
    except e:
        raise Error(name + ": " + what + ": " + String(e))
    check(allocation is None, name, what)


def _queued_unplaced[
    B: Backend
](rig: Rig[B], id: JobId, name: String, what: String) raises:
    """Raises the check's `what` unless the job `id` is queued with no host."""
    var job = job_of(rig, id)
    check(job.state == JobState.Queued and job.host is None, name, what)


def a_host_isolation_placement_taints_its_host_in_the_same_commit[
    B: Backend
](backend: B) raises:
    """Placing a host-isolation job writes its job row, its allocation and the
    taint of its host in one commit; the taint names the job.

    Catches a placement that taints the host in a commit of its own (a crash
    between the two leaves a host placed on and untainted), or one that writes
    a taint naming another job."""
    var name = String("a_host_isolation_placement_taints_its_host_in_the_same_commit")
    var r = rig(backend)
    var id = _queue_host_job(r, "t-host")
    _expect_taints(
        r,
        OrderedMap[HostId, HostTaint](),
        name,
        "a host was tainted before any placement",
    )
    var commits = _commits(r)
    _ = _place(r, id, "host-a", share(), "a host-isolation job is placed")
    check(
        _commits(r) == commits + 1,
        name,
        "the placement and the taint took other than one commit",
    )
    var keys = List[String]()
    keys.append(String("job/t-host"))
    keys.append(String("alloc/t-host"))
    keys.append(String("taint/host-a"))
    for i in range(len(keys)):
        check(
            r.raw(keys[i]) is not None,
            name,
            "the commit did not write " + keys[i],
        )
    var want = OrderedMap[HostId, HostTaint]()
    _ = want.insert(host("host-a"), _taint_by(id))
    _expect_taints(r, want, name, "the taint does not name the job")


def a_contained_placement_writes_no_taint[B: Backend](backend: B) raises:
    """Placing a contained job writes no taint row and no field of isolation in
    the job's row.

    Catches a placement that taints a host for a job that shares it, and a row
    that spends a field on the default isolation."""
    var name = String("a_contained_placement_writes_no_taint")
    var r = rig(backend)
    var id = r.queue_spec("t-contained", full_spec())
    var commits = _commits(r)
    _ = _place(r, id, "host-a", share(), "a contained job is placed")
    check(
        _commits(r) == commits + 1,
        name,
        "the placement took other than one commit",
    )
    check(
        r.raw("taint/host-a") is None,
        name,
        "a contained placement tainted its host",
    )
    var scanned: Int
    try:
        scanned = len(r.store[].scan_prefix(String("taint/")))
    except e:
        raise Error("scans: " + String(e))
    check(scanned == 0, name, "a taint row exists")
    var written = r.raw("job/t-contained")
    if written is None:
        raise Error("written")
    var row = written.take().value.copy()
    check(
        field_of(row, JOB_HOST_ISOLATION) is None,
        name,
        "a contained job's row holds the isolation field",
    )
    check(
        job_of(r, id).spec.constraints.isolation == Isolation.Contained,
        name,
        "the isolation did not read back as contained",
    )


def a_failed_host_placement_writes_no_taint[B: Backend](backend: B) raises:
    """A host-isolation placement whose commit fails leaves the job queued, with
    no allocation and no taint, and the same placement then succeeds.

    Catches a taint written ahead of the placement's commit, which a failed
    commit would leave behind."""
    var name = String("a_failed_host_placement_writes_no_taint")
    var r = rig(backend)
    var id = _queue_host_job(r, "t-failed")
    r.store[].fail_next()
    expect_opt_eq[JobStoreError](
        _place_error(r, id, "host-a"),
        Optional[JobStoreError](injected()),
        name,
        "a failed commit is not the store's error",
    )
    _queued_unplaced(r, id, name, "the failed placement changed the job")
    _no_allocation(r, id, name, "the failed placement left an allocation")
    _expect_taints(
        r,
        OrderedMap[HostId, HostTaint](),
        name,
        "the failed placement tainted the host",
    )
    _ = _place(r, id, "host-a", share(), "the retried placement commits")
    var want = OrderedMap[HostId, HostTaint]()
    _ = want.insert(host("host-a"), _taint_by(id))
    _expect_taints(
        r, want, name, "the retried placement did not taint the host"
    )


def a_second_host_job_on_a_tainted_host_is_stale[B: Backend](backend: B) raises:
    """A second host-isolation job placed on a host a first one tainted fails
    stale, stays queued with no allocation, and leaves the first taint as it
    was; the same job places on a host not yet tainted.

    Catches a second host job placed beside the first, and a taint rewritten
    to name the job that was refused."""
    var name = String("a_second_host_job_on_a_tainted_host_is_stale")
    var r = rig(backend)
    var first = _queue_host_job(r, "t-first")
    _ = _place(r, first, "host-a", share(), "the first host job is placed")
    var taint = r.raw("taint/host-a")
    var second = _queue_host_job(r, "t-second")
    expect_opt_eq[JobStoreError](
        _place_error(r, second, "host-a"),
        Optional[JobStoreError](JobStoreError.stale(second)),
        name,
        "a second host job was placed on a tainted host",
    )
    _queued_unplaced(r, second, name, "the refused placement changed the job")
    _no_allocation(r, second, name, "the refused placement left an allocation")
    expect_opt_eq[Versioned](
        r.raw("taint/host-a"),
        taint.copy(),
        name,
        "the first taint was rewritten",
    )
    _ = _place(r, second, "host-b", share(), "a host not yet tainted takes the job")
    var want = OrderedMap[HostId, HostTaint]()
    _ = want.insert(host("host-a"), _taint_by(first))
    _ = want.insert(host("host-b"), _taint_by(second))
    _expect_taints(
        r, want, name, "each host is not tainted by its own job"
    )


def a_whole_host_job_in_host_isolation_taints_its_host[
    B: Backend
](backend: B) raises:
    """A host-isolation job that needs the whole host taints it the same way, in
    one commit.

    Catches a whole-host placement that books the host and leaves it untainted
    for the job that runs on the host itself."""
    var name = String("a_whole_host_job_in_host_isolation_taints_its_host")
    var r = rig(backend)
    var id = r.queue_spec("t-whole", _whole_host_job_spec())
    var commits = _commits(r)
    var allocation = _place(
        r, id, "host-w", Booked.whole_host(), "a whole-host job is placed"
    )
    check(
        allocation.booked == Booked.whole_host()
        and allocation.step == AllocationStep.Booked,
        name,
        "the allocation does not book the whole host",
    )
    check(
        _commits(r) == commits + 1,
        name,
        "the placement and the taint took other than one commit",
    )
    check(
        r.raw("taint/host-w") is not None,
        name,
        "the commit did not write the taint",
    )
    var want = OrderedMap[HostId, HostTaint]()
    _ = want.insert(host("host-w"), _taint_by(id))
    _expect_taints(r, want, name, "the whole host was not tainted by the job")


def _refused(key: String, why: DecodeError) -> Optional[JobStoreError]:
    """The error a listing answers for a row that does not parse."""
    return Optional[JobStoreError](JobStoreError.corrupt(key, why))


def _row_of_bytes(first: UInt8, second: UInt8) -> List[UInt8]:
    """A row of the two bytes `first` and `second`."""
    var out = List[UInt8]()
    out.append(first)
    out.append(second)
    return out^


def host_taints_lists_every_taint_and_refuses_a_bad_row[
    B: Backend
](backend: B) raises:
    """`host_taints` lists every taint row by host, skips a tag it does not know,
    and answers an error naming the key for a row that does not parse, one
    under a key that names no host and one a later build wrote.

    Catches a listing that misses a row, one that fails on a field a later build
    added, and one that skips a row it cannot read instead of refusing it."""
    var name = String("host_taints_lists_every_taint_and_refuses_a_bad_row")
    var r = rig(backend)
    var a = _queue_host_job(r, "t-list-a")
    var b = _queue_host_job(r, "t-list-b")
    _ = _place(r, a, "host-a", share(), "placed")
    _ = _place(r, b, "host-b", share(), "placed")
    var both = OrderedMap[HostId, HostTaint]()
    _ = both.insert(host("host-a"), _taint_by(a))
    _ = both.insert(host("host-b"), _taint_by(b))
    _expect_taints(r, both, name, "a taint is missing from the list")

    var written = r.raw("taint/host-a")
    if written is None:
        raise Error("written")
    var known = written.take().value.copy()
    var later_value = List[UInt8]()
    later_value.append(1)
    var fielded = set_field(known, LATER_TAG, later_value)
    if fielded is None:
        raise Error("the row parses")
    r.put_raw("taint/host-c", fielded.take())
    var with_later = both.copy()
    _ = with_later.insert(host("host-c"), _taint_by(a))
    _expect_taints(
        r, with_later, name, "a field this build does not know was not skipped"
    )
    r.delete_raw("taint/host-c")

    r.put_raw("taint/host-d", _row_of_bytes(FORMAT, 0))
    expect_opt_eq[JobStoreError](
        _taints_error(r),
        _refused("taint/host-d", DecodeError.truncated()),
        name,
        "a row that does not parse was not refused by name",
    )
    r.delete_raw("taint/host-d")

    r.put_raw("taint/bad host", known.copy())
    expect_opt_eq[JobStoreError](
        _taints_error(r),
        _refused("taint/bad host", DecodeError.wrong_key()),
        name,
        "a row under a key that names no host was not refused by name",
    )
    r.delete_raw("taint/bad host")

    var later_row = List[UInt8]()
    later_row.append(LATER_FORMAT)
    r.put_raw("taint/host-e", later_row^)
    expect_opt_eq[JobStoreError](
        _taints_error(r),
        Optional[JobStoreError](JobStoreError.unknown_row(String("taint/host-e"))),
        name,
        "a row a later build wrote was not refused by name",
    )
    r.delete_raw("taint/host-e")
    _expect_taints(r, both, name, "the list is not what it was")


def the_retention_tick_keeps_taint_rows[B: Backend](backend: B) raises:
    """The retention tick deletes an ended host job and its freed allocation past
    their windows and leaves the taint of the host.

    Catches a tick that deletes a taint with the job that left it, which would
    let a tainted host take a job again before its residue was cleaned."""
    var name = String("the_retention_tick_keeps_taint_rows")
    var r = rig(backend)
    var id = _queue_host_job(r, "t-kept")
    _ = _place(r, id, "host-a", share(), "placed")
    try:
        _ = r.jobs.end_and_free(id, cancelled(), EndReason.Cancelled)
    except e:
        raise Error("ends and frees: " + String(e))
    r.clock.advance_ns(secs(60 * 24 * 60 * 60))
    var deleted: List[JobId]
    try:
        deleted = r.jobs.tick()
    except e:
        raise Error("the tick runs: " + String(e))
    check(
        len(deleted) == 1 and deleted[0] == id,
        name,
        "the job was not past its retention",
    )
    check(
        r.raw("job/t-kept") is None and r.raw("alloc/t-kept") is None,
        name,
        "the tick left the ended job or its allocation",
    )
    var want = OrderedMap[HostId, HostTaint]()
    _ = want.insert(host("host-a"), _taint_by(id))
    _expect_taints(r, want, name, "the tick deleted the taint")


def _drop[
    B: Backend
](rig: Rig[B], kept: List[Tuple[HostId, JobId]]) raises JobStoreError:
    """`drop_taints` of the hosts `kept`."""
    rig.jobs.drop_taints(kept)


def _drop_error[
    B: Backend
](rig: Rig[B], kept: List[Tuple[HostId, JobId]]) -> Optional[JobStoreError]:
    """The error `drop_taints` raises; none when it dropped."""
    try:
        _drop(rig, kept)
    except e:
        return Optional[JobStoreError](e.copy())
    return None


def _drop_ok[
    B: Backend
](
    rig: Rig[B], kept: List[Tuple[HostId, JobId]], name: String, what: String
) raises:
    """Drops the taints of `kept`; raises the check's `what` with the refusal
    when it was refused."""
    try:
        _drop(rig, kept)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def drop_taints_deletes_the_named_rows_in_one_commit[B: Backend](backend: B) raises:
    """`JobStore.drop_taints` deletes the rows of the hosts it is given, each
    with the job that tainted it, in one commit, passes over a host with no row
    and leaves every other row; no hosts make no commit, and a failed commit
    deletes nothing.

    Catches a drop that deletes a row it was not given, one that commits once
    per host, one that commits when it has nothing to delete, and one that
    deletes some rows when its commit fails."""
    var name = String("drop_taints_deletes_the_named_rows_in_one_commit")
    var r = rig(backend)
    var a = _queue_host_job(r, "t-drop-a")
    var b = _queue_host_job(r, "t-drop-b")
    _ = _place(r, a, "host-a", share(), "placed")
    _ = _place(r, b, "host-b", share(), "placed")
    var commits = _commits(r)
    _drop_ok(r, List[Tuple[HostId, JobId]](), name, "no hosts")
    check(_commits(r) == commits, name, "no hosts made a commit")

    r.store[].fail_next()
    var only_a = List[Tuple[HostId, JobId]]()
    only_a.append(Tuple[HostId, JobId](host("host-a"), a.copy()))
    expect_opt_eq[JobStoreError](
        _drop_error(r, only_a),
        Optional[JobStoreError](injected()),
        name,
        "a failed commit is not the store's error",
    )
    check(
        len(_list(r, name, "a failed commit deleted a taint")) == 2,
        name,
        "a failed commit deleted a taint",
    )

    var commits_before = _commits(r)
    var named = List[Tuple[HostId, JobId]]()
    named.append(Tuple[HostId, JobId](host("host-a"), a.copy()))
    named.append(Tuple[HostId, JobId](host("host-z"), b.copy()))
    _drop_ok(r, named, name, "the named hosts")
    check(
        _commits(r) == commits_before + 1,
        name,
        "the deletes took other than one commit",
    )
    var want = OrderedMap[HostId, HostTaint]()
    _ = want.insert(host("host-b"), _taint_by(b))
    _expect_taints(r, want, name, "the wrong rows were deleted")
