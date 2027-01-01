# =============================================================================
# test_whole_holder.mojo: whole holders (`set_whole_holder`): an operation of
# another kind than whole-machine the caller names as holding its worker whole,
# as a whole-node lease placed as an action that owns its worker is. Its worker
# is whole already while the lease holds it: it is never marked for a
# whole-machine request, and the caps count it once, as held. Every time is farm
# time fed to the scheduler; nothing waits.
#
# The port of crates/js-sched/tests/whole_holder.rs: the tests
# `a_worker_a_whole_holder_holds_is_never_marked`,
# `a_whole_holder_counts_toward_max_whole_node` and
# `a_whole_holders_worker_is_free_once_its_lease_ends`.
#
# Differences from the Rust tests: each `both_rules!` test is a body function run
# once for each placement rule of `js_sched.testing_whole.rules()`; the rig is
# `js_sched.testing_whole`.
#
# Catches: a worker a whole holder holds taken for a worker a whole-machine
# request may drain; a whole holder not counted by the caps; the standing
# outliving the lease (the worker would stay whole with nothing on it).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.scheduler.whole_api import set_whole_holder, whole_wait
from js_sched.testing_whole import ask_holder, holder_busy, marked, rules, w
from js_sched.admission.config import LoadConfig
from js_sched.whole.drain import WholeWait
from js_whole.caps import Blocked


def _a_worker_a_whole_holder_holds_is_never_marked(rule: LoadConfig) raises:
    var plain = holder_busy(rule, 9, "")
    var op = ask_holder(plain.f)
    assert_true(marked(plain.f, op).value() == w("a"))
    var held = holder_busy(rule, 9, "a")
    op = ask_holder(held.f)
    assert_true(marked(held.f, op).value() == w("b"))
    var both = holder_busy(rule, 9, "a")
    set_whole_holder(both.f.s, both.grants[1].operation)
    op = ask_holder(both.f)
    assert_false(Bool(marked(both.f, op)))
    assert_false(Bool(both.f.held_for(op)))


def _a_whole_holder_counts_toward_max_whole_node(rule: LoadConfig) raises:
    var f = holder_busy(rule, 1, "a")
    var op = ask_holder(f.f)
    assert_true(whole_wait(f.f.s, op).value() == WholeWait.Cap(Blocked.Ceiling()))
    assert_false(Bool(marked(f.f, op)))


def _a_whole_holders_worker_is_free_once_its_lease_ends(rule: LoadConfig) raises:
    var f = holder_busy(rule, 9, "a")
    set_whole_holder(f.f.s, f.grants[1].operation)
    var op = ask_holder(f.f)
    f.f.finish(f.grants[0])
    var now = f.f.now + 1_000
    var granted = f.f.advance(now)
    assert_equal(len(granted), 1)
    assert_true(granted[0].operation == op)
    assert_true(granted[0].worker == w("a"))


def test_a_worker_a_whole_holder_holds_is_never_marked() raises:
    for rule in rules():
        _a_worker_a_whole_holder_holds_is_never_marked(rule)


def test_a_whole_holder_counts_toward_max_whole_node() raises:
    for rule in rules():
        _a_whole_holder_counts_toward_max_whole_node(rule)


def test_a_whole_holders_worker_is_free_once_its_lease_ends() raises:
    for rule in rules():
        _a_whole_holders_worker_is_free_once_its_lease_ends(rule)


def main() raises:
    test_a_worker_a_whole_holder_holds_is_never_marked()
    test_a_whole_holder_counts_toward_max_whole_node()
    test_a_whole_holders_worker_is_free_once_its_lease_ends()
    print("test_whole_holder: PASS")
