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
# `&dyn MetricsSink`. A `PassMetrics` forwards every event to a `Recorder`
# (js_server_metrics), which the `/metrics` text is written from. A
# `PassMetrics()` also records each event it is told of, in the order told, and
# keeps them for the readers (`lost`, `retried`, `failures`, ...): a test reads
# what a pass counted. A `PassMetrics.serving(recorder)` forwards only and keeps
# no list, so a server that runs for long holds counters and nothing that grows.
# A copy of a `PassMetrics` is a handle on the same record, as a copy of
# `PlaceLog` is.
#
# Differences from the Rust code:
# - `MetricsSink` is a trait object in Rust, with a no-op default for most of
#   its methods and the implementations `NoMetrics`, `Recorder` and the
#   recording sinks of the tests. Mojo has no trait object, so there is one
#   concrete type: a pass that has nothing to tell its counts to is given a
#   `PassMetrics()` that nobody reads, which is `NoMetrics`.
# - Durations are nanoseconds (`took_ns`).
# - The sink forwards to the port's `Recorder` and, unless it was made with
#   `serving`, also keeps the events themselves for the tests. The brake keeps
#   the two numbers `js_absent_brake_passes_total` and `js_absent_brake_hosts`
#   hold (`brake_passes`, `brake_hosts`).
# - `job_ended` works out the labels of the end from the job's record
#   (`end_labels`, `memory_labels` of ends.rs) and tells the recorder those.
#   Rust's `counting_ends` makes the job store call it at each commit that ends
#   a job; the Mojo job store keeps the ends in an `EndRecorder`
#   (`JobStore.tell_ends`), and `count_ends` takes them from it into the
#   recorder.
# - The methods of the trait that the passes of this package never call are
#   told to the recorder directly, by the code that makes them (the job
#   service, the agent service, the scaler's shell and the delivery of
#   callbacks hold the `Recorder` the server's `PassMetrics` forwards to).
# - `RetryOutcome` and `StreakChange` are in js_server_metrics and are
#   re-exported here.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from js_jobs import EndRecorder, JobRecord, JobState, ResultReason, StartFailure
from js_server_metrics import MemoryEnd, Recorder, RetryOutcome, StreakChange
from js_server_metrics.recorder_cells import failure_codes
from js_types import HostId, Os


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
    var keep: Bool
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

    def __init__(out self, keep: Bool):
        self.mutex = SpinMutex()
        self.keep = keep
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
    var _recorder: Recorder

    def __init__(out self):
        """A sink with nothing told, that keeps what it is told for the tests
        to read and counts it into a recorder of its own: `NoMetrics` when
        nobody reads it."""
        self._cells = ArcPointer[_Cells](_Cells(True))
        self._recorder = Recorder()

    @staticmethod
    def serving(recorder: Recorder) -> PassMetrics:
        """A sink that counts into `recorder` and keeps no list of what it is
        told."""
        var out = PassMetrics()
        out._cells = ArcPointer[_Cells](_Cells(False))
        out._recorder = recorder.copy()
        return out^

    def recorder(self) -> Recorder:
        """The recorder this sink counts into (a handle on the same counters)."""
        return self._recorder.copy()

    # --- what the passes tell ------------------------------------------------

    def job_lost(self):
        """A job was lost."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.lost += 1
        cells.mutex.unlock()
        self._recorder.job_lost()

    def attempts_exhausted(self):
        """A job ended in a way that retries while its retry policy had no
        attempt left."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.exhausted += 1
        cells.mutex.unlock()
        self._recorder.attempts_exhausted()

    def job_retried(self, outcome: RetryOutcome):
        """An attempt of a job ended as `outcome` says and the job's next
        attempt was queued."""
        ref cells = self._cells[]
        cells.mutex.lock()
        if cells.keep:
            cells.retried.append(outcome)
        cells.mutex.unlock()
        self._recorder.job_retried(outcome)

    def start_failed(self, failure: StartFailure):
        """A job failed to start, for `failure`."""
        ref cells = self._cells[]
        cells.mutex.lock()
        if cells.keep:
            cells.failures.append(failure)
        cells.mutex.unlock()
        self._recorder.start_failed(failure_codes()[Int(failure.code())])

    def start_refused(self, host: HostId, code: String):
        """The agent of `host` refused a job's start with the refusal code
        `code`, or with none (`code` is then `none`)."""
        ref cells = self._cells[]
        cells.mutex.lock()
        if cells.keep:
            cells.refused.append(RefusedStart(host.copy(), code.copy()))
        cells.mutex.unlock()
        self._recorder.start_refused(host.as_str(), code)

    def job_started(self, os: Optional[Os], took_ns: UInt64):
        """A job first reached running on a host that reported `os` (nothing
        for one that reported no operating system the server knows),
        `took_ns` after its placement."""
        ref cells = self._cells[]
        cells.mutex.lock()
        if cells.keep:
            cells.started.append(StartedJob(os.copy(), took_ns))
        cells.mutex.unlock()
        self._recorder.job_started(os.copy(), took_ns)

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
        self._recorder.absent_brake(held)

    def store_write_failed(self):
        """A pass the server made over the job tables failed, so its write did
        not commit."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.store_write_failures += 1
        cells.mutex.unlock()
        self._recorder.store_write_failed()

    def job_pass_took(self, took_ns: UInt64):
        """A job pass took `took_ns`."""
        ref cells = self._cells[]
        cells.mutex.lock()
        if cells.keep:
            cells.pass_took.append(took_ns)
        cells.mutex.unlock()
        self._recorder.job_pass_took(took_ns)

    def job_ended(self, job: JobRecord):
        """A commit of the job store ended `job`, as the record it wrote
        says."""
        ref cells = self._cells[]
        cells.mutex.lock()
        if cells.keep:
            cells.ended.append(job.copy())
        cells.mutex.unlock()
        var labels = end_labels(job)
        self._recorder.job_ended(
            labels[0], labels[1], memory_end(job, ResultReason.HostMemory), memory_end(job, ResultReason.Memory)
        )

    def count_ends(self, ends: EndRecorder):
        """Counts, as `job_ended` does, each job the job store told `ends` it
        ended (`JobStore.tell_ends`) since the last call, and forgets them: the
        job store's own hook of Rust's `counting_ends`, which a scrape or a tick
        of the server calls, so that the recorder of the job store holds only
        the ends of one period."""
        var told = ends.take_told()
        for i in range(len(told)):
            self.job_ended(told[i])

    def host_start_streak(self, host: HostId, change: StreakChange):
        """`host`'s start streak changed as `change` says."""
        ref cells = self._cells[]
        cells.mutex.lock()
        if cells.keep:
            cells.streaks.append(StreakTold(host.copy(), change))
        cells.mutex.unlock()
        self._recorder.host_start_streak(host.as_str(), change)

    def unknown_jobs_found(self, host: HostId, count: Int):
        """A beat of `host` listed `count` jobs the store holds no record of
        that its row did not hold as orphans yet."""
        ref cells = self._cells[]
        cells.mutex.lock()
        if cells.keep:
            cells.orphans.append(OrphanTold(host.copy(), False, count))
        cells.mutex.unlock()
        self._recorder.unknown_jobs_found(host.as_str(), UInt64(count))

    def unknown_listing_guarded(self, host: HostId):
        """A beat of `host` listed more jobs the store holds no record of than
        it knows, so the host was told to stop nothing but an operator's
        orphans."""
        ref cells = self._cells[]
        cells.mutex.lock()
        if cells.keep:
            cells.orphans.append(OrphanTold(host.copy(), True, 0))
        cells.mutex.unlock()
        self._recorder.unknown_listing_guarded(host.as_str())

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


