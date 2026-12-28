# =============================================================================
# host_rows.mojo: the rows of a host that a placement's own transaction
# re-checks (`JobStore.place_claimed` and, for the rows its commit checks
# absent, `place` and `place_with`): the host's taint (`taint/<host>`, and the
# taint its binding holds), its scale-down mark (`hostmark/<host>`) and the host
# ports its live allocations hold; the scale-down mark's own reads and writes;
# and `JobStore.drop_taints` under a concurrent write.
#
# The port of crates/js-jobs/src/suite/host_rows.rs: its seven checks and its
# helpers `ported`, `binding`, `stray_entry` and `untouched` (`injected` is
# `common_whole.injected`, the same error).
#
# Differences from the Rust code:
# - A check is `def <name>[B: Backend](backend: B) raises`; a failed assertion
#   raises an `Error` whose text starts with the check's name.
# - A call a check expects to be refused is made in a `try` that keeps the
#   `JobStoreError` (the `_..._refusal` helpers), compared with
#   `expect_refused` (`expect_refusal_kind` for Rust's `matches!`).
# - `read_host_mark` and `host_marks` answer `HostMarkRead` (a mark with the
#   version of its row) where Rust answers `(ScaleMark, Version)`; the map of
#   `host_marks` is an `OrderedMap`, compared by its length, keys and values.
# - The racing writes of the last check are `Hook.put("taint/host-a", row)` and
#   `Hook.put("taint/host-b", theirs)` (host_rows.rs lines 511 and 539).
# - `ScaleMark` and the rest come from js_jobs; `ported` takes its ports as a
#   list of `UInt16`.
# =============================================================================

from js_jobs.codec.core import FORMAT
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.codec.host_fields import encode_taint
from js_jobs.error import JobStoreError
from js_jobs._ordered import OrderedMap
from js_jobs.record import Capacity, DeclaredPort, HostTaint
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.states import EndReason, JobState, ScaleMark
from js_jobs.store.host_rows import HostMarkRead
from js_jobs.store.whole import Placement
from js_state import Cond, Entry, Outcome, Txn, Version
from js_state_conformance import Backend
from js_types import HostId, JobId

from .common_whole import injected
from .fixtures import cancelled, full_spec, host, host_spec, share
from .harness import Rig, rig
from .hooks import Hook
from .host_support import expect_answered, expect_refusal_kind, expect_refused
from .say import check, expect_eq


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _one_byte(byte: UInt8) -> List[UInt8]:
    var out = List[UInt8]()
    out.append(byte)
    return out^


def ported[
    B: Backend
](r: Rig[B], text: String, ports: List[UInt16]) raises -> JobId:
    """Records the job `text`, a contained job that declares the host ports
    `ports`."""
    var spec = full_spec()
    spec.ports = List[DeclaredPort]()
    for i in range(len(ports)):
        spec.ports.append(DeclaredPort(host=ports[i], container=80))
    return r.queue_spec(text, spec)


def _ports(*values: Int) -> List[UInt16]:
    var out = List[UInt16]()
    for i in range(len(values)):
        out.append(UInt16(values[i]))
    return out^


def binding(fields: String) -> List[UInt8]:
    """The binding row of a host as the server stores it: a JSON object holding
    `fields`."""
    return _bytes(String('{"version":1') + fields + "}")


def stray_entry[B: Backend](r: Rig[B], entry: String) raises:
    """Writes `entry`, an on-host index entry of an allocation row, past the job
    store."""
    var inner = r.store[].inner()
    var outcome = Optional[Outcome]()
    try:
        outcome = Optional[Outcome](
            inner[].txn(Txn().put(entry.copy(), List[UInt8](), Cond.any()))
        )
    except e:
        raise Error("the store is reachable: " + String(e))
    if not outcome.value().is_ok():
        raise Error("an unconditional put commits")


def untouched[B: Backend](r: Rig[B], id: JobId) raises -> Bool:
    """Whether the job `id` is still queued with no allocation."""
    var job: Optional[JobRecord]
    var allocation: Optional[AllocationRecord]
    try:
        job = r.jobs.get_job(id)
        allocation = r.jobs.get_allocation(id)
    except e:
        raise Error("reads: " + String(e))
    if job is None:
        raise Error("a job")
    return job.value().state == JobState.Queued and allocation is None


