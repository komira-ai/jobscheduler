# =============================================================================
# test_lifetime_churn.mojo: work that arrives just after `idle` has run out, every
# time, bounded by the minimum lifetime of a host or by the day cap.
#
# The port of the last two tests of crates/js-scaler/tests/lifetime.rs, with the
# world they run in: one kind of work, a one-minute job every four minutes, which
# waits for a host when none is free; a machine takes a minute to boot; the
# registry marks hosts as the real one does (a drain only of a quiet host, a
# retire of any). The world keeps its own count of launches and its own bill, and
# runs the scaler for six hours in ten-second steps.
#
# Catches: a pool with no minimum that does not thrash, a minimum lifetime that
# does not bound the launches, and a day cap that does not bound the spend.
# =============================================================================

from std.testing import assert_true

from js_elastic import Held, HostStatus, Released
from js_scaler import Blocked, ReleaseResult, Settings
from js_scaler.fixtures import HOUR, MINUTE, SECOND, at, host, request, settings
from js_scaler.input import AcquireResult, HostFacts, Waiting
from js_scaler.millis import MINUTE_NS
from js_scaler.state import AcquirePlan, Action
from js_scaler.testing import Rig, accepted, listed
from js_types import HostMark

# The time between the start of one job and the arrival of the next: a minute of
# work, then 180 seconds of quiet, which is two minutes of `idle` and a minute
# more.
comptime GAP: UInt64 = 240 * SECOND
comptime JOB: UInt64 = MINUTE
comptime BOOT: UInt64 = MINUTE


struct Machine(Copyable, Movable):
    """One machine of the churn world."""

    # The launch's plan.
    var plan: AcquirePlan
    # The provider's id for it.
    var cloud: String
    # When it was launched.
    var launched: UInt64
    # When its host says hello.
    var up_at: UInt64
    # When the cloud ended it.
    var gone_at: Optional[UInt64]
    # Until when the host is busy.
    var busy_until: UInt64
    # The registry's mark.
    var mark: Optional[HostMark]
    # Whether the registry removed the host.
    var removed: Bool

    def __init__(out self, var plan: AcquirePlan, var cloud: String, now: UInt64):
        self.plan = plan^
        self.cloud = cloud^
        self.launched = now
        self.up_at = now + BOOT
        self.gone_at = Optional[UInt64]()
        self.busy_until = 0
        self.mark = Optional[HostMark]()
        self.removed = False

    def alive(self, now: UInt64) -> Bool:
        """Whether its host exists at `now`."""
        return not self.gone_at and not self.removed and now >= self.up_at

    def draining(self) -> Bool:
        """Whether the registry shows it draining."""
        return Bool(self.mark) and self.mark.value() == HostMark.Draining


