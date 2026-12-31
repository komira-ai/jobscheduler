# =============================================================================
# fake.mojo: an in-memory container runtime and check hook for the tests of
# the lifecycle and its worker, and the helpers that boot them; and, for the
# tests of the session and the dispatch poller, a scripted transport and a
# jitter that always draws the same share; and, for the tests of a wait that
# another thread ends, a manual clock that marks one of its readings
# (`SeamClock`).
#
# The port of the fake runtime of crates/js-agent/tests/agent/support/
# (`FakeRuntime`, `FakeChecks`) and of the start helpers of the worker tests.
# Copies of a fake share one world, so a test keeps one copy and the
# lifecycle another. A test may hold every create at a gate, to fill the
# worker's queue while the lifecycle thread is busy: the waits on the gate
# are on signals, bounded by a hang guard on the machine's clock.
#
# A wait in this package reads its clock before it sleeps (komira's
# `Condvar.wait_until` does, and so do the waits built on it). A `SeamClock`
# tells the test when the code under test took a given reading, so another
# thread acts only once the wait is under way, and can hold that reading
# until the test lets it go, so the other thread acts at that point of the
# wait and nowhere else.
# =============================================================================

from std.memory import ArcPointer
from std.os.path import realpath
from std.tempfile import mkdtemp

from clock import Clock, ManualClock, MonotonicClock
from sync import Condvar, SpinMutex

from js_types import TextMap
from js_wire import BookedResources, Command, HeartbeatReply, JobStartSpec, JobUsage, LogTail

from .checks import CheckFinding, CheckHook
from .config import Capacity, Config, MountRoots, ScratchRoot
from .contact import Contact, DEFAULT_SILENCE_STOP_MS
from .event import Event
from .lifecycle import Lifecycle
from .restart import adopt
from .runtime import Exit, Found, Refusal, RunHandle, RunSpec, Runtime, RuntimeError, Status, LABEL_RUN
from .backoff import Jitter
from .state_root import StateRoot
from .transport import Answer, Transport, body_of
from .worker import Worker

comptime IMAGE: StaticString = "busybox:1@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
"""The image of every fake start."""
comptime FAKE_GUARD_NS: UInt64 = 600_000_000_000
"""How long a wait on the create gate lasts on the machine's clock before it
gives up."""
comptime KILLED: Int32 = 137
"""The exit status of a container the fake stopped."""


def usage_of_fake() -> JobUsage:
    """What every fake container used: 1 MiB at peak and 1000 µs of CPU."""
    return JobUsage(UInt64(1) << 20, 1000, None, None, None, None, None)


struct _Box(Copyable, Movable):
    """One fake container."""

    var run_id: String
    var labels: TextMap
    var status: Status
    var never_started: Bool

    def __init__(out self, var run_id: String, var labels: TextMap):
        self.run_id = run_id^
        self.labels = labels^
        self.status = Status.running()
        self.never_started = False


struct _World(Movable):
    """The fake's state, under one lock."""

    var mutex: SpinMutex
    var entered_signal: Condvar
    var release_signal: Condvar
    var boxes: List[_Box]
    var created: List[String]
    var polls: List[String]
    var stuck: List[String]
    var failing: List[String]
    var gate: Bool
    var entered: Int

    def __init__(out self):
        self.mutex = SpinMutex()
        self.entered_signal = Condvar()
        self.release_signal = Condvar()
        self.boxes = List[_Box]()
        self.created = List[String]()
        self.polls = List[String]()
        self.stuck = List[String]()
        self.failing = List[String]()
        self.gate = False
        self.entered = 0


def _count(list: List[String], value: String) -> Int:
    var n = 0
    for item in list:
        if item == value:
            n += 1
    return n


def _run_of(id: RunHandle) -> String:
    """The run of a fake container's id (`c-<run>`)."""
    return String(id.id[byte=2:])


