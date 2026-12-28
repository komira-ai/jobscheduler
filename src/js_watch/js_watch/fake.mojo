# =============================================================================
# fake.mojo: fakes for tests of the watcher and of abort: a cloud, a status
# page and an abort target that hold what the test gives them and answer from
# memory, and a sleeper that records. Nothing here dials anything.
#
# The port of crates/js-watch/src/fake.rs. Each fake is a handle over one
# state (`ArcPointer`, under a komira `SpinMutex`): a copy is the same cloud,
# page, target or record, so a test keeps one copy and hands another to the
# code under test, and what the test changes the code sees. The setters take
# `self`: the state is changed through the handle.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from .abort import Doomed, Plan, Target, TargetError
from .output import Sleeper
from .status import Status, StatusError, StatusSource
from .view import CloudView, Seen, Stray, ViewError


struct _CloudState(Movable):
    var mutex: SpinMutex
    var instances: List[Seen]
    var strays: List[Stray]
    var instances_fail: Bool
    var strays_fail: Bool

    def __init__(out self):
        self.mutex = SpinMutex()
        self.instances = List[Seen]()
        self.strays = List[Stray]()
        self.instances_fail = False
        self.strays_fail = False


struct FakeCloud(CloudView, Copyable, Movable):
    """A cloud in memory, named `fakecloud`. A copy is the same cloud."""

    var _state: ArcPointer[_CloudState]

    def __init__(out self):
        """A cloud with nothing in it."""
        self._state = ArcPointer[_CloudState](_CloudState())

    def __init__(out self, *, copy: Self):
        """A handle on the same cloud."""
        self._state = copy._state

    def set_instances(self, var instances: List[Seen]):
        """Sets the running instances."""
        ref state = self._state[]
        state.mutex.lock()
        state.instances = instances^
        state.mutex.unlock()

    def set_strays(self, var strays: List[Stray]):
        """Sets the leftovers."""
        ref state = self._state[]
        state.mutex.lock()
        state.strays = strays^
        state.mutex.unlock()

    def fail_instances(self, fail: Bool):
        """Makes the list of instances fail (or work again)."""
        ref state = self._state[]
        state.mutex.lock()
        state.instances_fail = fail
        state.mutex.unlock()

    def fail_strays(self, fail: Bool):
        """Makes the list of leftovers fail (or work again)."""
        ref state = self._state[]
        state.mutex.lock()
        state.strays_fail = fail
        state.mutex.unlock()

    def cloud(self) -> String:
        """`fakecloud`."""
        return "fakecloud"

    def instances(self) raises ViewError -> List[Seen]:
        """The instances set, or `the instance list is down`."""
        ref state = self._state[]
        state.mutex.lock()
        var down = state.instances_fail
        var found = state.instances.copy()
        state.mutex.unlock()
        if down:
            raise ViewError("the instance list is down")
        return found^

    def strays(self) raises ViewError -> List[Stray]:
        """The leftovers set, or `the leftover list is down`."""
        ref state = self._state[]
        state.mutex.lock()
        var down = state.strays_fail
        var found = state.strays.copy()
        state.mutex.unlock()
        if down:
            raise ViewError("the leftover list is down")
        return found^


struct _StatusState(Movable):
    var mutex: SpinMutex
    var status: Status
    var down: Bool

    def __init__(out self, var status: Status):
        self.mutex = SpinMutex()
        self.status = status^
        self.down = False


struct FakeStatus(StatusSource, Copyable, Movable):
    """A status page in memory. A copy is the same page."""

    var _state: ArcPointer[_StatusState]

    def __init__(out self, var status: Status):
        """A page that shows `status`."""
        self._state = ArcPointer[_StatusState](_StatusState(status^))

    def __init__(out self, *, copy: Self):
        """A handle on the same page."""
        self._state = copy._state

    def show(self, var status: Status):
        """Shows `status` from now on."""
        ref state = self._state[]
        state.mutex.lock()
        state.status = status^
        state.down = False
        state.mutex.unlock()

    def go_down(self):
        """Makes the page unreachable from now on."""
        ref state = self._state[]
        state.mutex.lock()
        state.down = True
        state.mutex.unlock()

    def read(self) raises StatusError -> Status:
        """The status shown, or `the status page is down`."""
        ref state = self._state[]
        state.mutex.lock()
        var down = state.down
        var shown = state.status.copy()
        state.mutex.unlock()
        if down:
            raise StatusError("the status page is down")
        return shown^


