# =============================================================================
# test_budget_totals.mojo: the server-wide totals: what they count (every pool
# of the scope, over the day, the rolling 30 days, or since the pool's go), the
# edges of their windows, and that both the server's and the provider kind's
# must hold.
#
# The port of crates/js-scaler/tests/budget_totals.rs: all eight tests. The
# pool's one offer costs 60 cents an hour, a cent a minute, and `boot_timeout`
# is 15 minutes, so a launch costs at least 15 cents against a window. The Rust
# table of window makers (a function pointer) is a number picking the window
# here.
#
# Catches: a total that counts only the pool being launched into, one that
# misses the launch the first pool made in the same step, one that filters the
# records by pool, a window of the wrong length, an off-by-one at an edge, a
# budget counted from the launch and not the go, one that drops what was
# settled, a record dropped with its cost, a day retention that forgets a
# month, and a settle that creates a go.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_scaler import (
    Action,
    Blocked,
    Budgets,
    Go,
    Millis,
    Phase,
    Record,
    Settings,
    Totals,
)
from js_scaler.fixtures import DAY, HOUR, MINUTE, at, pool, record, request, settings
from js_scaler.input import Waiting
from js_scaler.testing import (
    Rig,
    acquires,
    day_total,
    kind_text,
    month_total,
    server_budget,
    since_go_total,
)


def _waiting(*ids: String) raises -> List[Waiting]:
    var out = List[Waiting]()
    for id in ids:
        out.append(request(id))
    return out^


def _pools(names: List[String], kinds: List[String], var budgets: Budgets) raises -> Rig:
    """A rig over the pools `names` (each with the kind beside it), all live
    with room."""
    var first = settings(names[0])
    first.kind = kinds[0].copy()
    var rig = Rig(first^)
    for i in range(1, len(names)):
        var each = settings(names[i])
        each.kind = kinds[i].copy()
        rig.input.pools.append(pool(each^))
    rig.input.budgets = budgets^
    return rig^


