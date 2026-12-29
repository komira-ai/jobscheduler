# =============================================================================
# test_scale_marks.mojo: the marks of scale-down: `drain`, `undrain`,
# `release_host` and `remove`. When a mark is refused for a busy host, and the
# rule that a host is released only while it is quiet, including every order in
# which a drain, a release and a report of work can reach the registry. The
# registry is driven directly on a manual clock; nothing sleeps and no test
# asserts how long anything takes.
#
# The port of crates/js-registry/tests/scale_marks.rs: every test.
#
# Catches: a mark that is not visible in the listing, a repeat call that errors,
# a releasing mark that a later call undoes, a retire that waits for quiet or
# cuts work, a quiet check that does not read the host's list, a release that
# trusts the drain's earlier check, a remove that frees nothing or removes a
# host in use, a mark that outlives the host or that a hello drops, and a mirror
# that leaves a mark the rows dropped.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry import Busy, OrderedMap
from js_registry.testing import (
    Fixture,
    busy_is,
    cred,
    fixture,
    hello,
    host,
    host_view,
    mark_text,
    try_drain,
    try_release,
    try_remove,
    try_retire,
    try_undrain,
)
from js_types import HostId, HostMark, HostState
from js_wire import HeldRun, HeldState


def beat_listing(fx: Fixture, name: String, epoch: UInt64, runs: List[String]) raises:
    """A heartbeat of `name` that lists `runs`."""
    var message = fx.heartbeat(name, epoch)
    for run in runs:
        message.held.append(HeldRun(run, HeldState.Running))
    _ = fx.registry.heartbeat(message, cred("t"))


def one(run: String) -> List[String]:
    var out = List[String]()
    out.append(run)
    return out^


def none() -> List[String]:
    return List[String]()


def is_ok(got: Optional[Busy]) -> Bool:
    return not got


# (ported)
def test_a_quiet_host_is_marked_and_unmarked() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    assert_equal(mark_text(fx, "a"), "none")
    assert_true(is_ok(try_undrain(fx, "a")))
    assert_true(is_ok(try_drain(fx, "a")))
    assert_equal(mark_text(fx, "a"), "Draining")
    assert_true(is_ok(try_drain(fx, "a")))
    assert_true(is_ok(try_undrain(fx, "a")))
    assert_equal(mark_text(fx, "a"), "none")
    assert_true(is_ok(try_drain(fx, "a")))
    assert_true(is_ok(try_release(fx, "a")))
    assert_equal(mark_text(fx, "a"), "Releasing")
    assert_true(is_ok(try_release(fx, "a")))
    assert_equal(mark_text(fx, "a"), "Releasing")


# (ported)
def test_a_call_that_does_not_fit_the_mark_is_refused() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    assert_true(busy_is(try_drain(fx, "ghost"), Busy.UnknownHost))
    assert_true(busy_is(try_undrain(fx, "ghost"), Busy.UnknownHost))
    assert_true(busy_is(try_release(fx, "ghost"), Busy.UnknownHost))
    assert_true(busy_is(try_release(fx, "a"), Busy.NotDraining))
    assert_equal(mark_text(fx, "a"), "none")
    assert_true(is_ok(try_drain(fx, "a")))
    assert_true(is_ok(try_release(fx, "a")))
    assert_true(busy_is(try_drain(fx, "a"), Busy.Releasing))
    assert_true(busy_is(try_undrain(fx, "a"), Busy.Releasing))
    assert_equal(mark_text(fx, "a"), "Releasing")


# (ported)
def test_retire_marks_a_busy_host_and_cuts_nothing() raises:
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    _ = fx.join("b", "t")
    beat_listing(fx, "a", epoch, one("r1"))
    assert_true(busy_is(try_drain(fx, "a"), Busy.Runs))
    assert_true(is_ok(try_retire(fx, "a")))
    assert_true(is_ok(try_retire(fx, "a")))
    assert_equal(mark_text(fx, "a"), "Draining")
    assert_true(host_view(fx, "a").releasing)
    assert_true(busy_is(try_release(fx, "a"), Busy.Runs))
    beat_listing(fx, "a", epoch, none())
    assert_true(is_ok(try_release(fx, "a")))
    assert_true(busy_is(try_retire(fx, "a"), Busy.Releasing))
    assert_equal(mark_text(fx, "a"), "Releasing")
    assert_true(busy_is(try_retire(fx, "ghost"), Busy.UnknownHost))