def _claimed[
    B: Backend
](r: Rig[B], id: JobId, on: String) -> Optional[JobStoreError]:
    """The refusal of a claimed placement of `id` on `on`, or none."""
    try:
        _ = r.jobs.place_claimed(
            id, host(on), share(), Placement(), Optional[Capacity]()
        )
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _placed[
    B: Backend
](r: Rig[B], id: JobId, on: String) -> Optional[JobStoreError]:
    """The refusal of `place` of `id` on `on`, or none."""
    try:
        _ = r.jobs.place(id, host(on), share())
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _placed_with[
    B: Backend
](r: Rig[B], id: JobId, on: String) -> Optional[JobStoreError]:
    """The refusal of `place_with` of `id` on `on`, or none."""
    try:
        _ = r.jobs.place_with(id, host(on), share(), Placement())
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _rows[B: Backend](r: Rig[B]) raises -> List[Entry]:
    return r.snapshot().rows.copy()


def a_claimed_placement_refuses_a_tainted_host[B: Backend](backend: B) raises:
    """A claimed placement on a host with a `taint/<host>` row is refused as
    tainted and writes nothing, and so is one on a host whose binding holds a
    taint (a `taint_reason` that is text); a binding with no reason, or a null
    one, does not refuse; a binding that cannot be read is corrupt and nothing
    is written. Catches a claimed placement that ignores either kind of taint,
    one that takes a binding without a reason for a taint, and one that places
    on a host whose binding it cannot read."""
    var name = String("a_claimed_placement_refuses_a_tainted_host")
    var r = rig(backend)
    var tainter = r.queue_spec("ht-tainter", host_spec())
    expect_answered(
        _placed(r, tainter, "host-a"),
        name,
        "a host job is placed and taints its host",
    )
    var contained = r.queue("ht-contained")
    var before = _rows(r)
    expect_refused(
        _claimed(r, contained, "host-a"),
        JobStoreError.host_tainted(contained, host("host-a")),
        name,
        "a taint row did not refuse",
    )
    check(_rows(r) == before, name, "a refusal wrote")

    r.put_raw(
        "hosts/binding/host-b", binding(String(',"taint_reason":"residue"'))
    )
    before = _rows(r)
    expect_refused(
        _claimed(r, contained, "host-b"),
        JobStoreError.host_tainted(contained, host("host-b")),
        name,
        "a binding's taint did not refuse",
    )
    check(_rows(r) == before, name, "a refusal wrote")

    r.put_raw("hosts/binding/host-d", _bytes("not json"))
    before = _rows(r)
    expect_refused(
        _claimed(r, contained, "host-d"),
        JobStoreError.corrupt(
            String("hosts/binding/host-d"), DecodeError.bad_value(0)
        ),
        name,
        "an unreadable binding did not refuse",
    )
    check(_rows(r) == before, name, "a refusal wrote")
    check(untouched(r, contained), name, "the job moved")

    r.put_raw(
        "hosts/binding/host-c", binding(String(',"taint_reason":null'))
    )
    expect_answered(
        _claimed(r, contained, "host-c"),
        name,
        "a binding whose reason is null does not refuse",
    )
    var plain_binding = r.queue("ht-plain")
    r.put_raw("hosts/binding/host-e", binding(String("")))
    expect_answered(
        _claimed(r, plain_binding, "host-e"),
        name,
        "a binding with no reason does not refuse",
    )
    var bare = r.queue("ht-bare")
    expect_answered(
        _claimed(r, bare, "host-f"),
        name,
        "a host with no binding does not refuse",
    )


def a_plain_placement_of_a_contained_job_on_a_tainted_host_is_stale[
    B: Backend
](backend: B) raises:
    """A contained job placed with `place` or `place_with` on a host with a
    `taint/<host>` row is stale (the commit checks the row absent) and writes
    nothing; once the row is dropped it is placed. Catches a plain placement
    that puts a contained job on a tainted host."""
    var name = String(
        "a_plain_placement_of_a_contained_job_on_a_tainted_host_is_stale"
    )
    var r = rig(backend)
    var tainter = r.queue_spec("pt-tainter", host_spec())
    expect_answered(
        _placed(r, tainter, "host-a"), name, "a host job taints its host"
    )
    var id = r.queue("pt-contained")
    var before = _rows(r)
    expect_refused(_placed(r, id, "host-a"), JobStoreError.stale(id), name, "place")
    expect_refused(
        _placed_with(r, id, "host-a"), JobStoreError.stale(id), name, "place_with"
    )
    check(_rows(r) == before, name, "a refusal wrote")
    _drop(r, "host-a", tainter, name, "drops")
    expect_answered(
        _placed(r, id, "host-a"),
        name,
        "a host whose taint is dropped is placed on",
    )