struct FakeRuntime(Runtime, Copyable, Movable):
    """A container runtime in memory: a create starts a container that runs
    until the test ends it or the lifecycle stops it."""

    var _world: ArcPointer[_World]

    def __init__(out self):
        """A runtime with no container."""
        self._world = ArcPointer[_World](_World())

    # ---- the test's side ----------------------------------------------------

    def hold_creates(self):
        """Holds every create at the gate until `release_creates`."""
        ref w = self._world[]
        w.mutex.lock()
        w.gate = True
        w.mutex.unlock()

    def release_creates(self):
        """Lets every held create through."""
        ref w = self._world[]
        w.mutex.lock()
        w.gate = False
        w.mutex.unlock()
        w.release_signal.notify()

    def wait_entered(self, count: Int) -> Bool:
        """Waits until `count` creates reached the gate; false past the hang
        guard."""
        var `guard` = MonotonicClock()
        var deadline = `guard`.now_ns() + FAKE_GUARD_NS
        ref w = self._world[]
        while True:
            w.mutex.lock()
            var entered = w.entered
            w.mutex.unlock()
            if entered >= count or not w.entered_signal.wait_until(`guard`, deadline):
                return entered >= count

    def launches(self, run_id: String) -> Int:
        """How many containers were created for `run_id`."""
        ref w = self._world[]
        w.mutex.lock()
        var n = _count(w.created, run_id)
        w.mutex.unlock()
        return n

    def created(self) -> List[String]:
        """The run of every container created, one entry per launch."""
        ref w = self._world[]
        w.mutex.lock()
        var out = w.created.copy()
        w.mutex.unlock()
        return out^

    def polls_of(self, run_id: String) -> Int:
        """How many times the container of `run_id` was polled."""
        ref w = self._world[]
        w.mutex.lock()
        var n = _count(w.polls, run_id)
        w.mutex.unlock()
        return n

    def alive(self) -> Int:
        """How many containers are there, ended or not."""
        ref w = self._world[]
        w.mutex.lock()
        var n = len(w.boxes)
        w.mutex.unlock()
        return n

    def running(self, run_id: String) -> Bool:
        """Whether the container of `run_id` runs."""
        ref w = self._world[]
        w.mutex.lock()
        var found = False
        for box in w.boxes:
            if box.run_id == run_id and box.status.is_running():
                found = True
        w.mutex.unlock()
        return found

    def exit(self, run_id: String, code: Int32) -> Bool:
        """Ends the running container of `run_id` with `code`; false when it
        does not run."""
        return self._end(run_id, Status.exited(Exit(code, False)))

    def vanish(self, run_id: String) -> Bool:
        """Takes the container of `run_id` away with no exit; false when it is
        not there."""
        ref w = self._world[]
        w.mutex.lock()
        var found = False
        for i in range(len(w.boxes)):
            if w.boxes[i].run_id == run_id:
                w.boxes[i].status = Status.gone()
                found = True
        w.mutex.unlock()
        return found

    def _end(self, run_id: String, status: Status) -> Bool:
        ref w = self._world[]
        w.mutex.lock()
        var found = False
        for i in range(len(w.boxes)):
            if w.boxes[i].run_id == run_id and w.boxes[i].status.is_running():
                w.boxes[i].status = status
                found = True
        w.mutex.unlock()
        return found

    def stick(self, run_id: String):
        """Makes every removal of the container of `run_id` fail."""
        ref w = self._world[]
        w.mutex.lock()
        w.stuck.append(run_id.copy())
        w.mutex.unlock()

    def unstick(self, run_id: String):
        """Lets the container of `run_id` be removed again."""
        ref w = self._world[]
        w.mutex.lock()
        var kept = List[String]()
        for id in w.stuck:
            if id != run_id:
                kept.append(id.copy())
        w.stuck = kept^
        w.mutex.unlock()

    def fail_on(self, op: StaticString, run_id: String):
        """Makes every call `op` (`create`, `poll`, `stop`, `logs` or
        `list`) for `run_id` fail (`list` ignores the run)."""
        ref w = self._world[]
        w.mutex.lock()
        w.failing.append(String(op) + ":" + run_id)
        w.mutex.unlock()

    def heal(self):
        """Lets every call succeed again."""
        ref w = self._world[]
        w.mutex.lock()
        w.failing = List[String]()
        w.mutex.unlock()

    def _fails(self, op: StaticString, run_id: String) -> Bool:
        ref w = self._world[]
        w.mutex.lock()
        var fails = _count(w.failing, String(op) + ":" + run_id) > 0
        w.mutex.unlock()
        return fails

    def plant(self, var found_labels: TextMap, run_id: String, exited: Bool, never_started: Bool = False):
        """Puts a container there as an earlier process would have left it:
        its id is `c-<run_id>`."""
        var box = _Box(run_id.copy(), found_labels^)
        box.never_started = never_started
        if exited:
            box.status = Status.exited(Exit(0, False))
        ref w = self._world[]
        w.mutex.lock()
        w.boxes.append(box^)
        w.mutex.unlock()

    # ---- the runtime --------------------------------------------------------

    def create_and_start(mut self, spec: RunSpec) raises RuntimeError -> RunHandle:
        """Creates and starts a container for `spec`, after the gate."""
        ref w = self._world[]
        var `guard` = MonotonicClock()
        var deadline = `guard`.now_ns() + FAKE_GUARD_NS
        var counted = False
        while True:
            w.mutex.lock()
            var held = w.gate
            if held and not counted:
                w.entered += 1
                counted = True
            w.mutex.unlock()
            if not held:
                break
            w.entered_signal.notify()
            if not w.release_signal.wait_until(`guard`, deadline):
                raise RuntimeError("the fake's gate was never opened")
        if self._fails("create", spec.run_id):
            raise RuntimeError("the fake cannot create " + spec.run_id)
        w.mutex.lock()
        w.created.append(spec.run_id.copy())
        w.boxes.append(_Box(spec.run_id.copy(), spec.labels.copy()))
        w.mutex.unlock()
        return RunHandle("c-" + spec.run_id)

    def poll(mut self, id: RunHandle) raises RuntimeError -> Status:
        """The container's status; gone when it is not there."""
        var run = _run_of(id)
        if self._fails("poll", run):
            raise RuntimeError("the fake cannot poll " + run)
        ref w = self._world[]
        w.mutex.lock()
        w.polls.append(run.copy())
        var status = Status.gone()
        for box in w.boxes:
            if box.run_id == run:
                status = box.status
        w.mutex.unlock()
        return status

    def stop(mut self, id: RunHandle, grace_ms: UInt64) raises RuntimeError:
        """Ends a running container as killed."""
        if self._fails("stop", _run_of(id)):
            raise RuntimeError("the fake cannot stop " + _run_of(id))
        _ = self._end(_run_of(id), Status.exited(Exit(KILLED, False)))

    def remove(mut self, id: RunHandle) raises RuntimeError:
        """Removes the container; one that is not there is removed."""
        var run = _run_of(id)
        ref w = self._world[]
        w.mutex.lock()
        var stuck = _count(w.stuck, run) > 0
        if not stuck:
            var kept = List[_Box]()
            for box in w.boxes:
                if box.run_id != run:
                    kept.append(box.copy())
            w.boxes = kept^
        w.mutex.unlock()
        if stuck:
            raise RuntimeError("the container of " + run + " is stuck")

    def list_labelled(mut self) raises RuntimeError -> List[Found]:
        """Every container, with its labels."""
        if self._fails("list", ""):
            raise RuntimeError("the fake cannot list")
        ref w = self._world[]
        w.mutex.lock()
        var out = List[Found]()
        for box in w.boxes:
            out.append(Found(RunHandle("c-" + box.run_id), box.labels.copy(), 0, box.never_started))
        w.mutex.unlock()
        return out^

    def usage(mut self, id: RunHandle) -> Optional[JobUsage]:
        """What the container used."""
        return usage_of_fake()

    def log_tail(mut self, id: RunHandle) raises RuntimeError -> Optional[LogTail]:
        """No log tail."""
        if self._fails("logs", _run_of(id)):
            raise RuntimeError("the fake cannot read the logs of " + _run_of(id))
        return None

    def supports_gpus(self) -> Bool:
        """The fake's containers use no GPU."""
        return False

    def check_vm(self, image: String) -> Optional[Refusal]:
        """The fake runs no VMs."""
        return Refusal("vm-unavailable", "this agent runs no VMs")


