# =============================================================================
# test_budget_month.mojo: a month of a pool that always has work, against a
# monthly total, on a manual clock and with a cloud that bills by its own rules.
# The cloud here is a small driver of the step's actions (accept, say hello,
# take the retire, release) and an oracle that bills every machine for the
# minutes it ran, rounded up, without reading the scaler's records.
#
# The port of crates/js-scaler/tests/budget_month.rs: both tests. The pool's
# caps alone allow 600 cents a day, so 31 days of them are 18600; the total is
# 5000 over any 30 days. Durations of the settings are nanoseconds here, as the
# library keeps them.
#
# Catches: a total that is not enforced, one that counts only a day, one that
# forgets the spend of earlier days, and a month total that lives only in
# memory.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import Held, HostStatus, Released
from js_scaler import (
    AcquirePlan,
    AcquireResult,
    Blocked,
    Budgets,
    ReleaseResult,
    Settings,
    State,
    Totals,
    decode_records,
    encode_records,
    overrun,
)
from js_scaler.fixtures import DAY, MINUTE, at, host, request, settings
from js_scaler.input import HostFacts, Waiting
from js_scaler.testing import Rig, accepted, listed, month_total, server_budget
from js_types import HostMark

# The most the monthly total allows, in cents.
comptime MONTH_TOTAL: UInt64 = 5000

# The step of the clock: five minutes.
comptime TICK: UInt64 = 5 * MINUTE

# One minute in nanoseconds.
comptime MINUTE_NS: UInt64 = 60 * 1_000_000_000


def _pool_settings() -> Settings:
    """The pool: two machines of 60 cents an hour at most (120 an hour), 600
    cents a day, and a machine retired two hours after its launch. The server's
    ceiling on a lease is 30 minutes, so a launch carries a cloud lifetime of
    2 h + 30 + 10 + 30 + 10 minutes."""
    var made = settings("gpu")
    made.max_instances = 2
    made.max_spend_per_hour = 120
    made.max_spend_per_day = 600
    made.max_age = Optional[UInt64](120 * MINUTE_NS)
    made.max_lease_wall = Optional[UInt64](30 * MINUTE_NS)
    return made^


struct _Machine(Copyable, Movable):
    """One machine of the driver's cloud."""

    var plan: AcquirePlan
    var cloud: String
    var start: UInt64
    var ended: Optional[UInt64]
    var mark: Optional[HostMark]

    def __init__(out self, var plan: AcquirePlan, var cloud: String, start: UInt64):
        self.plan = plan^
        self.cloud = cloud^
        self.start = start
        self.ended = Optional[UInt64]()
        self.mark = Optional[HostMark]()

    def up(self, now: UInt64) -> Bool:
        """Whether its agent has said hello: two minutes after the launch."""
        return (not self.ended) and now >= self.start + 2 * MINUTE


struct _Outcome(Movable):
    """What a run saw."""

    # The most the oracle billed inside any 30 days, in cent-minutes.
    var peak: UInt64
    # When each launch was made, in milliseconds from the start.
    var launches: List[UInt64]
    # What blocked the pool on day 15.
    var blocked_on_day_15: Optional[Blocked]

    def __init__(out self):
        self.peak = 0
        self.launches = List[UInt64]()
        self.blocked_on_day_15 = Optional[Blocked]()