def _drop[
    B: Backend
](r: Rig[B], on: String, id: JobId, name: String, what: String) raises:
    expect_answered(_drop_refusal(r, on, id), name, what)


def _drop_refusal[
    B: Backend
](r: Rig[B], on: String, id: JobId) -> Optional[JobStoreError]:
    """The refusal of `drop_taints` keeping the taint of `on` that names
    `id`."""
    var kept = List[Tuple[HostId, JobId]]()
    kept.append((host(on), id.copy()))
    try:
        r.jobs.drop_taints(kept)
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def a_hostmark_refuses_every_placement[B: Backend](backend: B) raises:
    """A host with a `hostmark/<host>` row is placed on by no one: a claimed
    placement is refused as marked, `place` and `place_with` are stale, nothing
    is written; a mark this build cannot read refuses the same way; after the
    mark is deleted the host takes the job. Catches a placement that ignores a
    scale-down mark (the claimed path's read or the commit's check) and one
    that treats a mark it cannot read as no mark."""
    var name = String("a_hostmark_refuses_every_placement")
    var r = rig(backend)
    var a = host("host-a")
    var id = r.queue("hm-1")
    expect_eq(
        _mark(r, a, ScaleMark.Draining, Optional[Version](), name),
        True,
        name,
        "marks the host",
    )
    var before = _rows(r)
    expect_refused(
        _claimed(r, id, "host-a"),
        JobStoreError.host_marked(id, a),
        name,
        "place_claimed",
    )
    expect_refused(_placed(r, id, "host-a"), JobStoreError.stale(id), name, "place")
    expect_refused(
        _placed_with(r, id, "host-a"), JobStoreError.stale(id), name, "place_with"
    )
    check(_rows(r) == before, name, "a refusal wrote")

    r.put_raw("hostmark/host-b", _one_byte(LATER_FORMAT))
    expect_refused(
        _claimed(r, id, "host-b"),
        JobStoreError.host_marked(id, host("host-b")),
        name,
        "a mark this build cannot read did not refuse",
    )
    expect_refused(
        _placed(r, id, "host-b"),
        JobStoreError.stale(id),
        name,
        "place over a mark this build cannot read",
    )

    var read_ = _read_mark(r, a, name)
    check(read_ is not None, name, "marked")
    expect_eq(
        _unmark(r, a, read_.value().version, name),
        True,
        name,
        "unmarks the host",
    )
    expect_answered(
        _claimed(r, id, "host-a"), name, "an unmarked host takes the job"
    )


def a_live_allocations_host_port_refuses_a_claimed_placement[
    B: Backend
](backend: B) raises:
    """A claimed placement is refused when a live allocation on the host holds
    a host port the job declares, naming the first such port, and writes
    nothing; another port, no port, or another host is placed; once the
    allocation is freed its ports are free. Catches a placement that lets two
    jobs hold one host port, and one that goes on counting the ports of a freed
    allocation."""
    var name = String("a_live_allocations_host_port_refuses_a_claimed_placement")
    var r = rig(backend)
    var holder = ported(r, "pk-holder", _ports(8080, 9090))
    expect_answered(_placed(r, holder, "host-a"), name, "placed")
    var clash = ported(r, "pk-clash", _ports(7000, 9090, 8080))
    var before = _rows(r)
    expect_refused(
        _claimed(r, clash, "host-a"),
        JobStoreError.port_taken(clash, host("host-a"), 8080),
        name,
        "a held port did not refuse",
    )
    check(_rows(r) == before, name, "a refusal wrote")

    var other_port = ported(r, "pk-other", _ports(7000))
    expect_answered(
        _claimed(r, other_port, "host-a"), name, "a port nobody holds is placed"
    )
    var portless = ported(r, "pk-portless", _ports())
    expect_answered(
        _claimed(r, portless, "host-a"),
        name,
        "a job with no host port is placed",
    )
    expect_answered(
        _claimed(r, clash, "host-b"), name, "another host holds no such port"
    )

    var freed = ported(r, "pk-freed", _ports(6000))
    expect_answered(_placed(r, freed, "host-c"), name, "placed")
    var reuse = ported(r, "pk-reuse", _ports(6000))
    var refused = _claimed(r, reuse, "host-c")
    check(
        refused is not None
        and refused.value().is_port_taken()
        and refused.value().port == 6000,
        name,
        "the live allocation's port was free",
    )
    _end_and_free(r, freed, name)
    expect_answered(
        _claimed(r, reuse, "host-c"), name, "a freed allocation's port is free"
    )