def _two(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _launched_in(actions: List[Action]) -> List[String]:
    """The pools the acquires of `actions` are for."""
    var out = List[String]()
    for plan in acquires(actions):
        out.append(plan.pool.copy())
    return out^


def _window(which: Int, total: UInt64) -> Totals:
    """The totals of one window: 0 a day, 1 a month, 2 since the go."""
    if which == 0:
        return day_total(total)
    if which == 1:
        return month_total(total)
    return since_go_total(total)


# (ported)
def test_two_pools_each_under_their_own_cap_but_over_the_total_block_the_second() raises:
    for which in range(3):
        var totals = Totals.default()
        var want = _two("a", "b")
        var blocked_b = Optional[Blocked]()
        if which == 1:
            totals.per_day = Optional[UInt64](30)
        elif which == 2:
            totals.per_day = Optional[UInt64](29)
            want = List[String]()
            want.append("a")
            blocked_b = Optional[Blocked](Blocked.MaxSpendTotal)
        var rig = _pools(_two("a", "b"), _two("", ""), server_budget(totals))
        rig.input.waiting = _waiting("r1", "r2")
        var actions = rig.tick(at(0))
        var got = _launched_in(actions)
        assert_equal(len(got), len(want), String("case ", which))
        for i in range(len(want)):
            assert_equal(got[i], want[i])
        var found = rig.state.blocked.get("b")
        assert_equal(Bool(found), Bool(blocked_b), String("case ", which))
        if blocked_b:
            assert_true(found.value() == blocked_b.value())
        assert_true(not rig.state.blocked.get("a"))


# (ported)
def test_the_total_counts_the_records_of_the_other_pools() raises:
    for which in range(2):
        var total = UInt64(55) if which == 0 else UInt64(54)
        var expected = 1 if which == 0 else 0
        var names = List[String]()
        names.append("b")
        var kinds = List[String]()
        kinds.append("")
        var rig = _pools(names^, kinds^, server_budget(day_total(total)))
        var spent = record(Phase.Gone, 60, 0)
        spent.pool = String("a")
        spent.registered = True
        spent.gone_at = Optional[Millis](at(40 * MINUTE))
        rig.state.records.instances = List[Record]()
        rig.state.records.instances.append(spent^)
        rig.input.waiting = _waiting("r1")
        var launches = len(acquires(rig.tick(at(HOUR))))
        assert_equal(launches, expected, String("total ", total))


# (ported)
def test_a_kinds_total_counts_its_own_pools_and_both_totals_must_hold() raises:
    var names = List[String]()
    names.append("a")
    names.append("b")
    names.append("c")
    var kinds = List[String]()
    kinds.append("x")
    kinds.append("x")
    kinds.append("y")
    var only_kind = Budgets.default()
    only_kind.kinds.insert(String("x"), month_total(29))
    var rig = _pools(names^, kinds^, only_kind^)
    rig.input.waiting = _waiting("r1", "r2")
    var got = _launched_in(rig.tick(at(0)))
    assert_equal(len(got), 2)
    assert_equal(got[0], "a")
    assert_equal(got[1], "c")
    assert_true(rig.state.blocked.get("b").value() == Blocked.MaxSpendTotal)

    # (server total, kind total, launches); 0 stands for none.
    var servers: List[UInt64] = [100, 29, 30, 0]
    var kind_totals: List[UInt64] = [29, 100, 30, 0]
    var expected: List[Int] = [1, 1, 2, 2]
    for which in range(4):
        var budgets = Budgets.default()
        var each_server = Totals.default()
        var each_kind = Totals.default()
        if servers[which] > 0:
            each_server.per_month = Optional[UInt64](servers[which])
            each_kind.per_month = Optional[UInt64](kind_totals[which])
        budgets.server = each_server^
        budgets.kinds.insert(String("x"), each_kind^)
        var two = _pools(_two("a", "b"), _two("x", "x"), budgets^)
        two.input.waiting = _waiting("r1", "r2")
        var launches = len(acquires(two.tick(at(0))))
        assert_equal(launches, expected[which], String("case ", which))


def _spent_an_hour(var budgets: Budgets, go: UInt64, settled: UInt64) raises -> Rig:
    """A rig of the pool "gpu" holding one machine that was billed 60 cents
    (launched at the start, gone an hour later, registered so its least bill is
    a minute), with the pool's go at `go`, one request waiting and `budgets`. A
    machine too small to cover the request is not needed: a gone one covers
    nothing."""
    var rig = Rig(settings("gpu"))
    var done = record(Phase.Gone, 60, 0)
    done.registered = True
    done.gone_at = Optional[Millis](at(HOUR))
    rig.state.records.instances = List[Record]()
    rig.state.records.instances.append(done^)
    rig.state.records.go.insert(String("gpu"), Go(at(go), settled))
    rig.input.budgets = budgets^
    rig.input.waiting = _waiting("r1")
    return rig^


# (ported)
def test_each_window_holds_a_machine_until_its_billed_time_has_left_it() raises:
    var hour = HOUR
    var labels = List[String]()
    var nows = List[UInt64]()
    var whiches = List[Int]()
    var helds = List[UInt64]()
    # The machine is inside every window an hour after it ended.
    labels.append("day, inside")
    nows.append(2 * hour)
    whiches.append(0)
    helds.append(75)
    labels.append("month, inside")
    nows.append(2 * hour)
    whiches.append(1)
    helds.append(75)
    labels.append("since go, long after")
    nows.append(90 * DAY)
    whiches.append(2)
    helds.append(75)
    # 24 hours after it ended, the day has let go of it (1 ms short, it has not).
    labels.append("day, edge")
    nows.append(DAY + hour)
    whiches.append(0)
    helds.append(15)
    labels.append("day, just short")
    nows.append(DAY + hour - 1)
    whiches.append(0)
    helds.append(16)
    # The month window.
    labels.append("month, edge")
    nows.append(30 * DAY + hour)
    whiches.append(1)
    helds.append(15)
    labels.append("month, just short")
    nows.append(30 * DAY + hour - 1)
    whiches.append(1)
    helds.append(16)
    for which in range(len(labels)):
        for pass_ in range(2):
            var total = helds[which] if pass_ == 0 else helds[which] - 1
            var expected = 1 if pass_ == 0 else 0
            var rig = _spent_an_hour(
                server_budget(_window(whiches[which], total)), 0, 0
            )
            var launches = len(acquires(rig.tick(at(nows[which]))))
            assert_equal(
                launches, expected, String(labels[which], ", total ", total)
            )


# (ported)
def test_the_budget_since_the_go_counts_from_the_go_and_adds_what_was_settled() raises:
    # (go, settled, total that admits)
    var gos: List[UInt64] = [30 * MINUTE, 0, 30 * MINUTE]
    var settleds: List[UInt64] = [0, 100, 100]
    var helds: List[UInt64] = [45, 175, 145]
    for which in range(3):
        for pass_ in range(2):
            var total = helds[which] if pass_ == 0 else helds[which] - 1
            var expected = 1 if pass_ == 0 else 0
            var rig = _spent_an_hour(
                server_budget(since_go_total(total)), gos[which], settleds[which]
            )
            var launches = len(acquires(rig.tick(at(2 * HOUR))))
            assert_equal(
                launches,
                expected,
                String("go ", gos[which], " settled ", settleds[which], " total ", total),
            )


# (ported)
def test_a_forgotten_machine_is_settled_into_the_go() raises:
    var rig = _spent_an_hour(Budgets.default(), 0, 0)
    rig.input.waiting = List[Waiting]()
    var actions = rig.tick(at(31 * DAY))
    assert_equal(kind_text(actions), "Save")
    assert_equal(len(rig.state.records.instances), 0)
    assert_true(rig.state.records.go.get("gpu").value() == Go(at(0), 60))

    rig.input.waiting = _waiting("r1")
    for which in range(2):
        var total = UInt64(74) if which == 0 else UInt64(75)
        var expected = 0 if which == 0 else 1
        var totals = Totals.default()
        totals.since_go = Optional[UInt64](total)
        totals.per_month = Optional[UInt64](15)
        rig.input.budgets = server_budget(totals^)
        var launches = len(acquires(rig.tick(at(31 * DAY + MINUTE))))
        assert_equal(launches, expected, String("total ", total))
        if expected == 0:
            assert_true(rig.state.blocked.get("gpu").value() == Blocked.MaxSpendTotal)


# (ported)
def test_records_are_kept_for_the_month_window() raises:
    var rig = _spent_an_hour(Budgets.default(), 0, 0)
    rig.input.waiting = List[Waiting]()
    _ = rig.tick(at(29 * DAY))
    assert_equal(len(rig.state.records.instances), 1)
    _ = rig.tick(at(30 * DAY + HOUR - 1))
    assert_equal(len(rig.state.records.instances), 1)
    _ = rig.tick(at(30 * DAY + HOUR))
    assert_equal(len(rig.state.records.instances), 0)


# (ported)
def test_a_forgotten_machine_of_a_pool_without_a_go_settles_nothing() raises:
    var rig = _spent_an_hour(Budgets.default(), 0, 0)
    rig.state.records.instances[0].pool = String("elsewhere")
    rig.input.waiting = List[Waiting]()
    _ = rig.tick(at(31 * DAY))
    assert_equal(len(rig.state.records.instances), 0)
    assert_equal(len(rig.state.records.go), 1)
    assert_true(rig.state.records.go.get("gpu").value() == Go(at(0), 0))


def main() raises:
    test_two_pools_each_under_their_own_cap_but_over_the_total_block_the_second()
    test_the_total_counts_the_records_of_the_other_pools()
    test_a_kinds_total_counts_its_own_pools_and_both_totals_must_hold()
    test_each_window_holds_a_machine_until_its_billed_time_has_left_it()
    test_the_budget_since_the_go_counts_from_the_go_and_adds_what_was_settled()
    test_a_forgotten_machine_is_settled_into_the_go()
    test_records_are_kept_for_the_month_window()
    test_a_forgotten_machine_of_a_pool_without_a_go_settles_nothing()
    print("test_budget_totals: PASS")
