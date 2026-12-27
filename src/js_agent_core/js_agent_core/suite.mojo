# =============================================================================
# suite.mojo: the agent-suite harness over the lifecycle and the fake runtime:
# the scenarios of docs/design/agent-suite.md drive an agent through it as a
# server would (starts, stops, verdicts, heartbeats, a dropped connection, a
# restart), and read back what the server would see.
#
# The port of the adapter of crates/js-agent/tests/js_agent_suite.rs and of
# the scenario vocabulary of crates/js-agent-suite (`Delivery`, `Answer`,
# `Flaw`, `HostCheck`, `Cleanup`, `Observed`, `Notes`).
#
# The harness drives the `Lifecycle` on the test's thread (the worker's thread
# is tested apart, in test_worker_*), so every scenario is deterministic: the
# clock is a manual clock that starts at `BASE_MS`, and after each delivery
# the lifecycle takes `SETTLE_STEPS` steps.
#
# - A delivery on a dropped connection is `Lost` and reaches nothing.
# - A heartbeat counts, for each held job with a result, one send of that
#   result, and one report of a pending taint; then the server's default
#   answer is applied (naming the whole-node lease when the host is held).
#   `complete`, `fail`, `reconnect` and `restart` end with one heartbeat; the
#   other deliveries send none.
# - A restart makes a new lifecycle over the same fake runtime and state root.
# =============================================================================

from clock import ManualClock

from js_types import TextMap
from js_wire import (
    Ack,
    BookedResources,
    Command,
    HeartbeatReply,
    HeldJob,
    HeldState,
    Isolation,
    JobResultAck,
    JobSpec,
    JobStartSpec,
    Limits,
    Mount,
    StartKind,
)
from js_wire.refusal import SILENCE_STOP

from .checks import CheckFinding
from .codes import CHECK_PROCESS_AS_JOB_USER, CHECK_PROCESSES_UNREADABLE
from .config import Config
from .contact import Contact, DEFAULT_SILENCE_STOP_MS
from .event import Event, EventKind
from .restart import adopt
from .fake import FakeChecks, FakeLifecycle, FakeRuntime, IMAGE, fresh_config

comptime BASE_MS: UInt64 = UInt64(1) << 40
"""Where the harness's clock starts, in milliseconds."""
comptime SETTLE_STEPS: Int = 3
"""The steps the lifecycle takes after each delivery."""
comptime DAY_MS: UInt64 = 86_400_000
"""A day, in milliseconds: the wall time of every start."""
comptime FAILED: Int32 = 1
"""The exit status of a job that fails."""