def _end_and_free[B: Backend](r: Rig[B], id: JobId, name: String) raises:
    """Ends the job `id` as cancelled and frees its allocation."""
    try:
        _ = r.jobs.end_job(id, cancelled())
    except e:
        raise Error(name + ": ends: " + String(e))
    try:
        _ = r.jobs.free(id, EndReason.Cancelled)
    except e:
        raise Error(name + ": frees: " + String(e))


def stray_on_host_entries_hold_no_port_and_an_unreadable_row_refuses[
    B: Backend
](backend: B) raises:
    """The ports a host's allocations hold are counted from the rows its
    on-host entries point at, and only from a live allocation of that host: an
    entry whose row is gone, an entry that points at another host's allocation,
    and an entry that points at a freed allocation hold nothing, and an entry
    that points at a row this build cannot read refuses the placement as
    corrupt, writing nothing. Catches a port count that fails or invents a hold
    on a stray index entry, and one that places on a host it cannot count."""
    var name = String(
        "stray_on_host_entries_hold_no_port_and_an_unreadable_row_refuses"
    )
    var r = rig(backend)

    stray_entry(r, "idx/alloc/host/host-a/ghost")
    var gone = ported(r, "sx-gone", _ports(5000))
    expect_answered(_claimed(r, gone, "host-a"), name, "an entry with no row")

    var elsewhere = ported(r, "sx-elsewhere", _ports(5001))
    expect_answered(_placed(r, elsewhere, "host-b"), name, "placed")
    stray_entry(r, "idx/alloc/host/host-a/sx-elsewhere")
    var same_port = ported(r, "sx-same-port", _ports(5001))
    expect_answered(
        _claimed(r, same_port, "host-a"),
        name,
        "an entry of another host's allocation",
    )

    var ended = ported(r, "sx-ended", _ports(5002))
    expect_answered(_placed(r, ended, "host-c"), name, "placed")
    _end_and_free(r, ended, name)
    stray_entry(r, "idx/alloc/host/host-c/sx-ended")
    var after = ported(r, "sx-after", _ports(5002))
    expect_answered(
        _claimed(r, after, "host-c"), name, "an entry of a freed allocation"
    )

    r.put_raw("alloc/sx-bad", _bytes("not an allocation"))
    stray_entry(r, "idx/alloc/host/host-d/sx-bad")
    var blocked = ported(r, "sx-blocked", _ports(5003))
    var before = _rows(r)
    var refused = _claimed(r, blocked, "host-d")
    check(
        refused is not None
        and (
            refused.value().is_corrupt() or refused.value().is_unknown_row()
        ),
        name,
        (String("") if refused is None else String(refused.value())),
    )
    check(_rows(r) == before, name, "a refusal wrote")


def _mark[
    B: Backend
](
    r: Rig[B],
    on: HostId,
    mark: ScaleMark,
    seen: Optional[Version],
    name: String,
) raises -> Bool:
    try:
        return r.jobs.mark_host(on, mark, seen)
    except e:
        raise Error(name + ": mark_host: " + String(e))


def _mark_refusal[
    B: Backend
](
    r: Rig[B], on: HostId, mark: ScaleMark, seen: Optional[Version]
) -> Optional[JobStoreError]:
    try:
        _ = r.jobs.mark_host(on, mark, seen)
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _unmark[
    B: Backend
](r: Rig[B], on: HostId, at: Version, name: String) raises -> Bool:
    try:
        return r.jobs.unmark_host(on, at)
    except e:
        raise Error(name + ": unmark_host: " + String(e))


