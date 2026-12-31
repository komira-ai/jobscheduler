# =============================================================================
# metrics.mojo: what the passes tell the metrics of the server, and the sink
# that keeps it.
#
# The port of the calls of the `MetricsSink` trait of
# crates/js-lease-server/src/metrics.rs that the server's passes make
# (`job_lost`, `attempts_exhausted`, `job_retried`, `start_failed`,
# `start_refused`, `job_started`, `absent_brake`, `store_write_failed`,
# `job_pass_took`, `job_ended`, `host_start_streak`, `unknown_jobs_found`,
# `unknown_listing_guarded`), `RetryOutcome` and `StreakChange`.
#
# Every pass takes a `PassMetrics` and tells it of each event as Rust tells its
# `&dyn MetricsSink`. A `PassMetrics` records every event it is told of, in the
# order told, and keeps them for the readers (`lost`, `retried`, `failures`,
# ...): a test reads what a pass counted, and the `/metrics` rendering that
# step J32 ports reads the same lists. A copy of a `PassMetrics` is a handle on
# the same record, as a copy of `PlaceLog` is.
#
# Differences from the Rust code:
# - `MetricsSink` is a trait object in Rust, with a no-op default for most of
#   its methods and the implementations `NoMetrics`, `Recorder` and the
#   recording sinks of the tests. Mojo has no trait object, so there is one
#   concrete type: a pass that has nothing to tell its counts to is given a
#   `PassMetrics()` that nobody reads, which is `NoMetrics`.
# - Durations are nanoseconds (`took_ns`).
# - The sink keeps the events themselves where the Rust `Recorder` keeps
#   counters and histograms; the rendering of those is J32's. The brake keeps
#   the two numbers `js_absent_brake_passes_total` and `js_absent_brake_hosts`
#   hold (`brake_passes`, `brake_hosts`).
# - The methods of the trait that the passes of this package never call
#   (`job_placed`, `job_tables`, `acquire_answered`, `placement_refused`,
#   `queue_status_written`, `callback_answered`, `submit_phase`,
#   `agent_body_too_large`, `request_served`, `placement_pass_took`,
#   `oldest_queued`) are not ported.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from js_jobs import JobRecord, StartFailure
from js_types import HostId, Os


@fieldwise_init
struct RetryOutcome(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Writable
):
    """How an attempt that retries ended: the label of
    `js_job_retries_total`."""

    var _v: UInt8

    # The attempt failed to start for a cause of its host.
    comptime StartFailed = RetryOutcome(_v=0)
    # The attempt's host was lost.
    comptime HostLost = RetryOutcome(_v=1)
    # The kernel killed the attempt at its own memory limit, and the service
    # ran the job again with more memory, outside its retry policy.
    comptime Memory = RetryOutcome(_v=2)
    # The kernel ended the attempt for its host's memory, which retries outside
    # the job's retry policy.
    comptime HostMemory = RetryOutcome(_v=3)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def label(self) -> String:
        """The outcome as the metric spells it: `start-failed`, `host-lost`,
        `memory` or `host-memory`."""
        if self._v == 0:
            return String("start-failed")
        if self._v == 1:
            return String("host-lost")
        if self._v == 2:
            return String("memory")
        return String("host-memory")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the outcome, as Rust's `Debug` does."""
        if self._v == 0:
            writer.write("StartFailed")
        elif self._v == 1:
            writer.write("HostLost")
        elif self._v == 2:
            writer.write("Memory")
        else:
            writer.write("HostMemory")