# (ported)
def test_drain_refuses_a_host_that_lists_a_run() raises:
    var fx = fixture(1)
    var epoch = fx.join("a", "t")
    beat_listing(fx, "a", epoch, one("r1"))
    assert_true(busy_is(try_drain(fx, "a"), Busy.Runs))
    assert_equal(mark_text(fx, "a"), "none")
    beat_listing(fx, "a", epoch, none())
    assert_true(is_ok(try_drain(fx, "a")))


# (ported)
def test_release_host_refuses_a_host_that_became_busy_after_the_drain() raises:
    var fx = fixture(1)
    var epoch = fx.join("a", "t")
    assert_true(is_ok(try_drain(fx, "a")))
    beat_listing(fx, "a", epoch, one("r1"))
    assert_true(busy_is(try_release(fx, "a"), Busy.Runs))
    assert_equal(mark_text(fx, "a"), "Draining")
    beat_listing(fx, "a", epoch, none())
    assert_true(is_ok(try_release(fx, "a")))
    assert_equal(mark_text(fx, "a"), "Releasing")


comptime DRAIN = 0
comptime REPORT_RUN = 1
comptime RELEASE = 2


def orders(ops: List[Int]) -> List[List[Int]]:
    """Every order of `ops`."""
    if len(ops) <= 1:
        var single = List[List[Int]]()
        single.append(ops.copy())
        return single^
    var all = List[List[Int]]()
    for at in range(len(ops)):
        var rest = ops.copy()
        var first = rest.pop(at)
        var tails = orders(rest)
        for tail in tails:
            var order = List[Int]()
            order.append(first)
            for op in tail:
                order.append(op)
            all.append(order^)
    return all^


struct Tally(Movable):
    """What the orders produced, so the test can see that each outcome
    happened."""

    var drained: Int
    var drain_busy_runs: Int
    var released: Int
    var release_busy_runs: Int
    var release_not_draining: Int

    def __init__(out self):
        self.drained = 0
        self.drain_busy_runs = 0
        self.released = 0
        self.release_busy_runs = 0
        self.release_not_draining = 0


def play(order: List[Int], mut tally: Tally) raises:
    """Plays `order` on a pool of one host and checks the rule after every call:
    a drain or a release that succeeded found the host with no run listed."""
    var fx = fixture(1)
    var epoch = fx.join("a", "t")
    var run_listed = False
    for op in order:
        if op == DRAIN:
            var got = try_drain(fx, "a")
            if not got:
                assert_false(run_listed, "drained a busy host")
                tally.drained += 1
            elif busy_is(got, Busy.Runs):
                tally.drain_busy_runs += 1
            else:
                raise Error("drain answered " + String(got.value()))
        elif op == REPORT_RUN:
            beat_listing(fx, "a", epoch, one("r1"))
            run_listed = True
        else:
            var got = try_release(fx, "a")
            if not got:
                assert_false(run_listed, "released a busy host")
                tally.released += 1
            elif busy_is(got, Busy.Runs):
                tally.release_busy_runs += 1
            elif busy_is(got, Busy.NotDraining):
                tally.release_not_draining += 1
            else:
                raise Error("release answered " + String(got.value()))
    assert_true(host_view(fx, "a").state == HostState.Live)


# (ported)
def test_a_host_is_released_only_while_quiet_in_every_order() raises:
    var tally = Tally()
    var ops = List[Int]()
    ops.append(DRAIN)
    ops.append(REPORT_RUN)
    ops.append(RELEASE)
    var all = orders(ops)
    assert_equal(len(all), 6)
    for order in all:
        play(order, tally)
    assert_true(tally.drained > 0, "no order produced: drained")
    assert_true(tally.drain_busy_runs > 0, "no order produced: drain busy for a run")
    assert_true(tally.released > 0, "no order produced: released")
    assert_true(tally.release_busy_runs > 0, "no order produced: release busy for a run")
    assert_true(tally.release_not_draining > 0, "no order produced: release of an unmarked host")


