# =============================================================================
# job.mojo: one job the lifecycle holds, keyed by job id, from its admission
# until its container and scratch are gone, its checks passed and its result
# acknowledged.
#
# The port of `Job`, `Stage`, `Cause` and `outcome` of
# crates/js-agent/src/lifecycle/machine/job.rs, and of the taint constructors
# of the same file.
#
# Differences from Rust: no `Preparing` stage. This step's runtime creates and
# starts a container in one call, so a job is `Running` from its admission; the
# image prefetch, the asynchronous create and the input assembly that a
# waiting job sits in come with the runtimes of steps J17 to J20, and with
# them the silence's end of a waiting start. The telemetry a job carries in
# Rust (series, sizing, cgroup, timelines, logs report) arrives with the
# collectors that read it.
# =============================================================================

from js_wire import (
    HeldJob,
    HeldState,
    Isolation,
    JobResult,
    JobUsage,
    Outcome,
    RunResult,
    Taint,
)
from js_wire.refusal import HOST_STOP, SILENCE_STOP

from .codes import REASON_CLEANUP_FAILED, REASON_HOST_JOB, REASON_RESIDUE, REASON_UNCHECKED
from .checks import CheckFinding
from .event import Event
from .runtime import Exit, RunHandle


struct Stage(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Where a job is: running, its container being removed, its scratch
    being removed, its checks being run, blocked by a check that found
    something, or freed."""

    var _v: UInt8

    comptime Running = Stage(_v=0)
    """Its container runs (or ran and is not polled yet)."""
    comptime Removing = Stage(_v=1)
    """It ended; its container is being removed."""
    comptime Scratch = Stage(_v=2)
    """Its container is gone; its scratch is being removed."""
    comptime Checks = Stage(_v=3)
    """Its scratch is gone; the post-job checks are owed."""
    comptime Blocked = Stage(_v=4)
    """A check found something: its slot is quarantined until the taint
    clears."""
    comptime Freed = Stage(_v=5)
    """Its cleanup passed and its slot is free; it is listed until its result
    is acknowledged."""

    def __init__(out self, *, _v: UInt8):
        """The stage of the given byte."""
        self._v = _v

    def cleaning(self) -> Bool:
        """Whether the job is in its cleanup: removing, scratch or checks."""
        return self._v >= 1 and self._v <= 3

    def name(self) -> StaticString:
        """The stage's name."""
        if self._v == 0:
            return "running"
        elif self._v == 1:
            return "removing"
        elif self._v == 2:
            return "scratch"
        elif self._v == 3:
            return "checks"
        elif self._v == 4:
            return "blocked"
        return "freed"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name."""
        writer.write(self.name())


struct Cause(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Why the agent stops a job: the server stopped it, its wall time ran
    out, the server was silent past the job bound, or the agent is ending."""

    var _v: UInt8

    comptime Stopped = Cause(_v=0)
    """The server stopped it."""
    comptime TimedOut = Cause(_v=1)
    """It ran past its wall time."""
    comptime Silenced = Cause(_v=2)
    """The server was silent past the job bound."""
    comptime Withdrawn = Cause(_v=3)
    """The agent is ending (a drain past its wait, or a wind-down)."""

    def __init__(out self, *, _v: UInt8):
        """The cause of the given byte."""
        self._v = _v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


def cause_detail(cause: Optional[Cause]) -> Optional[String]:
    """The result's `detail` for a job the agent stopped: `silence-stop` and
    `host-stop` say the host's end; a stop and a timeout say nothing."""
    if not cause:
        return None
    if cause.value() == Cause.Silenced:
        return String(SILENCE_STOP)
    if cause.value() == Cause.Withdrawn:
        return String(HOST_STOP)
    return None


@fieldwise_init
struct Ending(ImplicitlyCopyable, Copyable, Movable):
    """How a job ended, as its result says: the outcome and the exit status."""

    # The outcome.
    var outcome: Outcome
    # The exit status, when the job exited by itself.
    var exit_code: Optional[Int32]


def outcome(cause: Optional[Cause], exit: Optional[Exit]) -> Ending:
    """How a job ended, in this order: a timeout; any other cause, a kill; an
    OOM kill; a zero exit, success; any other exit, a failure; a container
    gone with no exit, a failure with no status."""
    if cause:
        if cause.value() == Cause.TimedOut:
            return Ending(Outcome.TimedOut, None)
        return Ending(Outcome.Killed, None)
    if not exit:
        return Ending(Outcome.Failed, None)
    var e = exit.value()
    if e.oom_killed:
        return Ending(Outcome.OutOfMemory, e.code)
    if e.code == 0:
        return Ending(Outcome.Succeeded, Int32(0))
    return Ending(Outcome.Failed, e.code)


def host_taint(run_id: String) -> Taint:
    """The taint of a job that may change the host."""
    return Taint(String(REASON_HOST_JOB), run_id.copy(), None)


def cleanup_taint(run_id: Optional[String], check: StaticString) -> Taint:
    """The taint of a cleanup step that failed."""
    return Taint(String(REASON_CLEANUP_FAILED), run_id.copy(), String(check))


def check_taint(run_id: Optional[String], finding: CheckFinding) -> Taint:
    """The taint of a post-job check that found something."""
    var reason = REASON_RESIDUE if finding.residue else REASON_UNCHECKED
    return Taint(String(reason), run_id.copy(), finding.code.copy())


@fieldwise_init
struct Booking(Copyable, Movable):
    """What a job booked of the host."""

    # Thousandths of a CPU core.
    var cpu_millis: UInt64
    # Memory, in bytes.
    var memory_bytes: UInt64
    # Scratch disk, in bytes.
    var disk_bytes: UInt64
    # The GPU indices it holds.
    var gpus: List[UInt32]

    def holds_gpu(self, index: UInt32) -> Bool:
        """Whether the job holds GPU `index`."""
        for gpu in self.gpus:
            if gpu == index:
                return True
        return False


struct Job(Copyable, Movable):
    """One job the lifecycle holds."""

    # The job's id (the run id).
    var run_id: String
    # The allocation it was started under (the lease id).
    var lease_id: String
    # What it booked.
    var booking: Booking
    # The slot it holds, when it holds one (a refused start holds none).
    var slot: Optional[UInt32]
    # When its wall time runs out, on the lifecycle's clock.
    var deadline_ms: UInt64
    # Where it is.
    var stage: Stage
    # Its container, while it has one.
    var handle: Optional[RunHandle]
    # Why the agent stops it; the first cause wins.
    var cause: Optional[Cause]
    # Whether the stop reached the runtime.
    var stop_sent: Bool
    # Whether it may change the host.
    var host: Bool
    # Whether the record of its owed checks is written.
    var owed: Bool
    # Its result, once it ended, until a verdict the agent knows drops it.
    var result: Optional[RunResult]
    # What it used, when the runtime could read it.
    var usage: Optional[JobUsage]
    # The code of an input the host provides that failed while it ran.
    var input_failure: Optional[String]
    # Whether the kernel's OOM killer ended it for the host's memory.
    var host_memory: Bool
    # The finding codes noted for it, each once.
    var findings: List[String]
    # Whether it was taken over from an earlier process.
    var adopted: Bool

    def __init__(
        out self,
        var run_id: String,
        var lease_id: String,
        var booking: Booking,
        slot: Optional[UInt32],
        deadline_ms: UInt64,
        stage: Stage,
        var handle: Optional[RunHandle],
        host: Bool,
    ):
        """A job of the given parts, with no cause, result or finding."""
        self.run_id = run_id^
        self.lease_id = lease_id^
        self.booking = booking^
        self.slot = slot
        self.deadline_ms = deadline_ms
        self.stage = stage
        self.handle = handle^
        self.cause = None
        self.stop_sent = False
        self.host = host
        self.owed = False
        self.result = None
        self.usage = None
        self.input_failure = None
        self.host_memory = False
        self.findings = List[String]()
        self.adopted = False

    def report(self, ending: Ending, detail: Optional[String]) -> RunResult:
        """The job's result for `ending`, with `detail`."""
        return RunResult(self.run_id.copy(), self.lease_id.copy(), ending.outcome, ending.exit_code, detail.copy(), None)

    def note(mut self, code: String, var message: String, mut events: List[Event]):
        """Records the finding `code` for this job, once per code."""
        for known in self.findings:
            if known == code:
                return
        self.findings.append(code.copy())
        events.append(Event.finding(self.run_id.copy(), code.copy(), message^))

    def request_stop_for(mut self, cause: Cause) -> Bool:
        """Asks the job to stop for `cause` (the first cause asked is kept).
        True when the job is live, so the stop will reach it."""
        var live = self.stage == Stage.Running
        if live and not self.cause:
            self.cause = cause
        return live

    def held_state(self) -> HeldState:
        """Where the heartbeat says the job is: running, or exited and not
        acknowledged."""
        if self.stage == Stage.Running:
            return HeldState.Running
        return HeldState.ExitedUnacked

    def job_result(self) -> Optional[JobResult]:
        """The result as a heartbeat lists it, while the job has one."""
        if not self.result:
            return None
        var r = self.result.value().copy()
        return JobResult(
            r.run_id.copy(),
            r.lease_id.copy(),
            r.outcome,
            r.exit_code,
            r.detail.copy(),
            r.log_tail.copy(),
            None,
            self.input_failure.copy(),
            self.usage,
            None,
            None,
            self.host_memory,
        )

    def held_job(self) -> HeldJob:
        """The job as a heartbeat lists it."""
        return HeldJob(self.run_id.copy(), self.held_state(), self.job_result(), None)