@fieldwise_init
struct StreakChange(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What changed of a host's start streak: the label `change` of
    `js_host_start_streak_total`."""

    var _v: UInt8

    # The host is held back from placement.
    comptime HeldBack = StreakChange(_v=0)
    # The probe job sent to the held-back host was refused.
    comptime ProbeRefused = StreakChange(_v=1)
    # The held-back host started a job, and takes placements again.
    comptime Recovered = StreakChange(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def label(self) -> String:
        """The change as the metric spells it: `held-back`, `probe-refused`
        or `recovered`."""
        if self._v == 0:
            return String("held-back")
        if self._v == 1:
            return String("probe-refused")
        return String("recovered")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the change, as Rust's `Debug` does."""
        if self._v == 0:
            writer.write("HeldBack")
        elif self._v == 1:
            writer.write("ProbeRefused")
        else:
            writer.write("Recovered")


@fieldwise_init
struct RefusedStart(Copyable, Equatable, Movable):
    """A start an agent refused, as `start_refused` was told of it."""

    var host: HostId
    """The host whose agent refused the start."""
    var code: String
    """The refusal code the agent gave; `none` when it gave none."""

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.code == other.code


@fieldwise_init
struct StartedJob(Copyable, Equatable, Movable):
    """A job that first reached running, as `job_started` was told of it."""

    var os: Optional[Os]
    """The operating system the host reported; nothing for one that reported
    none the server knows."""
    var took_ns: UInt64
    """How long after its placement it was first listed running."""

    def __eq__(self, other: Self) -> Bool:
        if self.took_ns != other.took_ns:
            return False
        if Bool(self.os) != Bool(other.os):
            return False
        return not self.os or self.os.value() == other.os.value()


@fieldwise_init
struct StreakTold(Copyable, Equatable, Movable):
    """A change of a host's start streak, as `host_start_streak` was told of
    it."""

    var host: HostId
    """The host whose streak changed."""
    var change: StreakChange
    """What changed."""

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.change == other.change


@fieldwise_init
struct OrphanTold(Copyable, Equatable, Movable):
    """What a beat told of the jobs its host listed that the store holds no
    record of: the jobs found (`unknown_jobs_found`) or a listing guarded
    (`unknown_listing_guarded`)."""

    var host: HostId
    """The host that listed them."""
    var guarded: Bool
    """True for a listing guarded; false for jobs found."""
    var count: Int
    """The jobs found; 0 for a listing guarded."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host == other.host
            and self.guarded == other.guarded
            and self.count == other.count
        )


struct _Cells(Movable):
    """What a `PassMetrics` keeps, shared by its copies, and the lock over it."""

    var mutex: SpinMutex
    var lost: Int
    var exhausted: Int
    var retried: List[RetryOutcome]
    var failures: List[StartFailure]
    var refused: List[RefusedStart]
    var started: List[StartedJob]
    var brake_passes: Int
    var brake_hosts: Int
    var store_write_failures: Int
    var pass_took: List[UInt64]
    var ended: List[JobRecord]
    var streaks: List[StreakTold]
    var orphans: List[OrphanTold]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.lost = 0
        self.exhausted = 0
        self.retried = List[RetryOutcome]()
        self.failures = List[StartFailure]()
        self.refused = List[RefusedStart]()
        self.started = List[StartedJob]()
        self.brake_passes = 0
        self.brake_hosts = 0
        self.store_write_failures = 0
        self.pass_took = List[UInt64]()
        self.ended = List[JobRecord]()
        self.streaks = List[StreakTold]()
        self.orphans = List[OrphanTold]()


struct PassMetrics(Copyable, Movable):
    """The sink the server's passes tell of what they count, and the record of
    what they told. A copy is a handle on the same record."""

    var _cells: ArcPointer[_Cells]

    def __init__(out self):
        """A sink with nothing told: `NoMetrics` when nobody reads it."""
        self._cells = ArcPointer[_Cells](_Cells())

    # --- what the passes tell ------------------------------------------------

    def job_lost(self):
        """A job was lost."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.lost += 1
        cells.mutex.unlock()

    def attempts_exhausted(self):
        """A job ended in a way that retries while its retry policy had no
        attempt left."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.exhausted += 1
        cells.mutex.unlock()

    def job_retried(self, outcome: RetryOutcome):
        """An attempt of a job ended as `outcome` says and the job's next
        attempt was queued."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.retried.append(outcome)
        cells.mutex.unlock()

    def start_failed(self, failure: StartFailure):
        """A job failed to start, for `failure`."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.failures.append(failure)
        cells.mutex.unlock()

    def start_refused(self, host: HostId, code: String):
        """The agent of `host` refused a job's start with the refusal code
        `code`, or with none (`code` is then `none`)."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.refused.append(RefusedStart(host.copy(), code.copy()))
        cells.mutex.unlock()

    def job_started(self, os: Optional[Os], took_ns: UInt64):
        """A job first reached running on a host that reported `os` (nothing
        for one that reported no operating system the server knows),
        `took_ns` after its placement."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.started.append(StartedJob(os.copy(), took_ns))
        cells.mutex.unlock()

    def absent_brake(self, held: Int):
        """A job pass's brake on mass absence held `held` hosts, 0 when it did
        not hold: a pass that held is counted, and the gauge is set to
        `held` either way."""
        ref cells = self._cells[]
        cells.mutex.lock()
        if held > 0:
            cells.brake_passes += 1
        cells.brake_hosts = held
        cells.mutex.unlock()

    def store_write_failed(self):
        """A pass the server made over the job tables failed, so its write did
        not commit."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.store_write_failures += 1
        cells.mutex.unlock()

    def job_pass_took(self, took_ns: UInt64):
        """A job pass took `took_ns`."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.pass_took.append(took_ns)
        cells.mutex.unlock()

    def job_ended(self, job: JobRecord):
        """A commit of the job store ended `job`, as the record it wrote
        says."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.ended.append(job.copy())
        cells.mutex.unlock()

    def host_start_streak(self, host: HostId, change: StreakChange):
        """`host`'s start streak changed as `change` says."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.streaks.append(StreakTold(host.copy(), change))
        cells.mutex.unlock()

    def unknown_jobs_found(self, host: HostId, count: Int):
        """A beat of `host` listed `count` jobs the store holds no record of
        that its row did not hold as orphans yet."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.orphans.append(OrphanTold(host.copy(), False, count))
        cells.mutex.unlock()

    def unknown_listing_guarded(self, host: HostId):
        """A beat of `host` listed more jobs the store holds no record of than
        it knows, so the host was told to stop nothing but an operator's
        orphans."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.orphans.append(OrphanTold(host.copy(), True, 0))
        cells.mutex.unlock()

    # --- what was told -------------------------------------------------------

    def lost(self) -> Int:
        """How many jobs were told lost."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.lost
        cells.mutex.unlock()
        return out

    def exhausted(self) -> Int:
        """How many ends were told as attempts exhausted."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.exhausted
        cells.mutex.unlock()
        return out

    def retried(self) -> List[RetryOutcome]:
        """The retries told, oldest first."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.retried.copy()
        cells.mutex.unlock()
        return out^

    def retried_count(self, outcome: RetryOutcome) -> Int:
        """How many retries were told as `outcome`."""
        var count = 0
        var told = self.retried()
        for i in range(len(told)):
            if told[i] == outcome:
                count += 1
        return count

    def failures(self) -> List[StartFailure]:
        """The start failures told, oldest first."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.failures.copy()
        cells.mutex.unlock()
        return out^

    def refused(self) -> List[RefusedStart]:
        """The refused starts told, oldest first."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.refused.copy()
        cells.mutex.unlock()
        return out^

    def started(self) -> List[StartedJob]:
        """The jobs told as first running, oldest first."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.started.copy()
        cells.mutex.unlock()
        return out^

    def brake_passes(self) -> Int:
        """The job passes the brake held."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.brake_passes
        cells.mutex.unlock()
        return out

    def brake_hosts(self) -> Int:
        """The hosts the brake held at the last job pass, 0 while it does not
        hold."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.brake_hosts
        cells.mutex.unlock()
        return out

    def store_write_failures(self) -> Int:
        """How many passes were told their write failed."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.store_write_failures
        cells.mutex.unlock()
        return out

    def pass_times(self) -> List[UInt64]:
        """The times the job passes took, in nanoseconds, oldest first."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.pass_took.copy()
        cells.mutex.unlock()
        return out^

    def ended(self) -> List[JobRecord]:
        """The jobs told as ended, oldest first."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.ended.copy()
        cells.mutex.unlock()
        return out^

    def streaks(self) -> List[StreakTold]:
        """The changes of start streaks told, oldest first."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.streaks.copy()
        cells.mutex.unlock()
        return out^

    def orphans(self) -> List[OrphanTold]:
        """What was told of unknown jobs, oldest first."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.orphans.copy()
        cells.mutex.unlock()
        return out^

    def take_orphans(self) -> List[OrphanTold]:
        """What was told of unknown jobs, oldest first, and the list emptied:
        the next call answers only what was told after this one."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.orphans.copy()
        cells.orphans = List[OrphanTold]()
        cells.mutex.unlock()
        return out^