struct _Findings(Movable):
    var mutex: SpinMutex
    var runs: List[String]
    var findings: List[CheckFinding]
    var owes: Bool
    var restored: Optional[CheckFinding]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.runs = List[String]()
        self.findings = List[CheckFinding]()
        self.owes = True
        self.restored = None


struct FakeChecks(CheckHook, Copyable, Movable):
    """A check hook that finds what the test told it to, per run."""

    var _cell: ArcPointer[_Findings]

    def __init__(out self):
        """Checks that find nothing."""
        self._cell = ArcPointer[_Findings](_Findings())

    def find(self, run_id: String, var finding: CheckFinding):
        """Makes the checks after `run_id` find `finding`."""
        ref c = self._cell[]
        c.mutex.lock()
        c.runs.append(run_id.copy())
        c.findings.append(finding^)
        c.mutex.unlock()

    def run(mut self, run_id: String) -> Optional[CheckFinding]:
        """What the test told the checks after `run_id` to find."""
        ref c = self._cell[]
        c.mutex.lock()
        var out = Optional[CheckFinding]()
        for i in range(len(c.runs)):
            if c.runs[i] == run_id:
                out = c.findings[i].copy()
        c.mutex.unlock()
        return out^

    def run_restored(mut self, run_id: String) -> Optional[CheckFinding]:
        """What the test told the owed checks of an earlier process to find;
        nothing by default."""
        ref c = self._cell[]
        c.mutex.lock()
        var out = c.restored.copy()
        c.mutex.unlock()
        return out^

    def checks_owed_at_start(self) -> Bool:
        """Whether the hook runs the owed checks at the start: yes unless the
        test said otherwise."""
        ref c = self._cell[]
        c.mutex.lock()
        var owes = c.owes
        c.mutex.unlock()
        return owes

    def find_restored(self, var finding: CheckFinding):
        """Makes the owed checks of an earlier process find `finding`."""
        ref c = self._cell[]
        c.mutex.lock()
        c.restored = finding^
        c.mutex.unlock()

    def run_no_owed(self):
        """Makes the hook say it cannot run the owed checks at the start."""
        ref c = self._cell[]
        c.mutex.lock()
        c.owes = False
        c.mutex.unlock()