# --- the labels of an end (ends.rs) ------------------------------------------


def _reason_label(reason: ResultReason) -> String:
    """The reason label of a result's `reason`."""
    if reason == ResultReason.Exit:
        return String("exit")
    if reason == ResultReason.WallLimit:
        return String("wall-limit")
    if reason == ResultReason.Memory:
        return String("memory")
    if reason == ResultReason.Cancelled:
        return String("cancelled")
    if reason == ResultReason.InputFailed:
        return String("input-failed")
    return String("host-memory")


def end_labels(job: JobRecord) -> Tuple[String, String]:
    """The state and reason label `job`, which has ended, is counted under in
    `js_jobs_ended_total`: a job that failed to start by its start failure
    code, a lost job by whether its host was silent past the limit
    (`host-silent`) or read gone (`host-lost`), every other end by its
    result's reason."""
    if job.state.is_failed_to_start():
        return (String("failed-to-start"), failure_codes()[Int(job.state.failure().value().code())])
    if job.result:
        var state = String("failed")
        if job.state == JobState.Succeeded:
            state = String("succeeded")
        elif job.state == JobState.Cancelled:
            state = String("cancelled")
        return (state^, _reason_label(job.result.value().reason))
    if job.lost_cause:
        return (String("lost"), String("host-silent"))
    return (String("lost"), String("host-lost"))


def memory_end(job: JobRecord, reason: ResultReason) -> MemoryEnd:
    """How `job`, which has ended, came out of the kernel kills of the kind
    that leaves `reason` on an attempt: `Final` when its result's reason is
    that kill's, else, when an attempt that kill ended was run again,
    `RetriedSucceeded` for a job that succeeded and `RetriedFailed` for any
    other end; `Never` for a kind it did not meet."""
    if job.result and job.result.value().reason == reason:
        return MemoryEnd.Final
    var history = job.attempt.history()
    var retried = False
    for i in range(len(history)):
        if history[i].retried and history[i].end.reason and history[i].end.reason.value() == reason:
            retried = True
            break
    if not retried:
        return MemoryEnd.Never
    if job.state == JobState.Succeeded:
        return MemoryEnd.RetriedSucceeded
    return MemoryEnd.RetriedFailed
