# =============================================================================
# test_cordon.mojo: cordon and drain: an operator takes a worker out of
# placement without stopping its work.
#
# crates/js-sched/src/cordon.rs has no test of its own; its rules are tested
# through the scheduler in crates/js-sched/tests/cordon.rs. The halves of
# those tests that `Cordons` decides alone are ported here, under their Rust
# names: `a_cordoned_worker_gets_no_new_lease_and_keeps_its_running_ones` (the
# cordon and the uncordon), `a_cordon_holds_across_registrations_and_before_
# the_first` (a cordon names a worker, whatever the scheduler knows of it),
# `a_drain_waits_for_leases_and_never_gives_them_up` and `a_drain_pauses_at_
# its_deadline_and_stays_paused`. The halves about placement and the leases
# themselves come with the scheduler, in a later part of this port. Then
# tests of what those leave unrun: an idle worker past its deadline drains
# rather than pauses, a drain restarts with its new deadline, an uncordon of a
# worker with no cordon, the drains of several workers move on each by its own
# leases and deadline, the deadline each kind carries, and the equality Rust
# derives.
#
# Catches: a cordon placement does not skip, one that survives an uncordon, or
# one that resets a drain under way; a drain that reports drained while a
# lease runs, never reports drained once the last lease ends, pauses before
# its deadline (`>` for `>=`), never pauses, or resumes by itself once paused;
# a second drain that does not restart a paused one; a drain that pauses an
# idle worker at its deadline; one worker's leases or deadline moving another
# worker's drain.
# =============================================================================

from std.testing import assert_false, assert_true

from js_sched import Cordon, Cordons
from js_types.sched import FarmTime, WorkerId


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _secs(s: UInt64) -> FarmTime:
    return FarmTime.from_millis(s * 1_000)


def _none() -> List[WorkerId]:
    return List[WorkerId]()


def _only(name: String) -> List[WorkerId]:
    var out = List[WorkerId]()
    out.append(_w(name))
    return out^


def _is(cordons: Cordons, name: String, expected: Cordon) -> Bool:
    var got = cordons.get(_w(name))
    return Bool(got) and got.value() == expected


def test_a_cordoned_worker_gets_no_new_lease_and_keeps_its_running_ones() raises:
    var c = Cordons()
    assert_false(c.skips(_w("a")))
    assert_false(Bool(c.get(_w("a"))))
    c.cordon(_w("a"))
    assert_true(c.skips(_w("a")))
    assert_true(_is(c, "a", Cordon.Cordoned))
    assert_false(c.skips(_w("b")))
    # A plain cordon waits for nothing: its leases run on, held or not.
    c.progress(_secs(100), _only("a"))
    assert_true(_is(c, "a", Cordon.Cordoned))
    c.progress(_secs(200), _none())
    assert_true(_is(c, "a", Cordon.Cordoned))
    c.uncordon(_w("a"))
    assert_false(c.skips(_w("a")))
    assert_false(Bool(c.get(_w("a"))))
    c.cordon(_w("b"))
    assert_true(c.skips(_w("b")))
    assert_false(c.skips(_w("a")))


def test_a_cordon_holds_across_registrations_and_before_the_first() raises:
    # A cordon names a worker, not a session: it is kept for a worker nothing
    # has heard of, and cordoning again changes nothing.
    var c = Cordons()
    c.cordon(_w("a"))
    c.cordon(_w("b"))
    c.cordon(_w("b"))
    assert_true(_is(c, "a", Cordon.Cordoned))
    assert_true(_is(c, "b", Cordon.Cordoned))
    assert_true(c.skips(_w("a")) and c.skips(_w("b")))


def test_a_drain_waits_for_leases_and_never_gives_them_up() raises:
    var c = Cordons()
    c.drain(_w("a"), _secs(60))
    assert_true(c.skips(_w("a")))
    assert_true(_is(c, "a", Cordon.Draining(_secs(60))))
    var times = List[UInt64]()
    times.append(10)
    times.append(20)
    times.append(59)
    for t in times:
        c.progress(_secs(t), _only("a"))
        assert_true(_is(c, "a", Cordon.Draining(_secs(60))))
    # A cordon while draining keeps the drain.
    c.cordon(_w("a"))
    assert_true(_is(c, "a", Cordon.Draining(_secs(60))))
    # The last lease ended: drained, and still skipped.
    c.progress(_secs(59), _none())
    assert_true(_is(c, "a", Cordon.Drained))
    assert_true(c.skips(_w("a")))
    # An idle worker drains at once, and a drained worker is still skipped.
    c.drain(_w("b"), _secs(100))
    c.progress(_secs(59), _none())
    assert_true(_is(c, "b", Cordon.Drained))
    assert_true(c.skips(_w("b")))
    # A drained worker stays drained, whatever it holds later.
    c.progress(_secs(500), _only("a"))
    assert_true(_is(c, "a", Cordon.Drained))


def test_a_drain_pauses_at_its_deadline_and_stays_paused() raises:
    var c = Cordons()
    c.drain(_w("a"), _secs(10))
    c.progress(_secs(9), _only("a"))
    assert_true(_is(c, "a", Cordon.Draining(_secs(10))))
    c.progress(FarmTime.from_millis(9_999), _only("a"))
    assert_true(_is(c, "a", Cordon.Draining(_secs(10))))
    c.progress(_secs(10), _only("a"))
    assert_true(_is(c, "a", Cordon.Paused(_secs(10))))
    assert_true(c.skips(_w("a")))
    # The lease ended: nothing proceeds by itself.
    c.progress(_secs(11), _none())
    assert_true(_is(c, "a", Cordon.Paused(_secs(10))))
    # A cordon leaves the pause as it is; a second drain restarts it.
    c.cordon(_w("a"))
    assert_true(_is(c, "a", Cordon.Paused(_secs(10))))
    c.drain(_w("a"), _secs(30))
    assert_true(_is(c, "a", Cordon.Draining(_secs(30))))
    c.progress(_secs(12), _none())
    assert_true(_is(c, "a", Cordon.Drained))