comptime FakeLifecycle = Lifecycle[FakeRuntime, FakeChecks, ManualClock]
"""The lifecycle over the fakes and a manual clock."""
comptime FakeWorker = Worker[FakeRuntime, FakeChecks, ManualClock]
"""The worker over the fakes and a manual clock."""


def fresh_config() raises -> Config:
    """A configuration over fresh directories: 4 cores, 8 GiB, no scratch
    disk, no GPU, no host jobs, no mount root, a stop grace of one second."""
    var scratch = ScratchRoot.open(realpath(mkdtemp()))
    var state = StateRoot.open(realpath(mkdtemp()))
    return Config(Capacity(4000, UInt64(8) << 30, 0, List[UInt32]()), False, MountRoots(), scratch^, state^, 1000)


def boot(config: Config, fake: FakeRuntime, checks: FakeChecks, clock: ManualClock) raises -> FakeLifecycle:
    """The lifecycle of an agent's start over the fakes, with the silence
    bound armed at its default on a server never heard."""
    var events = List[Event]()
    var life = adopt(config.copy(), fake.copy(), checks.copy(), clock.copy(), events)
    life.stop_on_silence(DEFAULT_SILENCE_STOP_MS, Contact())
    return life^


def job_start(job_id: String, allocation_id: String) -> JobStartSpec:
    """A start of one core and 1 GiB for a day, of the fake's image."""
    return JobStartSpec(
        job_id.copy(),
        allocation_id.copy(),
        BookedResources(1000, UInt64(1) << 30),
        86_400_000,
        image=String(IMAGE),
    )


def reply_of(var start: JobStartSpec) -> HeartbeatReply:
    """A reply carrying the one start."""
    var commands = List[Command]()
    commands.append(Command.job_start(start^))
    return HeartbeatReply(commands=commands^)


# ---- the session's doubles ---------------------------------------------------


@fieldwise_init
struct Posted(Copyable, Movable):
    """One message a transport was asked to send."""

    # The route.
    var path: String
    # The JSON text.
    var body: String


@fieldwise_init
struct _Scripted(Copyable, Movable):
    """One answer of the script: a status, a body and a `Retry-After`, or a
    failure to reach the server (`lost`, with its text)."""

    var status: Int
    var body: String
    var retry_after_ms: Optional[UInt64]
    var lost: Optional[String]


struct _Script(Movable):
    var answers: List[_Scripted]
    var next: Int
    var posted: List[Posted]

    def __init__(out self):
        self.answers = List[_Scripted]()
        self.next = 0
        self.posted = List[Posted]()