struct Delivery(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Whether a message reached the agent."""

    var _v: UInt8

    comptime Delivered = Delivery(_v=0)
    """It reached the agent."""
    comptime Lost = Delivery(_v=1)
    """The connection was down."""

    def __init__(out self, *, _v: UInt8):
        """The delivery of the given byte."""
        self._v = _v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct Answer(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The server's verdict on a result."""

    var _v: UInt8

    comptime Accepted = Answer(_v=0)
    """Recorded."""
    comptime Duplicate = Answer(_v=1)
    """Recorded before."""
    comptime Stale = Answer(_v=2)
    """For an attempt the server moved past."""
    comptime Mismatch = Answer(_v=3)
    """For an allocation the server holds differently."""
    comptime Unrecognised = Answer(_v=4)
    """A verdict the agent does not know."""

    def __init__(out self, *, _v: UInt8):
        """The answer of the given byte."""
        self._v = _v

    @staticmethod
    def known() -> List[Answer]:
        """Every verdict the agent knows."""
        return [Answer.Accepted, Answer.Duplicate, Answer.Stale, Answer.Mismatch]

    def name(self) -> StaticString:
        """The verdict's name."""
        if self._v == 0:
            return "Accepted"
        elif self._v == 1:
            return "Duplicate"
        elif self._v == 2:
            return "Stale"
        elif self._v == 3:
            return "Mismatch"
        return "Unrecognised"

    def ack(self) -> Ack:
        """The wire's verdict."""
        if self._v == 0:
            return Ack.Accepted
        elif self._v == 1:
            return Ack.Duplicate
        elif self._v == 2:
            return Ack.Stale
        elif self._v == 3:
            return Ack.Mismatch
        return Ack.Unknown

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct Flaw(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """A way a start is malformed or asks for what the host lacks."""

    var _v: UInt8

    comptime NoWallTime = Flaw(_v=0)
    """No wall time."""
    comptime UnstatedFence = Flaw(_v=1)
    """No allocation."""
    comptime VmWithoutBackend = Flaw(_v=2)
    """A VM on an agent that runs none."""
    comptime GpuOnGpulessShape = Flaw(_v=3)
    """A GPU on a host with none."""
    comptime MountOutsideRoots = Flaw(_v=4)
    """A mount of a root the agent does not serve."""
    comptime ReservedLabel = Flaw(_v=5)
    """A label in the agent's own namespace."""

    def __init__(out self, *, _v: UInt8):
        """The flaw of the given byte."""
        self._v = _v

    @staticmethod
    def all() -> List[Flaw]:
        """Every flaw."""
        return [
            Flaw.NoWallTime,
            Flaw.UnstatedFence,
            Flaw.VmWithoutBackend,
            Flaw.GpuOnGpulessShape,
            Flaw.MountOutsideRoots,
            Flaw.ReservedLabel,
        ]

    def name(self) -> StaticString:
        """The flaw's name."""
        if self._v == 0:
            return "NoWallTime"
        elif self._v == 1:
            return "UnstatedFence"
        elif self._v == 2:
            return "VmWithoutBackend"
        elif self._v == 3:
            return "GpuOnGpulessShape"
        elif self._v == 4:
            return "MountOutsideRoots"
        return "ReservedLabel"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct HostCheck(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What a post-job check of the host can find."""

    var _v: UInt8

    comptime Residue = HostCheck(_v=0)
    """A process of the job's user is left."""
    comptime Unchecked = HostCheck(_v=1)
    """The check could not read the processes."""

    def __init__(out self, *, _v: UInt8):
        """The check of the given byte."""
        self._v = _v

    @staticmethod
    def all() -> List[HostCheck]:
        """Every finding."""
        return [HostCheck.Residue, HostCheck.Unchecked]

    def name(self) -> StaticString:
        """The finding's name."""
        if self._v == 0:
            return "Residue"
        return "Unchecked"

    def finding(self) -> CheckFinding:
        """The check hook's finding."""
        if self._v == 0:
            return CheckFinding.found_residue(String(CHECK_PROCESS_AS_JOB_USER), "a process of the job's user is left")
        return CheckFinding.found_unchecked(String(CHECK_PROCESSES_UNREADABLE), "the processes cannot be read")

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct Cleanup(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """A step of a run's cleanup the server can tell apart."""

    var _v: UInt8

    comptime ContainerGone = Cleanup(_v=0)
    """The container was removed."""
    comptime ScratchGone = Cleanup(_v=1)
    """The scratch directory was removed."""
    comptime SlotFreed = Cleanup(_v=2)
    """The slot was freed."""

    def __init__(out self, *, _v: UInt8):
        """The step of the given byte."""
        self._v = _v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


def _count(list: List[String], value: String) -> Int:
    var n = 0
    for item in list:
        if item == value:
            n += 1
    return n


struct Observed(Copyable, Movable):
    """What the server has seen of the agent."""

    # The jobs the agent lists.
    var jobs: List[HeldJob]
    # One entry per result sent, by job id.
    var sent: List[String]
    # The job ids the agent refused.
    var refused: List[String]
    # Every event the lifecycle reported.
    var events: List[Event]
    # The containers created, one entry per launch, by job id.
    var created: List[String]
    # Whether the host is tainted.
    var tainted: Bool
    # How many heartbeats reported the taint.
    var taint_reports: Int

    def __init__(
        out self,
        var jobs: List[HeldJob],
        var sent: List[String],
        var refused: List[String],
        var events: List[Event],
        var created: List[String],
        tainted: Bool,
        taint_reports: Int,
    ):
        """What was seen, of the given parts."""
        self.jobs = jobs^
        self.sent = sent^
        self.refused = refused^
        self.events = events^
        self.created = created^
        self.tainted = tainted
        self.taint_reports = taint_reports

    def launches_of(self, job_id: String) -> Int:
        """How many times the job was launched."""
        return _count(self.created, job_id)

    def is_running(self, job_id: String) -> Bool:
        """Whether the agent lists the job as running."""
        for job in self.jobs:
            if job.job_id == job_id and job.state == HeldState.Running:
                return True
        return False

    def is_fenced(self, job_id: String) -> Bool:
        """Whether the job's result says the silence ended it."""
        for job in self.jobs:
            if job.job_id == job_id and job.result and job.result.value().detail.or_else(String()) == SILENCE_STOP:
                return True
        return False

    def is_refused(self, job_id: String) -> Bool:
        """Whether the agent refused a start of the job."""
        return _count(self.refused, job_id) > 0

    def has_usage(self, job_id: String) -> Bool:
        """Whether the job's listed result carries its usage."""
        for job in self.jobs:
            if job.job_id == job_id and job.result and job.result.value().usage:
                return True
        return False

    def has_finding(self, job_id: String) -> Bool:
        """Whether a finding was reported for the job."""
        for event in self.events:
            if event.kind == EventKind.Finding and event.run_id == job_id:
                return True
        return False

    def sends(self, job_id: String) -> Int:
        """How many heartbeats carried the job's result."""
        return _count(self.sent, job_id)

    def sent_is(self, job_id: String, count: Int) -> Bool:
        """Whether the job's result was sent `count` times."""
        return self.sends(job_id) == count

    def cleanup_of(self, job_id: String) -> List[Cleanup]:
        """The job's cleanup steps, in order."""
        var steps = List[Cleanup]()
        for event in self.events:
            if event.run_id != job_id:
                continue
            if event.kind == EventKind.ContainerRemoved:
                steps.append(Cleanup.ContainerGone)
            elif event.kind == EventKind.ScratchRemoved:
                steps.append(Cleanup.ScratchGone)
            elif event.kind == EventKind.SlotFreed:
                steps.append(Cleanup.SlotFreed)
        return steps^


struct Notes(Movable):
    """The expectations of a scenario: each that fails is noted, and the
    verdict raises naming them all."""

    var _failed: List[String]

    def __init__(out self):
        """No expectation yet."""
        self._failed = List[String]()

    def expect(mut self, holds: Bool, var text: String):
        """Notes `text` when `holds` is false."""
        if not holds:
            self._failed.append(text^)

    def verdict(self) raises:
        """Raises naming every expectation that failed."""
        if len(self._failed) == 0:
            return
        var text = String("the scenario failed:")
        for line in self._failed:
            text += "\n  " + line
        raise Error(text)


struct SuiteAgent(Movable):
    """An agent over the fake runtime, driven as a server would drive it."""

    var fake: FakeRuntime
    var checks: FakeChecks
    var clock: ManualClock
    var config: Config
    var _contact: Contact
    var life: FakeLifecycle
    var connected: Bool
    var whole: Optional[String]
    var sent: List[String]
    var refused: List[String]
    var events: List[Event]
    var taint_reports: Int

    def __init__(out self) raises:
        """A fresh agent, connected, holding nothing."""
        self.fake = FakeRuntime()
        self.checks = FakeChecks()
        self.clock = ManualClock(start_ns=BASE_MS * 1_000_000)
        self.config = fresh_config()
        self._contact = Contact()
        var events = List[Event]()
        self.life = Self._boot(self.config, self.fake, self.checks, self.clock, self._contact, events)
        self.connected = True
        self.whole = None
        self.sent = List[String]()
        self.refused = List[String]()
        self.events = events^
        self.taint_reports = 0

    @staticmethod
    def _boot(
        config: Config, fake: FakeRuntime, checks: FakeChecks, clock: ManualClock, contact: Contact, mut events: List[Event]
    ) raises -> FakeLifecycle:
        var life = adopt(config.copy(), fake.copy(), checks.copy(), clock.copy(), events)
        life.stop_on_silence(DEFAULT_SILENCE_STOP_MS, contact.copy())
        return life^

    # ---- the clock ----------------------------------------------------------

    def fence_window(self) -> Optional[UInt64]:
        """The agent's silence bound, in milliseconds."""
        return DEFAULT_SILENCE_STOP_MS

    def now(self) -> UInt64:
        """The harness's time, in milliseconds from its start."""
        return self.clock.now_ns() // 1_000_000 - BASE_MS

    def advance(mut self, ms: UInt64):
        """Moves the clock on by `ms` and lets the lifecycle settle."""
        self.clock.advance_ns(ms * 1_000_000)
        self._settle()

    # ---- the connection -----------------------------------------------------

    def contact(self):
        """The server is heard now."""
        self._contact.heard(self.life.now_ms())

    def disconnect(mut self):
        """Drops the connection."""
        self.connected = False

    def reconnect(mut self):
        """Brings the connection back; its first heartbeat follows."""
        self.connected = True
        self.heartbeat()

    def heartbeat(mut self):
        """One heartbeat and the server's default answer, when connected."""
        if not self.connected:
            return
        for job in self.life.held_jobs():
            if job.result:
                self.sent.append(job.job_id.copy())
        if self.life.pending_taint():
            self.taint_reports += 1
        self._contact.heard(self.life.now_ms())
        _ = self._deliver(HeartbeatReply())

    # ---- deliveries ---------------------------------------------------------

    def _settle(mut self):
        for _ in range(SETTLE_STEPS):
            self._note(self.life.step())

    def _note(mut self, var events: List[Event]):
        for event in events:
            if event.kind == EventKind.Refused:
                self.refused.append(event.run_id.copy())
            self.events.append(event.copy())

    def _deliver(mut self, var reply: HeartbeatReply) -> Delivery:
        if not self.connected:
            return Delivery.Lost
        reply.exclusive = self.whole.copy()
        var events = self.life.apply(reply)
        for event in events:
            if event.kind == EventKind.Invalid and event.index < len(reply.commands):
                ref command = reply.commands[event.index]
                if command.is_job_start():
                    self.refused.append(command.start.value().job_id.copy())
                else:
                    self.refused.append(command.job_id.copy())
        self._note(events^)
        self._settle()
        return Delivery.Delivered

    def _deliver_spec(mut self, var spec: JobSpec) -> Delivery:
        if not self.connected:
            return Delivery.Lost
        self._note(self.life.start_spec(spec))
        self._settle()
        return Delivery.Delivered

    def _command(mut self, var command: Command) -> Delivery:
        var commands = List[Command]()
        commands.append(command^)
        return self._deliver(HeartbeatReply(commands=commands^))

    @staticmethod
    def _spec(job_id: String, var lease_id: String) -> JobSpec:
        return JobSpec(
            job_id.copy(),
            lease_id^,
            Limits(1000, UInt64(1) << 30, None, None, DAY_MS),
            image=String(IMAGE),
        )

    @staticmethod
    def _job_start(job_id: String, allocation_id: String) -> JobStartSpec:
        return JobStartSpec(
            job_id.copy(),
            allocation_id.copy(),
            BookedResources(1000, UInt64(1) << 30),
            DAY_MS,
            image=String(IMAGE),
        )

    def start(mut self, job_id: String) -> Delivery:
        """Starts `job_id` under the lease `lease-<job_id>`."""
        return self._deliver_spec(Self._spec(job_id, "lease-" + job_id))

    def start_fenced(mut self, job_id: String, allocation_id: String) -> Delivery:
        """Sends a `JobStart` of `job_id` under `allocation_id`."""
        return self._command(Command.job_start(Self._job_start(job_id, allocation_id)))

    def start_host(mut self, job_id: String) -> Delivery:
        """Starts `job_id` as a host job."""
        var spec = Self._spec(job_id, "lease-" + job_id)
        spec.isolation = Isolation.Host
        return self._deliver_spec(spec^)

    def start_whole(mut self, job_id: String) -> Delivery:
        """Starts `job_id` under the whole-node lease the host is held for."""
        var lease = self.whole.value().copy() if self.whole else String("whole")
        return self._deliver_spec(Self._spec(job_id, lease^))

    def start_flawed(mut self, job_id: String, flaw: Flaw) -> Delivery:
        """Sends a start of `job_id` with `flaw`."""
        var alloc = "lease-" + job_id
        if flaw == Flaw.NoWallTime:
            var start = Self._job_start(job_id, alloc)
            start.wall_ms = 0
            return self._command(Command.job_start(start^))
        if flaw == Flaw.UnstatedFence:
            return self._command(Command.job_start(Self._job_start(job_id, String())))
        if flaw == Flaw.VmWithoutBackend:
            var start = Self._job_start(job_id, alloc)
            start.kind = StartKind.Vm
            return self._command(Command.job_start(start^))
        if flaw == Flaw.GpuOnGpulessShape:
            var start = Self._job_start(job_id, alloc)
            start.booked.gpu_indices = [UInt32(0)]
            return self._command(Command.job_start(start^))
        var spec = Self._spec(job_id, alloc^)
        if flaw == Flaw.MountOutsideRoots:
            spec.mounts.append(Mount("data", "input", True))
            return self._deliver_spec(spec^)
        _ = spec.labels.insert("jobscheduler.dev/flaw", "set")
        if not self.connected:
            return Delivery.Lost
        # The wire's check stands between the server and the agent: a spec it
        # refuses never reaches the lifecycle (and the flaw makes it refuse).
        try:
            spec.validate()
        except:
            self.refused.append(job_id.copy())
        return Delivery.Delivered

    def cancel(mut self, job_id: String) -> Delivery:
        """Sends a `JobStop` of `job_id`."""
        return self._command(Command.job_stop(job_id.copy()))

    def ack(mut self, job_id: String) -> Delivery:
        """Accepts the result of `job_id`."""
        return self.answer(job_id, Answer.Accepted)

    def answer(mut self, job_id: String, answer: Answer) -> Delivery:
        """Answers the result of `job_id` with `answer`."""
        var acks = List[JobResultAck]()
        acks.append(JobResultAck(job_id.copy(), answer.ack()))
        return self._deliver(HeartbeatReply(job_acks=acks^))

    def ack_taint(mut self) -> Delivery:
        """Acknowledges the taint report."""
        return self._deliver(HeartbeatReply(taint_ack=True))

    def hold_whole(mut self, lease: String) -> Delivery:
        """Holds the host whole for `lease`, in this and every later answer."""
        self.whole = lease.copy()
        return self._deliver(HeartbeatReply())

    def whole_ready(mut self) -> Bool:
        """Whether the host is ready for its whole-node lease."""
        if not self.whole:
            return False
        var events = List[Event]()
        var ready = self.life.prepare(self.whole.value(), events).is_ready()
        self._note(events^)
        return ready

    # ---- the job's own end --------------------------------------------------

    def complete(mut self, job_id: String):
        """The job exits 0; the lifecycle settles and one heartbeat follows."""
        _ = self.fake.exit(job_id, 0)
        self._settle()
        self.heartbeat()

    def fail(mut self, job_id: String):
        """The job exits `FAILED`; the lifecycle settles and one heartbeat
        follows."""
        _ = self.fake.exit(job_id, FAILED)
        self._settle()
        self.heartbeat()

    def remove_fails(mut self, job_id: String):
        """Every removal of the container of `job_id` fails."""
        self.fake.stick(job_id)

    def check_finds(mut self, job_id: String, check: HostCheck):
        """The checks after `job_id` find `check`."""
        self.checks.find(job_id, check.finding())

    # ---- the agent ----------------------------------------------------------

    def consent_to_host_jobs(mut self) raises:
        """The operator consents to host jobs; the agent restarts with it."""
        self.config.allow_host_jobs = True
        self.restart()

    def restart(mut self) raises:
        """The agent restarts over the same runtime and state root; it
        settles and its first heartbeat follows."""
        var events = List[Event]()
        self.life = Self._boot(self.config, self.fake, self.checks, self.clock, self._contact, events)
        self._note(events^)
        self._settle()
        self.heartbeat()

    def observed(self) -> Observed:
        """What the server has seen."""
        return Observed(
            self.life.held_jobs(),
            self.sent.copy(),
            self.refused.copy(),
            self.events.copy(),
            self.fake.created(),
            self.life.is_tainted(),
            self.taint_reports,
        )
