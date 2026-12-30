# =============================================================================
# test_abort_lines.mojo: the lines `abort` prints and the calls it makes, over
# a target in memory.
#
# The port of `a_dry_run_prints_and_stops_nothing` and
# `an_apply_stops_the_plan_only_and_carries_on_past_a_refusal` of
# crates/js-watch/tests/abort.rs, with the failure of a plan and the sum of
# the prices (section 4.5 of the port plan). Nothing here dials anything.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_watch import FakeTarget, Plan, abort, doomed


def _plan() -> Plan:
    var plan = Plan()
    plan.doomed.append(doomed("i-1", "region-a", Optional[UInt64](129)))
    plan.doomed.append(doomed("i-2", "region-b", None))
    plan.left_alone.append(doomed("i-3", "region-a", Optional[UInt64](75)))
    return plan^


def _joined(lines: List[String]) -> String:
    """The lines, one per line."""
    var text = String()
    for i in range(len(lines)):
        text += lines[i]
        text += "\n"
    return text^


def _calls(target: FakeTarget) -> String:
    var calls = target.calls()
    var text = String()
    for i in range(len(calls)):
        if i > 0:
            text += ","
        text += calls[i]
    return text^


def test_a_dry_run_prints_and_stops_nothing() raises:
    var target = FakeTarget(_plan(), List[String]())
    var outcome = abort(target, "js", False)
    assert_equal(_calls(target), "plan")
    assert_equal(outcome.stopped, 0)
    assert_equal(outcome.failed, 0)
    assert_equal(
        _joined(outcome.lines),
        (
            "abort (dry run): cloud fakecloud, scheduler js\n"
            "would stop i-1 gpu_1x_fake region-a 1.29 USD/h\n"
            "would stop i-2 gpu_1x_fake region-b price unknown\n"
            "left alone (some marks, not all; never touched): i-3 gpu_1x_fake region-a 0.75 USD/h\n"
            "total: 2 instance(s), 1.29 USD/hour (1 without a price)\n"
            "dry run: nothing was stopped; run again with --apply to stop them\n"
        ),
    )


def test_an_apply_stops_the_plan_only_and_carries_on_past_a_refusal() raises:
    var refuse: List[String] = ["i-1"]
    var target = FakeTarget(_plan(), refuse^)
    var outcome = abort(target, "js", True)
    assert_equal(_calls(target), "plan,stop i-1,stop i-2")
    assert_equal(outcome.stopped, 1)
    assert_equal(outcome.failed, 1)
    assert_equal(
        _joined(outcome.lines),
        (
            "abort (APPLY): cloud fakecloud, scheduler js\n"
            "stopping i-1 gpu_1x_fake region-a 1.29 USD/h\n"
            "  FAILED i-1: the fake refuses this one\n"
            "stopping i-2 gpu_1x_fake region-b price unknown\n"
            "left alone (some marks, not all; never touched): i-3 gpu_1x_fake region-a 0.75 USD/h\n"
            "total: 2 instance(s), 1.29 USD/hour (1 without a price)\n"
            "stopped 1, failed 1; list again to see them gone\n"
        ),
    )


def test_an_empty_plan_prints_a_zero_total() raises:
    var target = FakeTarget(Plan(), List[String]())
    var outcome = abort(target, "js", True)
    assert_equal(_calls(target), "plan")
    assert_equal(
        _joined(outcome.lines),
        (
            "abort (APPLY): cloud fakecloud, scheduler js\n"
            "total: 0 instance(s), 0.00 USD/hour (0 without a price)\n"
            "stopped 0, failed 0; list again to see them gone\n"
        ),
    )


def test_the_sum_counts_the_priced_instances_only_and_pads_the_cents() raises:
    var plan = Plan()
    plan.doomed.append(doomed("a", "r", Optional[UInt64](5)))
    plan.doomed.append(doomed("b", "r", Optional[UInt64](100)))
    plan.doomed.append(doomed("c", "r", None))
    plan.doomed.append(doomed("d", "r", Optional[UInt64](1999)))
    var target = FakeTarget(plan^, List[String]())
    var outcome = abort(target, "js", False)
    assert_equal(outcome.lines[1], "would stop a gpu_1x_fake r 0.05 USD/h")
    assert_equal(outcome.lines[2], "would stop b gpu_1x_fake r 1.00 USD/h")
    assert_equal(outcome.lines[5], "total: 4 instance(s), 21.04 USD/hour (1 without a price)")


def test_a_plan_that_cannot_be_made_ends_the_abort_before_a_stop() raises:
    var target = FakeTarget(_plan(), List[String]())
    target.fail_plan("the account cannot be listed")
    var said = String()
    try:
        _ = abort(target, "js", True)
    except e:
        said = String(e)
    assert_equal(said, "the account cannot be listed")
    assert_equal(_calls(target), "plan")


def main() raises:
    test_a_dry_run_prints_and_stops_nothing()
    test_an_apply_stops_the_plan_only_and_carries_on_past_a_refusal()
    test_an_empty_plan_prints_a_zero_total()
    test_the_sum_counts_the_priced_instances_only_and_pads_the_cents()
    test_a_plan_that_cannot_be_made_ends_the_abort_before_a_stop()
    print("test_abort_lines: PASS")
