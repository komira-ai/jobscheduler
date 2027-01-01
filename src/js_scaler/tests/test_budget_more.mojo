# =============================================================================
# test_budget_more.mojo: the totals where they are easiest to get wrong: the
# first launches of a go with `max_step` above one, the kind of a pool that has
# left the file, `launchable`, an adopted orphan, and every kind of total driven
# through real launches across restarts. The pool's one offer costs 60 cents an
# hour, so a launch costs at least 15 cents against a window.
#
# The port of crates/js-scaler/tests/budget_more.rs: all six tests. The table of
# the kind of budget a case makes, whose Rust rows hold a function, is a pair of
# helpers here.
#
# Catches: a go that begins after the staging, a kind scope that forgets the
# pools the input no longer has, a launch that notes no kind or a second kind, a
# total `launchable` does not ask, an adopted machine the totals do not see, and
# a total, or the go it counts from, that is lost or begun again by a restart.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Held, HostRef, HostStatus
from js_scaler import (
    Blocked,
    Budgets,
    Millis,
    Phase,
    Record,
    Records,
    Settings,
    encode_records,
    launchable,
)
from js_scaler.fixtures import HOUR, MINUTE, at, demand, record, request, settings
from js_scaler.input import Waiting
from js_scaler.testing import (
    Rig,
    acquires,
    day_total,
    kind_budget,
    month_total,
    restart,
    server_budget,
    strings,
    since_go_total,
)


def _waiting(*ids: String) raises -> List[Waiting]:
    var out = List[Waiting]()
    for id in ids:
        out.append(request(id))
    return out^


# (ported)
def test_the_first_step_of_a_go_checks_each_launch_against_those_staged_before_it() raises:
    for which in range(3):
        var total = UInt64(30)
        var launches = 2
        var go = True
        if which == 1:
            total = 29
            launches = 1
        elif which == 2:
            total = 14
            launches = 0
            go = False
        var limits = settings("gpu")
        limits.max_step = 3
        var rig = Rig(limits^)
        rig.input.budgets = server_budget(since_go_total(total))
        rig.input.waiting = _waiting("r1", "r2", "r3")
        assert_equal(len(acquires(rig.tick(at(MINUTE)))), launches, String("total ", total))
        assert_equal(rig.state.records.go.contains("gpu"), go, String("total ", total))
        if go:
            assert_true(rig.state.records.go.get("gpu").value().at == at(MINUTE))
        if launches < 3:
            assert_equal(rig.state.blocked.get("gpu").value(), Blocked.MaxSpendTotal)


def _left_behind(kind_of_a: String) raises -> Records:
    """A gone machine of the pool "a", billed 40 cents (launched at the start,
    gone 40 minutes later), in the records of a scaler that remembers the kind
    `kind_of_a` for its pool "a" (none when it is empty)."""
    var spent = record(Phase.Gone, 60, 0)
    spent.pool = String("a")
    spent.registered = True
    spent.gone_at = Optional[Millis](at(40 * MINUTE))
    var records = Records()
    records.instances.append(spent^)
    if kind_of_a.byte_length() > 0:
        records.pool_kinds.insert(String("a"), kind_of_a.copy())
    return records^


# (ported)
def test_a_removed_pools_spend_still_counts_in_its_kinds_total() raises:
    var kinds = strings("x", "x", "y", "")
    var totals: List[UInt64] = [54, 55, 15, 54]
    var expected: List[Int] = [0, 1, 1, 0]
    for which in range(4):
        var b = settings("b")
        b.kind = String("x")
        var rig = Rig(b^)
        rig.state.records = _left_behind(kinds[which])
        rig.input.budgets = kind_budget("x", month_total(totals[which]))
        rig.input.waiting = _waiting("r1")
        var launches = len(acquires(rig.tick(at(HOUR))))
        assert_equal(
            launches,
            expected[which],
            String("kinds ", kinds[which], " total ", totals[which]),
        )


