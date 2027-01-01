# =============================================================================
# pass_sinks.mojo: what a pass of the placer tells outside: the server's
# metrics (`PassMetrics`), where a committed placement's start goes
# (`JobStarts`, `NoStarts`), the hosts a pass places on (`JobHosts`) and where
# a pass took the job tables from (`TablesFrom`).
#
# The port of crates/js-sched-placer/src/jobs_pass_metrics.rs (`PassMetrics`),
# of `JobStarts`, `NoStarts` and `JobHosts` of jobs.rs and of `TablesFrom` of
# jobs_seen.rs.
#
# Differences from Rust:
#
#   - `&dyn PassMetrics` and `&dyn JobStarts` do not exist in Mojo: a pass is
#     generic over `[T: JobStarts, M: PassMetrics]`. A sink is a shared handle
#     (a copy tells the same record, as a `PlaceLog` does), so the methods take
#     `self`.
#   - Durations are nanoseconds in a `UInt64` (`waited_ns`); `refused` takes the
#     reason as a `String`; `job_placed_as` takes the job's `JobClass`.
#   - `JobHosts` owns its data (Rust borrows): the open hosts as an
#     `OrderedMap`, the hosts that said hello and the hosts a taint closes as
#     sorted lists of `HostId` (`js_sched.ordered.set_*`), and the whole-node
#     settings by value.
#   - `OldestQueued` is defined in oldest.mojo and imported here.
#   - `OpenHost` has no `__eq__` of its own (room.mojo), so `open_host_eq` and
#     `open_hosts_eq` compare two of them, or two maps of them, field by field
#     as Rust's derived `PartialEq` does.
# =============================================================================

from js_jobs import JobClass
from js_sched.ordered import OrderedMap
from js_types import HostId, JobId
from js_whole import WholeNodeConfig

from .oldest import OldestQueued
from .room import OpenHost


struct TablesFrom(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Where a pass took the job tables from."""

    var _v: UInt8

    # The job store: the live allocations, the queued jobs, the marks and the
    # cordons were read, as a write of the job store came since the last read
    # and the store's feed could not tell what it changed.
    comptime Store = TablesFrom(_v=0)
    # Those the last read kept, brought up to date from the store's feed with the
    # rows that changed since: only the marks or the cordons, when one of theirs
    # changed, were read again.
    comptime Changed = TablesFrom(_v=1)
    # Those the last read kept, with no write of the job store since.
    comptime Kept = TablesFrom(_v=2)
    # Those the last read kept, with the jobs submits of this server recorded
    # since added to them, and no other write: read again, they would have been
    # the same.
    comptime Submitted = TablesFrom(_v=3)

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self._v == 0:
            writer.write("Store")
        elif self._v == 1:
            writer.write("Changed")
        elif self._v == 2:
            writer.write("Kept")
        else:
            writer.write("Submitted")


trait PassMetrics(Copyable, Movable, Deinitable):
    """What a pass tells the server's metrics: each committed placement, with
    how long its job waited since its submit, each write whose commit failed,
    and where it took the job tables. Every method but `job_placed` and
    `store_write_failed` has a default that tells nothing."""

    def job_placed(self, waited_ns: UInt64):
        """A queued job was placed, `waited_ns` nanoseconds after it was
        submitted."""
        ...

    def job_placed_as(self, waited_ns: UInt64, class_: JobClass):
        """`job_placed` for a job of `class_`; by default the class is not
        told."""
        self.job_placed(waited_ns)

    def store_write_failed(self):
        """A write of the pass (a placement's commit, or a whole-host job's
        mark) did not land."""
        ...

    def jobs_examined(self, count: Int):
        """The pass examined `count` queued jobs, all its job tables hold; by
        default, nothing."""
        pass

    def job_tables(self, source: TablesFrom):
        """The pass took the job tables from `source`; by default, nothing is
        told."""
        pass

    def refused(self, host: HostId, reason: String):
        """A host refused a queued job for the predicate named `reason` (`cpu`,
        `cpu-curve`, `predicted-memory`, `booked-memory`, `cold-cap`,
        `booked-open-files`); by default, nothing."""
        pass

    def queue_status_written(self):
        """The queue status of a job the pass did not place was written, its
        own commit, because the pass's notes changed it; by default, nothing is
        told."""
        pass

    def oldest_queued(self, oldest: OldestQueued):
        """The oldest job of the queue the pass read, before it placed any; by
        default, nothing."""
        pass


trait JobStarts(Copyable, Movable, Deinitable):
    """Where the start of each committed placement goes: a host is told of a
    placement only through this, and only after the store reported the
    commit."""

    def placed(self, job: JobId, host: HostId):
        """The placement of `job` on `host` is committed."""
        ...

    def tainted(self, host: HostId, job: JobId):
        """The placement of `job` on `host`, called after `placed`, tainted the
        host: the job runs with host isolation, and its commit also wrote the
        taint. Not called for a contained job."""
        ...


struct NoStarts(JobStarts, Copyable, Movable):
    """A `JobStarts` that hands nothing on and keeps no taint: a host's start is
    built from the job table on its next heartbeat, and the server's own
    `JobStarts` only collects the taints told."""

    def __init__(out self):
        """The sink that hands nothing on."""
        pass

    def placed(self, job: JobId, host: HostId):
        """Hands nothing on."""
        pass

    def tainted(self, host: HostId, job: JobId):
        """Keeps no taint."""
        pass


def _same[T: Equatable & Copyable](a: Optional[T], b: Optional[T]) -> Bool:
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()


def open_host_eq(a: OpenHost, b: OpenHost) -> Bool:
    """Whether two offers are the same in every field."""
    if (
        a.ceiling != b.ceiling
        or a.host_jobs != b.host_jobs
        or a.load_admission != b.load_admission
        or a.start_fence != b.start_fence
        or a.providers_down != b.providers_down
    ):
        return False
    return (
        _same(a.rank, b.rank)
        and _same(a.capacity, b.capacity)
        and _same(a.quota_disk_bytes, b.quota_disk_bytes)
        and _same(a.start_limit, b.start_limit)
        and _same(a.open_files, b.open_files)
    )


def open_hosts_eq(a: OrderedMap[HostId, OpenHost], b: OrderedMap[HostId, OpenHost]) -> Bool:
    """Whether two maps of offers hold the same hosts with the same offers."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a.key_at(i) != b.key_at(i) or not open_host_eq(a.value_at(i), b.value_at(i)):
            return False
    return True


struct JobHosts(Copyable, Movable):
    """The hosts a pass places on, as the server reads them from the registry."""

    var open: OrderedMap[HostId, OpenHost]
    """The hosts that may take a job now, each with the network ceiling it
    advertises, whether it runs host jobs and the machine provider it is of."""
    var hello: List[HostId]
    """The hosts that said hello to this server: a sorted set."""
    var tainted: List[HostId]
    """The hosts a taint closes, none of them open: a sorted set."""
    var whole: Optional[WholeNodeConfig]
    """The pool's whole-node settings, if it has any."""

    def __init__(
        out self,
        var open: OrderedMap[HostId, OpenHost],
        var hello: List[HostId],
        var tainted: List[HostId],
        var whole: Optional[WholeNodeConfig],
    ):
        """The hosts of a pass."""
        self.open = open^
        self.hello = hello^
        self.tainted = tainted^
        self.whole = whole^