def test_an_idle_worker_past_its_deadline_drains_rather_than_pauses() raises:
    var c = Cordons()
    c.drain(_w("a"), _secs(10))
    c.progress(_secs(10), _none())
    assert_true(_is(c, "a", Cordon.Drained))
    var d = Cordons()
    d.drain(_w("a"), _secs(10))
    d.progress(_secs(1_000), _none())
    assert_true(_is(d, "a", Cordon.Drained))


def test_a_drain_restarts_with_its_new_deadline() raises:
    var c = Cordons()
    c.drain(_w("a"), _secs(10))
    c.drain(_w("a"), _secs(30))
    assert_true(_is(c, "a", Cordon.Draining(_secs(30))))
    c.progress(_secs(20), _only("a"))
    assert_true(_is(c, "a", Cordon.Draining(_secs(30))))
    # A shorter deadline replaces a longer one too.
    c.drain(_w("a"), _secs(5))
    c.progress(_secs(20), _only("a"))
    assert_true(_is(c, "a", Cordon.Paused(_secs(5))))
    # A drain after a drained one starts over.
    c.drain(_w("a"), _secs(40))
    c.progress(_secs(21), _none())
    assert_true(_is(c, "a", Cordon.Drained))
    c.drain(_w("a"), _secs(60))
    assert_true(_is(c, "a", Cordon.Draining(_secs(60))))
    c.progress(_secs(60), _only("a"))
    assert_true(_is(c, "a", Cordon.Paused(_secs(60))))


def test_an_uncordon_ends_any_cordon_and_of_an_uncordoned_worker_changes_nothing() raises:
    var c = Cordons()
    c.uncordon(_w("a"))
    assert_false(c.skips(_w("a")))
    c.cordon(_w("a"))
    c.drain(_w("b"), _secs(10))
    c.drain(_w("p"), _secs(10))
    c.progress(_secs(10), _only("p"))
    assert_true(_is(c, "p", Cordon.Paused(_secs(10))))
    c.drain(_w("d"), _secs(10))
    c.progress(_secs(10), _only("p"))
    assert_true(_is(c, "d", Cordon.Drained))
    c.uncordon(_w("x"))
    assert_true(c.skips(_w("a")) and c.skips(_w("b")) and c.skips(_w("p")) and c.skips(_w("d")))
    var names = List[String]()
    names.append("a")
    names.append("b")
    names.append("p")
    names.append("d")
    for name in names:
        c.uncordon(_w(name))
        assert_false(c.skips(_w(name)))
        assert_false(Bool(c.get(_w(name))))
    c.uncordon(_w("a"))
    assert_false(c.skips(_w("a")))


def test_each_drain_moves_on_by_its_own_leases_and_deadline() raises:
    var c = Cordons()
    c.drain(_w("c"), _secs(30))
    c.drain(_w("a"), _secs(10))
    c.drain(_w("b"), _secs(20))
    c.cordon(_w("z"))
    var holding = List[WorkerId]()
    holding.append(_w("a"))
    holding.append(_w("c"))
    c.progress(_secs(10), holding)
    assert_true(_is(c, "a", Cordon.Paused(_secs(10))))
    assert_true(_is(c, "b", Cordon.Drained))
    assert_true(_is(c, "c", Cordon.Draining(_secs(30))))
    assert_true(_is(c, "z", Cordon.Cordoned))
    c.progress(_secs(30), _only("a"))
    assert_true(_is(c, "a", Cordon.Paused(_secs(10))))
    assert_true(_is(c, "c", Cordon.Drained))


def test_each_kind_of_cordon_carries_its_deadline() raises:
    assert_false(Bool(Cordon.Cordoned.deadline()))
    assert_false(Bool(Cordon.Drained.deadline()))
    assert_true(Cordon.Draining(_secs(5)).deadline().value() == _secs(5))
    assert_true(Cordon.Paused(_secs(6)).deadline().value() == _secs(6))


def test_cordons_are_equal_only_with_the_same_kind_and_deadline() raises:
    var all = List[Cordon]()
    all.append(Cordon.Cordoned)
    all.append(Cordon.Draining(_secs(5)))
    all.append(Cordon.Drained)
    all.append(Cordon.Paused(_secs(5)))
    for i in range(len(all)):
        assert_true(all[i] == all[i].copy())
        for j in range(len(all)):
            if i != j:
                assert_false(all[i] == all[j])
                assert_true(all[i] != all[j])
    assert_false(Cordon.Draining(_secs(5)) == Cordon.Draining(_secs(6)))
    assert_false(Cordon.Paused(_secs(5)) == Cordon.Paused(_secs(6)))


def main() raises:
    test_a_cordoned_worker_gets_no_new_lease_and_keeps_its_running_ones()
    test_a_cordon_holds_across_registrations_and_before_the_first()
    test_a_drain_waits_for_leases_and_never_gives_them_up()
    test_a_drain_pauses_at_its_deadline_and_stays_paused()
    test_an_idle_worker_past_its_deadline_drains_rather_than_pauses()
    test_a_drain_restarts_with_its_new_deadline()
    test_an_uncordon_ends_any_cordon_and_of_an_uncordoned_worker_changes_nothing()
    test_each_drain_moves_on_by_its_own_leases_and_deadline()
    test_each_kind_of_cordon_carries_its_deadline()
    test_cordons_are_equal_only_with_the_same_kind_and_deadline()
    print("test_cordon: PASS")