struct _TargetState(Movable):
    var mutex: SpinMutex
    var plan: Plan
    var refuse: List[String]
    var calls: List[String]
    var plan_fails: Optional[String]

    def __init__(out self, var plan: Plan, var refuse: List[String]):
        self.mutex = SpinMutex()
        self.plan = plan^
        self.refuse = refuse^
        self.calls = List[String]()
        self.plan_fails = None


struct FakeTarget(Target, Copyable, Movable):
    """An abort target in memory, named `fakecloud`, that records every call
    it gets. A copy is the same target."""

    var _state: ArcPointer[_TargetState]

    def __init__(out self, var plan: Plan, var refuse: List[String]):
        """A target whose plan is `plan` and that refuses to stop the ids in
        `refuse`."""
        self._state = ArcPointer[_TargetState](_TargetState(plan^, refuse^))

    def __init__(out self, *, copy: Self):
        """A handle on the same target."""
        self._state = copy._state

    def calls(self) -> List[String]:
        """The calls received so far, in order: `plan`, and `stop <id>` for
        each stop."""
        ref state = self._state[]
        state.mutex.lock()
        var calls = state.calls.copy()
        state.mutex.unlock()
        return calls^

    def fail_plan(self, why: String):
        """Makes `plan` raise `why` from now on."""
        ref state = self._state[]
        state.mutex.lock()
        state.plan_fails = Optional[String](why.copy())
        state.mutex.unlock()

    def cloud(self) -> String:
        """`fakecloud`."""
        return "fakecloud"

    def plan(self) raises TargetError -> Plan:
        """The plan given, after recording the call; or the words of
        `fail_plan`."""
        ref state = self._state[]
        state.mutex.lock()
        state.calls.append("plan")
        var why = state.plan_fails.copy()
        var plan = state.plan.copy()
        state.mutex.unlock()
        if why:
            raise TargetError(why.value())
        return plan^

    def stop(mut self, id: String) raises TargetError:
        """Records `stop <id>`, and refuses the ids it was told to refuse."""
        ref state = self._state[]
        state.mutex.lock()
        state.calls.append("stop " + id)
        var refused = id in state.refuse
        state.mutex.unlock()
        if refused:
            raise TargetError("the fake refuses this one")


def doomed(id: String, region: String, cents_per_hour: Optional[UInt64]) -> Doomed:
    """A doomed instance of type `gpu_1x_fake` for a test."""
    return Doomed(id.copy(), "gpu_1x_fake", region.copy(), cents_per_hour)


struct _SleepState(Movable):
    var mutex: SpinMutex
    var sleeps: List[UInt64]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.sleeps = List[UInt64]()


struct RecordingSleeper(Sleeper, Copyable, Movable):
    """A sleeper that does not wait: it records how long it was asked to. A
    copy shares the record."""

    var _state: ArcPointer[_SleepState]

    def __init__(out self):
        """A sleeper that has been asked nothing."""
        self._state = ArcPointer[_SleepState](_SleepState())

    def __init__(out self, *, copy: Self):
        """A handle on the same record."""
        self._state = copy._state

    def sleeps(self) -> List[UInt64]:
        """The pauses asked for so far, in nanoseconds, in order."""
        ref state = self._state[]
        state.mutex.lock()
        var sleeps = state.sleeps.copy()
        state.mutex.unlock()
        return sleeps^

    def sleep(mut self, ns: UInt64):
        """Records `ns`."""
        ref state = self._state[]
        state.mutex.lock()
        state.sleeps.append(ns)
        state.mutex.unlock()