def _unmark_refusal[
    B: Backend
](r: Rig[B], on: HostId, at: Version) -> Optional[JobStoreError]:
    try:
        _ = r.jobs.unmark_host(on, at)
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _read_mark[
    B: Backend
](r: Rig[B], on: HostId, name: String) raises -> Optional[HostMarkRead]:
    try:
        return r.jobs.read_host_mark(on)
    except e:
        raise Error(name + ": reads: " + String(e))


def _read_mark_refusal[
    B: Backend
](r: Rig[B], on: HostId) -> Optional[JobStoreError]:
    try:
        _ = r.jobs.read_host_mark(on)
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _marked_as(
    got: Optional[HostMarkRead],
    mark: ScaleMark,
    version: Version,
) -> Bool:
    """Whether `got` is the mark `mark` read at `version`."""
    return (
        got is not None
        and got.value().mark == mark
        and got.value().version == version
    )


def _listed_as[
    B: Backend
](
    r: Rig[B], on: HostId, mark: ScaleMark, version: Version, name: String
) raises -> Bool:
    """Whether `host_marks` lists exactly the mark `mark` of `on` at
    `version`."""
    try:
        var listed = r.jobs.host_marks()
        return len(listed) == 1 and _marked_as(listed.get(on), mark, version)
    except e:
        raise Error(name + ": host_marks: " + String(e))


def host_marks_are_written_and_deleted_at_the_version_read[
    B: Backend
](backend: B) raises:
    """`mark_host`, `read_host_mark`, `unmark_host` and `host_marks`: a mark is
    written at its absence or at the version read and deleted at the version
    read, a write or delete at another version changes nothing and answers
    `false`, a failed commit is the store's error, the list holds every
    readable mark with its version, and a row this build cannot read (a later
    build's, one that does not parse, one under a key that names no host) is
    left out of the list but is an error from the read of its host. Catches a
    mark written over another's, a delete of a mark rewritten since, and a list
    that fails or lies for one bad row."""
    var name = String("host_marks_are_written_and_deleted_at_the_version_read")
    var r = rig(backend)
    var a = host("host-a")
    var b = host("host-b")
    var listed: OrderedMap[HostId, HostMarkRead]
    try:
        listed = r.jobs.host_marks()
    except e:
        raise Error(name + ": host_marks: " + String(e))
    check(len(listed) == 0, name, "empty")
    check(_read_mark(r, a, name) is None, name, "none")
    expect_eq(
        _mark(r, a, ScaleMark.Draining, Optional[Version](), name),
        True,
        name,
        "a first mark",
    )
    var first_read = _read_mark(r, a, name)
    check(first_read is not None, name, "marked")
    var first = first_read.value().version
    expect_eq(
        first_read.value().mark == ScaleMark.Draining,
        True,
        name,
        "the mark read",
    )
    expect_eq(
        _mark(r, a, ScaleMark.Releasing, Optional[Version](), name),
        False,
        name,
        "a mark over one read absent",
    )
    check(
        _marked_as(_read_mark(r, a, name), ScaleMark.Draining, first),
        name,
        "a refused mark changed the row",
    )
    expect_eq(
        _mark(r, a, ScaleMark.Releasing, Optional[Version](first), name),
        True,
        name,
        "a mark at the version read",
    )
    var second_read = _read_mark(r, a, name)
    check(second_read is not None, name, "marked")
    var second = second_read.value().version
    check(
        second_read.value().mark == ScaleMark.Releasing and second > first,
        name,
        "the mark and version after a mark at the version read",
    )
    expect_eq(
        _mark(r, a, ScaleMark.Draining, Optional[Version](first), name),
        False,
        name,
        "a mark at an old version",
    )
    expect_eq(
        _mark(r, b, ScaleMark.Draining, Optional[Version](first), name),
        False,
        name,
        "a mark at a version of a row that is not there",
    )
    check(_read_mark(r, b, name) is None, name, "no mark of host-b")

    expect_eq(_unmark(r, a, first, name), False, name, "old")
    expect_eq(_unmark(r, b, first, name), False, name, "absent")
    r.store[].fail_next()
    expect_refused(
        _unmark_refusal(r, a, second), injected(), name, "a failed delete"
    )
    r.store[].fail_next()
    expect_refused(
        _mark_refusal(r, b, ScaleMark.Draining, Optional[Version]()),
        injected(),
        name,
        "a failed mark",
    )
    check(
        _listed_as(r, a, ScaleMark.Releasing, second, name),
        name,
        "a failed write changed the list",
    )

    r.put_raw("hostmark/host-later", _one_byte(LATER_FORMAT))
    r.put_raw("hostmark/host-junk", _one_byte(FORMAT))
    var odd = List[UInt8]()
    odd.append(FORMAT)
    odd.append(UInt8(0))
    odd.append(UInt8(1))
    r.put_raw("hostmark/not a host", odd^)
    check(
        _listed_as(r, a, ScaleMark.Releasing, second, name),
        name,
        "the list did not leave out the rows it cannot read",
    )
    expect_refused(
        _read_mark_refusal(r, host("host-later")),
        JobStoreError.unknown_row(String("hostmark/host-later")),
        name,
        "a later build's mark",
    )
    expect_refusal_kind(
        _read_mark_refusal(r, host("host-junk")),
        JobStoreError.CORRUPT,
        name,
        "a mark that does not parse",
    )

    expect_eq(_unmark(r, a, second, name), True, name, "delete")
    check(_read_mark(r, a, name) is None, name, "deleted")