# (ported)
def test_remove_drops_a_releasing_host_and_frees_its_place() raises:
    var fx = fixture(1)
    _ = fx.join("a", "t")
    assert_true(busy_is(try_remove(fx, "a"), Busy.NotReleasing))
    assert_true(is_ok(try_drain(fx, "a")))
    assert_true(busy_is(try_remove(fx, "a"), Busy.NotReleasing))
    assert_true(is_ok(try_release(fx, "a")))
    _ = fx.refused_hello(hello("b"), cred("t"))  # the pool of one is full
    assert_true(is_ok(try_remove(fx, "a")))
    assert_equal(len(fx.registry.hosts()), 0)
    assert_equal(len(fx.registry.bindings()), 0)
    assert_true(is_ok(try_remove(fx, "a")))
    assert_true(is_ok(try_remove(fx, "ghost")))
    _ = fx.join("b", "t")
    assert_true(is_ok(try_drain(fx, "b")))
    assert_true(is_ok(try_release(fx, "b")))
    assert_true(is_ok(try_remove(fx, "b")))
    _ = fx.join("a", "t")
    assert_equal(mark_text(fx, "a"), "none")


# (ported)
def test_a_mark_survives_a_new_hello() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    _ = fx.join("b", "t")
    assert_true(is_ok(try_drain(fx, "a")))
    assert_true(is_ok(try_drain(fx, "b")))
    assert_true(is_ok(try_release(fx, "b")))
    fx.pass_grace()
    assert_true(host_view(fx, "a").state == HostState.Lost)
    _ = fx.join("a", "t")
    _ = fx.join("b", "t")
    assert_equal(mark_text(fx, "a"), "Draining")
    assert_equal(mark_text(fx, "b"), "Releasing")


# (ported)
def test_a_new_hello_keeps_a_retired_host_retired() raises:
    var fx = fixture(1)
    _ = fx.join("a", "t")
    assert_true(is_ok(try_retire(fx, "a")))
    fx.pass_grace()
    assert_true(host_view(fx, "a").state == HostState.Lost)
    _ = fx.join("a", "t")
    assert_equal(mark_text(fx, "a"), "Draining")


# (ported)
def test_mirror_marks_sets_clears_ignores_unknown_hosts_and_keeps_ending() raises:
    var fx = fixture(5)
    for name in ["a", "b", "c", "d"]:
        _ = fx.join(name, "t")
    assert_true(is_ok(try_drain(fx, "c")))
    fx.registry.mark_ending(host("ghost"))
    var rows = OrderedMap[HostId, HostMark]()
    rows.insert(host("a"), HostMark.Draining)
    rows.insert(host("b"), HostMark.Releasing)
    rows.insert(host("d"), HostMark.Held)
    rows.insert(host("nobody"), HostMark.Draining)
    fx.registry.mirror_marks(rows)
    assert_equal(mark_text(fx, "a"), "Draining")
    assert_equal(mark_text(fx, "b"), "Releasing")
    assert_equal(mark_text(fx, "c"), "none")
    assert_equal(mark_text(fx, "d"), "none")
    for view in fx.registry.hosts():
        assert_true(view.id != host("nobody"))
    fx.registry.mirror_marks(OrderedMap[HostId, HostMark]())
    assert_equal(mark_text(fx, "a"), "none")
    assert_equal(mark_text(fx, "b"), "none")
    _ = fx.join("ghost", "t")
    assert_equal(mark_text(fx, "ghost"), "Releasing")


def test_busy_reads_as_the_rust_sentences_and_compares_by_variant() raises:
    """Mojo-only: the texts of the five refusals and their equality; catches a
    text that drifts from the Rust message."""
    assert_equal(String(Busy.UnknownHost), "the registry does not hold the host")
    assert_equal(String(Busy.Runs), "the host has runs")
    assert_equal(String(Busy.NotDraining), "the host is not draining")
    assert_equal(String(Busy.NotReleasing), "the host is not releasing")
    assert_equal(String(Busy.Releasing), "the host is releasing")
    assert_true(Busy.Runs == Busy.Runs)
    assert_true(Busy.Runs != Busy.Releasing)


def main() raises:
    test_a_quiet_host_is_marked_and_unmarked()
    test_a_call_that_does_not_fit_the_mark_is_refused()
    test_retire_marks_a_busy_host_and_cuts_nothing()
    test_drain_refuses_a_host_that_lists_a_run()
    test_release_host_refuses_a_host_that_became_busy_after_the_drain()
    test_a_host_is_released_only_while_quiet_in_every_order()
    test_remove_drops_a_releasing_host_and_frees_its_place()
    test_a_mark_survives_a_new_hello()
    test_a_new_hello_keeps_a_retired_host_retired()
    test_mirror_marks_sets_clears_ignores_unknown_hosts_and_keeps_ending()
    test_busy_reads_as_the_rust_sentences_and_compares_by_variant()
    print("test_scale_marks: PASS")