struct World(Movable):
    """A scaler, the machines its launches made and the work they serve."""

    var rig: Rig
    var machines: List[Machine]
    var answers: List[AcquireResult]
    var releases: List[ReleaseResult]
    var next_job: UInt64
    var waiting: Bool
    var launches: Int
    var saw_day_cap: Bool

    def __init__(out self, var settings: Settings) raises:
        self.rig = Rig(settings^)
        self.machines = List[Machine]()
        self.answers = List[AcquireResult]()
        self.releases = List[ReleaseResult]()
        self.next_job = 0
        self.waiting = False
        self.launches = 0
        self.saw_day_cap = False

    def _find(self, name: String) -> Int:
        for i in range(len(self.machines)):
            if self.machines[i].plan.name == name:
                return i
        return -1

    def step(mut self, now: UInt64) raises:
        if now >= self.next_job:
            self.waiting = True
        if self.waiting:
            for i in range(len(self.machines)):
                ref m = self.machines[i]
                if (
                    not m.gone_at
                    and not m.removed
                    and now >= m.up_at
                    and not m.mark
                    and m.busy_until <= now
                ):
                    self.machines[i].busy_until = now + JOB
                    self.waiting = False
                    self.next_job = now + GAP
                    break
        self.rig.input.waiting = List[Waiting]()
        if self.waiting:
            self.rig.input.waiting.append(request("job"))
        self.rig.input.hosts = List[HostFacts]()
        for m in self.machines:
            if m.alive(now):
                var facts = host(m.plan.name, "gpu")
                facts.mark = m.mark.copy()
                facts.busy = m.busy_until > now
                self.rig.input.hosts.append(facts^)
        var held = List[Held]()
        for m in self.machines:
            if not m.gone_at:
                held.append(listed(m.plan, m.cloud, HostStatus.Active()))
        self.rig.input.pools[0].held = Optional[List[Held]](held^)
        self.rig.input.acquired = self.answers.copy()
        self.answers = List[AcquireResult]()
        self.rig.input.released = self.releases.copy()
        self.releases = List[ReleaseResult]()
        var actions = self.rig.tick(at(now))
        var shown = self.rig.state.blocked.get("gpu")
        if shown and shown.value() == Blocked.MaxSpendDay:
            self.saw_day_cap = True
        for action in actions:
            self.apply(action, now)

    def apply(mut self, action: Action, now: UInt64) raises:
        if action.is_kind(Action.ACQUIRE):
            self.launches += 1
            var cloud = String("i-", self.launches)
            var plan = action.plan().value().copy()
            self.answers.append(accepted(plan, cloud))
            self.machines.append(Machine(plan^, cloud^, now))
        elif action.is_kind(Action.DRAIN):
            var i = self._find(action.host())
            if i >= 0 and self.machines[i].busy_until <= now:
                self.machines[i].mark = Optional[HostMark](HostMark.Draining)
        elif action.is_kind(Action.RETIRE):
            var i = self._find(action.host())
            if i >= 0:
                self.machines[i].mark = Optional[HostMark](HostMark.Draining)
        elif action.is_kind(Action.UNDRAIN):
            var i = self._find(action.host())
            if i >= 0 and self.machines[i].draining():
                self.machines[i].mark = Optional[HostMark]()
        elif action.is_kind(Action.RELEASE_HOST):
            var i = self._find(action.host())
            if i >= 0 and self.machines[i].busy_until <= now and self.machines[i].draining():
                self.machines[i].mark = Optional[HostMark](HostMark.Releasing)
        elif action.is_kind(Action.RELEASE):
            var i = self._find(action.host())
            if i >= 0 and not self.machines[i].gone_at:
                self.machines[i].gone_at = Optional[UInt64](now)
                self.releases.append(ReleaseResult(action.host(), Released.Gone()))
        elif action.is_kind(Action.REMOVE_HOST):
            var i = self._find(action.host())
            if i >= 0:
                self.machines[i].removed = True

    def spend(self, end: UInt64) -> UInt64:
        """What the cloud billed in all by `end`: each machine from its launch
        to its termination or `end`, per started minute at 60 cents an hour (a
        cent a minute)."""
        var total = UInt64(0)
        for m in self.machines:
            var stop = m.gone_at.value() if m.gone_at else end
            total += (stop - m.launched + MINUTE - 1) // MINUTE
        return total


def _churn(var limits: Settings) raises -> World:
    """Runs the churn world for six hours in ten-second steps."""
    var world = World(limits^)
    for tick in range(6 * HOUR // (10 * SECOND)):
        world.step(UInt64(tick) * 10 * SECOND)
    return world^


def _churn_settings(minimum: UInt64) -> Settings:
    var made = settings("gpu")
    made.idle = 2 * MINUTE_NS
    made.min_host_lifetime = minimum
    return made^


# (ported)
def test_work_arriving_just_after_idle_is_bounded_by_the_minimum_lifetime() raises:
    var thrash = _churn(_churn_settings(0))
    assert_true(thrash.launches >= 60, String(thrash.launches))

    var held = _churn(_churn_settings(30 * MINUTE_NS))
    assert_true(held.launches >= 1)
    assert_true(held.launches <= 6 * 2 + 1, String(held.launches))


# (ported)
def test_work_arriving_just_after_idle_is_bounded_by_the_day_cap() raises:
    var free = _churn(_churn_settings(0))
    var capped_settings = _churn_settings(0)
    capped_settings.max_spend_per_day = 300
    var capped = _churn(capped_settings^)
    assert_true(capped.saw_day_cap)
    assert_true(capped.launches < free.launches)
    var slack = UInt64(4 * 10)
    assert_true(
        capped.spend(6 * HOUR) <= 300 + slack, String(capped.spend(6 * HOUR))
    )


def main() raises:
    test_work_arriving_just_after_idle_is_bounded_by_the_minimum_lifetime()
    print("test_work_arriving_just_after_idle_is_bounded_by_the_minimum_lifetime: PASS")
    test_work_arriving_just_after_idle_is_bounded_by_the_day_cap()
    print("test_work_arriving_just_after_idle_is_bounded_by_the_day_cap: PASS")