def _taint_hosts[B: Backend](r: Rig[B], name: String) raises -> List[HostId]:
    try:
        return r.jobs.host_taints().keys()
    except e:
        raise Error(name + ": host_taints: " + String(e))


def _taint_of[
    B: Backend
](r: Rig[B], on: String, name: String) raises -> Optional[HostTaint]:
    try:
        return r.jobs.host_taints().get(host(on))
    except e:
        raise Error(name + ": host_taints: " + String(e))


def drop_taints_keeps_other_jobs_rows_and_reads_again_after_a_lost_version[
    B: Backend
](backend: B) raises:
    """`drop_taints` keeps a row that names another job than the one given (and
    makes no commit for it), refuses a row it cannot read, and, when a write
    moves a row between its read and its delete, reads again: a row rewritten
    for the same job is deleted on the second round, one rewritten for another
    job is left. Catches a drop that deletes another job's taint, one that
    gives up on a lost version, and one that deletes at a version it did not
    read."""
    var name = String(
        "drop_taints_keeps_other_jobs_rows_and_reads_again_after_a_lost_version"
    )
    var r = rig(backend)
    var a = r.queue_spec("dt-a", host_spec())
    var b = r.queue_spec("dt-b", host_spec())
    expect_answered(_placed(r, a, "host-a"), name, "placed")
    expect_answered(_placed(r, b, "host-b"), name, "placed")

    var commits = r.store[].commit_stats().txns
    expect_answered(
        _drop_refusal(r, "host-a", b), name, "another job's name"
    )
    expect_eq(
        r.store[].commit_stats().txns,
        commits,
        name,
        "a drop that deletes nothing made a commit",
    )
    expect_eq(len(_taint_hosts(r, name)), 2, name, "two taints")

    # A write between the read and the delete, naming the same job: the delete
    # is made again.
    var row = r.raw("taint/host-a")
    check(row is not None, name, "a taint row")
    r.store[].before_next(Hook.put(String("taint/host-a"), row.value().value.copy()))
    commits = r.store[].commit_stats().txns
    expect_answered(_drop_refusal(r, "host-a", a), name, "a lost version")
    expect_eq(
        r.store[].commit_stats().txns,
        commits + 2,
        name,
        "the interfering write and one delete",
    )
    var kept = _taint_hosts(r, name)
    check(
        len(kept) == 1 and kept[0] == host("host-b"),
        name,
        "the row was not deleted after the lost version",
    )

    # A write between the read and the delete that gives the host to another
    # job's taint.
    var theirs: List[UInt8]
    try:
        theirs = encode_taint(HostTaint(job=a.copy()))
    except e:
        raise Error(name + ": encodes: " + String(e))
    r.store[].before_next(Hook.put(String("taint/host-b"), theirs^))
    expect_answered(_drop_refusal(r, "host-b", b), name, "a taint taken over")
    var left = _taint_of(r, "host-b", name)
    check(
        len(_taint_hosts(r, name)) == 1
        and left is not None
        and left.value().job == a,
        name,
        "another job's taint was deleted",
    )

    r.put_raw("taint/host-bad", _one_byte(FORMAT))
    expect_refusal_kind(
        _drop_refusal(r, "host-bad", b),
        JobStoreError.CORRUPT,
        name,
        "a row it cannot read",
    )
