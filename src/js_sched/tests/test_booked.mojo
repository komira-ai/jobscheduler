# =============================================================================
# test_booked.mojo: the booked rule as a setting, and the way a suite runs under
# both rules.
#
# The port of the two tests `both_rules!` makes for each test it declares, in
# crates/js-sched/tests/booked/mod.rs: `booked_rule` and `load_rule`. Each runs
# a body under one rule after checking the rule it runs under (the canary): the
# booked rule places by the booked layout (`PlacementLoad.Off`), the default is
# placement by load (`PlacementLoad.On`).
#
# Differences from the Rust tests: the macro runs one body under a thread-local
# `current()`; a Mojo test takes the rule as an argument, so the body here is a
# whole-node farm placing one lease under `rules()[i]`, and the canary checks
# `is_booked` and the mode of that rule.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.scheduler.core import Scheduler, with_load_config
from js_sched.testing_whole import Farm, booked, is_booked, rules, secs, w


def _the_test_body(rule: LoadConfig) raises:
    """The body a `both_rules!` test shares between the two rules: one worker
    takes one action and the farm names the worker the start went to."""
    var s = Scheduler(1)
    with_load_config(s, rule.copy())
    var f = Farm(s^)
    f.worker("a")
    var grant = f.lease(secs(60))
    assert_true(grant.worker == w("a"))


def test_booked_rule() raises:
    var rule = rules()[0].copy()
    assert_true(rule.mode == PlacementLoad.Off)
    assert_true(is_booked(rule))
    assert_true(rule == booked())
    _the_test_body(rule)


def test_load_rule() raises:
    var rule = rules()[1].copy()
    assert_true(rule.mode == PlacementLoad.On)
    assert_false(is_booked(rule))
    assert_true(rule == LoadConfig.default())
    assert_equal(len(rules()), 2)
    _the_test_body(rule)


def main() raises:
    test_booked_rule()
    test_load_rule()
    print("test_booked: PASS")