struct ScriptedTransport(Transport, Copyable, Movable):
    """A transport that records what it is asked to send and answers from a
    script, in order. Copies share one script, so a test keeps a copy and the
    session another. A post past the script's end is a failure to reach the
    server."""

    var _script: ArcPointer[_Script]

    def __init__(out self):
        """A transport with an empty script."""
        self._script = ArcPointer[_Script](_Script())

    def answer(self, status: Int, body: String, retry_after_ms: Optional[UInt64] = None):
        """Answers the next post with `status`, the JSON text `body` (none
        when it is empty or not JSON) and the wait `retry_after_ms`."""
        self._script[].answers.append(_Scripted(status, body.copy(), retry_after_ms, None))

    def lose(self, why: String):
        """Fails the next post with `why`, as a server out of reach does."""
        self._script[].answers.append(_Scripted(0, String(), None, why.copy()))

    def posted(self) -> List[Posted]:
        """Every message posted so far, in order."""
        return self._script[].posted.copy()

    def post(mut self, path: String, body: String) raises -> Answer:
        ref script = self._script[]
        script.posted.append(Posted(path.copy(), body.copy()))
        if script.next >= len(script.answers):
            raise Error("the script has no answer left")
        var scripted = script.answers[script.next].copy()
        script.next += 1
        if scripted.lost:
            raise Error(scripted.lost.value())
        var bytes = List[UInt8]()
        for b in scripted.body.as_bytes():
            bytes.append(b)
        return Answer(scripted.status, body_of(bytes), scripted.retry_after_ms)


struct FixedJitter(Jitter, Copyable, Movable):
    """A jitter that draws `share` percent of what it may draw: 0 keeps every
    wait at half its ceiling, 100 at its ceiling."""

    var share: UInt64

    def __init__(out self, share: UInt64):
        """A jitter of `share` percent."""
        self.share = share

    def up_to(mut self, max: UInt64) -> UInt64:
        return max * self.share // 100


# ---- the seam in a wait ------------------------------------------------------


struct _Seam(Movable):
    """What every copy of one `SeamClock` shares, under one lock."""

    var mutex: SpinMutex
    var reached_signal: Condvar
    var resume_signal: Condvar
    var readings: Int
    var at: Int
    var hold: Bool
    var reached: Bool
    var resumed: Bool

    def __init__(out self, at: Int, hold: Bool):
        self.mutex = SpinMutex()
        self.reached_signal = Condvar()
        self.resume_signal = Condvar()
        self.readings = 0
        self.at = at
        self.hold = hold
        self.reached = False
        self.resumed = False


struct SeamClock(Clock, Copyable, Movable, Deinitable):
    """A `ManualClock` that marks its `at`-th reading (counted from 1): the
    reading says it was reached (`wait_reached`), and with `hold` it waits
    there until `resume`, bounded by the hang guard. Its time is the manual
    clock's, which the test still moves; copies share one count."""

    var _time: ManualClock
    var _seam: ArcPointer[_Seam]

    def __init__(out self, time: ManualClock, at: Int, hold: Bool):
        """A clock that reads `time` and marks its `at`-th reading."""
        self._time = time.copy()
        self._seam = ArcPointer[_Seam](_Seam(at, hold))

    def now_ns(self) -> UInt64:
        """The manual clock's time, read after the mark when this is the
        marked reading (so a test that moves the clock at the mark is read)."""
        ref seam = self._seam[]
        seam.mutex.lock()
        seam.readings += 1
        var mark = seam.readings == seam.at
        var hold = mark and seam.hold
        if mark:
            seam.reached = True
        seam.mutex.unlock()
        if mark:
            seam.reached_signal.notify()
        if hold:
            _ = self._wait_for(True)
        return self._time.now_ns()

    def wait_reached(self) -> Bool:
        """Waits until the marked reading was taken; false past the hang
        guard."""
        return self._wait_for(False)

    def resume(self):
        """Lets a held reading go on."""
        ref seam = self._seam[]
        seam.mutex.lock()
        seam.resumed = True
        seam.mutex.unlock()
        seam.resume_signal.notify()

    def reached(self) -> Bool:
        """Whether the marked reading was taken."""
        ref seam = self._seam[]
        seam.mutex.lock()
        var reached = seam.reached
        seam.mutex.unlock()
        return reached

    def _wait_for(self, resumed: Bool) -> Bool:
        """Waits until the reading is resumed (`resumed`) or reached; false
        past the hang guard."""
        var `guard` = MonotonicClock()
        var deadline = `guard`.now_ns() + FAKE_GUARD_NS
        ref seam = self._seam[]
        while True:
            seam.mutex.lock()
            var done = seam.resumed if resumed else seam.reached
            seam.mutex.unlock()
            if done or not self._signal(resumed, `guard`, deadline):
                return done

    def _signal(self, resumed: Bool, `guard`: MonotonicClock, deadline: UInt64) -> Bool:
        """Waits for the resume's signal (`resumed`) or the mark's; false past
        `deadline` on `guard`."""
        ref seam = self._seam[]
        if resumed:
            return seam.resume_signal.wait_until(`guard`, deadline)
        return seam.reached_signal.wait_until(`guard`, deadline)