def _billed(machines: List[_Machine], now: UInt64) -> UInt64:
    """What the oracle bills for the 30 days up to `now`: each machine for the
    minutes it ran inside the window, rounded up, at 60 cents an hour, in
    cent-minutes."""
    var from_ms = UInt64(0)
    if now > 30 * DAY:
        from_ms = now - 30 * DAY
    var total = UInt64(0)
    for machine in machines:
        var begin = max(machine.start, from_ms)
        var end = min(machine.ended.value() if machine.ended else now, now)
        var ran = UInt64(0)
        if end > begin:
            ran = end - begin
        total += ((ran + MINUTE - 1) // MINUTE) * 60
    return total


def _facts(machine: _Machine) raises -> HostFacts:
    """The host the registry would show for `machine`."""
    var each = host(machine.plan.name, "gpu")
    each.mark = machine.mark
    each.busy = not machine.mark
    return each^


def _mark(mut machines: List[_Machine], name: String, to: HostMark):
    """Sets the registry's mark on the host `name`: a host being drained takes
    no more work, so its job ends with it."""
    for i in range(len(machines)):
        if machines[i].plan.name == name:
            machines[i].mark = Optional[HostMark](to)
            return


def _run(var budgets: Budgets, restarts: List[UInt64]) raises -> _Outcome:
    """Runs 31 days. Work never stops: two requests wait at every step, and a
    host is busy until the scaler retires it. The scaler is restarted from its
    records file at each instant of `restarts`, given in milliseconds from the
    start."""
    var rig = Rig(_pool_settings())
    rig.input.budgets = budgets^
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    rig.input.waiting.append(request("r2"))
    var machines = List[_Machine]()
    var answers = List[AcquireResult]()
    var released = List[ReleaseResult]()
    var out = _Outcome()
    for n in range(Int(31 * DAY // TICK) + 1):
        var now = UInt64(n) * TICK
        var restart_now = False
        for when in restarts:
            if when == now:
                restart_now = True
        if restart_now:
            var text = encode_records(rig.state.records)
            rig.state = State.new(decode_records(text))
        rig.input.acquired = answers^
        answers = List[AcquireResult]()
        rig.input.released = released^
        released = List[ReleaseResult]()
        rig.input.hosts = List[HostFacts]()
        for machine in machines:
            if machine.up(now):
                rig.input.hosts.append(_facts(machine))
        var held = List[Held]()
        for machine in machines:
            if not machine.ended:
                var status = HostStatus.Booting()
                if machine.up(now):
                    status = HostStatus.Active()
                held.append(listed(machine.plan, machine.cloud, status))
        rig.input.pools[0].held = Optional[List[Held]](held^)

        var actions = rig.tick(at(now))
        for action in actions:
            var kind = action.kind()
            if kind == "Acquire":
                var plan = action.plan().value().copy()
                var cloud = String("i-", len(machines))
                answers.append(accepted(plan, cloud))
                out.launches.append(now)
                machines.append(_Machine(plan^, cloud^, now))
            elif kind == "Retire" or kind == "Drain":
                _mark(machines, action.host(), HostMark.Draining)
            elif kind == "ReleaseHost":
                _mark(machines, action.host(), HostMark.Releasing)
            elif kind == "Release":
                var name = action.host()
                for i in range(len(machines)):
                    if machines[i].plan.name == name and not machines[i].ended:
                        machines[i].ended = Optional[UInt64](now)
                        released.append(
                            ReleaseResult(host=name.copy(), answer=Released.Gone())
                        )
                        break
        out.peak = max(out.peak, _billed(machines, now))
        if now == 15 * DAY:
            out.blocked_on_day_15 = rig.state.blocked.get("gpu")
    return out^


def _capped() -> Budgets:
    """The server-wide total of the run: `MONTH_TOTAL` over any 30 days."""
    return server_budget(_month())


def _month() -> Totals:
    return month_total(MONTH_TOTAL)


def _bound(machines: Int) -> UInt64:
    """The documented bound on how far a window can pass its total: what the
    held machines can still cost after the last launch the total allowed."""
    var limits = _pool_settings()
    return overrun(
        limits.max_spend_per_hour, limits.lifetime().value(), UInt64(machines)
    )


def _none_between(launches: List[UInt64], low: UInt64, high: UInt64) -> Bool:
    for when in launches:
        if when >= low and when < high:
            return False
    return True


# (ported)
def test_a_month_of_work_never_bills_more_than_the_total_plus_the_overrun_bound() raises:
    var free = _run(Budgets.default(), List[UInt64]())
    var control = (MONTH_TOTAL + _bound(0)) * 60
    assert_true(free.peak > control, String("without a total the run bills ", free.peak // 60))

    var held = _run(_capped(), List[UInt64]())
    var limit = (MONTH_TOTAL + _bound(len(held.launches))) * 60
    assert_true(held.peak <= limit, String("billed ", held.peak // 60, " of ", limit // 60))
    assert_true(
        held.peak > limit // 2,
        String("the total was never near: ", held.peak // 60),
    )
    assert_true(_none_between(held.launches, 12 * DAY, 29 * DAY))
    var early = False
    for when in held.launches:
        if when < 5 * DAY:
            early = True
    assert_true(early)
    assert_true(held.blocked_on_day_15.value() == Blocked.MaxSpendTotal)


# (ported)
def test_the_monthly_total_holds_across_restarts() raises:
    var restarts: List[UInt64] = [5 * DAY, 12 * DAY, 20 * DAY]
    var held = _run(_capped(), restarts^)
    var limit = (MONTH_TOTAL + _bound(len(held.launches))) * 60
    assert_true(held.peak <= limit, String("billed ", held.peak // 60, " of ", limit // 60))
    assert_true(_none_between(held.launches, 12 * DAY, 29 * DAY))
    assert_true(held.blocked_on_day_15.value() == Blocked.MaxSpendTotal)


def main() raises:
    test_a_month_of_work_never_bills_more_than_the_total_plus_the_overrun_bound()
    test_the_monthly_total_holds_across_restarts()
    print("test_budget_month: PASS")