# (ported)
def test_a_launch_notes_the_kind_of_its_pool() raises:
    var typed = settings("gpu")
    typed.kind = String("x")
    var rig = Rig(typed^)
    rig.input.waiting = _waiting("r1")
    _ = rig.tick(at(0))
    assert_equal(rig.state.records.pool_kinds.get("gpu").value(), "x")
    rig.input.waiting = _waiting("r1", "r2")
    _ = rig.tick(at(MINUTE))
    assert_equal(len(rig.state.records.pool_kinds), 1)

    var bare = Rig(settings("gpu"))
    bare.input.waiting = _waiting("r1")
    _ = bare.tick(at(0))
    assert_equal(len(bare.state.records.pool_kinds), 0)
    assert_false(encode_records(bare.state.records).find("pool_kinds").or_else(-1) >= 0)


# (ported)
def test_launchable_answers_for_the_totals() raises:
    for label in range(2):
        for which in range(2):
            var total = UInt64(75)
            var expected = True
            if which == 1:
                total = 74
                expected = False
            var typed = settings("gpu")
            typed.kind = String("x")
            var rig = Rig(typed^)
            var spent = record(Phase.Gone, 60, 0)
            spent.registered = True
            spent.gone_at = Optional[Millis](at(HOUR))
            rig.state.records.instances = List[Record]()
            rig.state.records.instances.append(spent^)
            if label == 0:
                rig.input.budgets = server_budget(day_total(total))
            else:
                rig.input.budgets = kind_budget("x", day_total(total))
            var allowed = launchable(rig.state, rig.input, at(2 * HOUR), demand())
            assert_equal(
                allowed,
                expected,
                String("server" if label == 0 else "kind", " ", total),
            )
    var rig = Rig(settings("gpu"))
    rig.state.records.instances = List[Record]()
    rig.state.records.instances.append(record(Phase.Gone, 60, 0))
    assert_true(launchable(rig.state, rig.input, at(2 * HOUR), demand()))


def _stray(id: String) -> Held:
    return Held(
        id=HostRef(id),
        acquire="stray-1",
        name=Optional[String](),
        offer="a10",
        zone=Optional[String]("z1"),
        status=HostStatus.Active(),
        ends_unix_seconds=Optional[UInt64](),
    )


# (ported)
def test_an_adopted_orphan_counts_toward_the_totals() raises:
    for which in range(2):
        var total = UInt64(75)
        var expected = 1
        if which == 1:
            total = 74
            expected = 0
        var rig = Rig(settings("gpu"))
        rig.input.budgets = server_budget(day_total(total))
        var held = List[Held]()
        held.append(_stray("i-stray"))
        rig.input.pools[0].held = Optional[List[Held]](held^)
        _ = rig.tick(at(0))
        assert_equal(rig.phase(0), Phase.Orphan)
        rig.input.waiting = _waiting("r1")
        var launches = len(acquires(rig.tick(at(HOUR))))
        assert_equal(launches, expected, String("total ", total))


def _case_budgets(which: Int) -> Budgets:
    if which == 0:
        return server_budget(day_total(30))
    if which == 1:
        return server_budget(since_go_total(30))
    return kind_budget("x", month_total(30))


# (ported)
def test_every_total_holds_across_restarts() raises:
    var labels = strings("day", "since go", "kind month")
    for which in range(3):
        var label = labels[which]
        var limits = settings("gpu")
        limits.kind = String("x")
        var rig = Rig(limits.copy())
        rig.input.budgets = _case_budgets(which)
        rig.input.waiting = _waiting("r1")
        assert_equal(len(acquires(rig.tick(at(MINUTE)))), 1, label)

        var second = restart(rig, limits.copy())
        second.input.waiting = _waiting("r1", "r2")
        assert_equal(len(acquires(second.tick(at(2 * MINUTE)))), 1, label)

        var third = restart(second, limits^)
        third.input.waiting = _waiting("r1", "r2", "r3")
        assert_equal(len(acquires(third.tick(at(3 * MINUTE)))), 0, label)
        assert_equal(third.state.blocked.get("gpu").value(), Blocked.MaxSpendTotal, label)


def main() raises:
    test_the_first_step_of_a_go_checks_each_launch_against_those_staged_before_it()
    test_a_removed_pools_spend_still_counts_in_its_kinds_total()
    test_a_launch_notes_the_kind_of_its_pool()
    test_launchable_answers_for_the_totals()
    test_an_adopted_orphan_counts_toward_the_totals()
    test_every_total_holds_across_restarts()
    print("test_budget_more: PASS")
