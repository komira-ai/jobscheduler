# =============================================================================
# test_kits.mojo: the helpers the other tests of this package share, tested for
# the ways they answer when what they are asked about is not so: a check that
# fails, an error that did not come, a row that is not there, a scenario that
# fails, and the values the Rust code gets from derives.
#
# Mojo-only: there is no Rust test of the helpers. The module headers of
# `js_usage.profile_kit`, `js_usage.tail_kit` and `js_usage.tail_cases_more` say
# what each does.
#
# Catches: a helper that passes when it should fail (so that a test using it
# proves nothing), a scenario runner that loses the name of the scenario that
# failed, a run-minute or profile comparison that ignores a field.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_state import Fake
from js_usage import RunMinute
from js_usage._recorder_host import _sorted
from js_usage.profile_kit import (
    learn,
    open_ps,
    persist_err,
    pk,
    profile_err,
    rig,
    row_bytes,
    run,
    run_err,
)
from js_usage.tail_cases_more import SCENARIOS, run_all, scenario_name
from js_usage.tail_kit import (
    flush_err,
    expect,
    keys_of,
    load_err,
    same_rows,
    sink,
    value_of,
)
from js_usage.testkit import Wrapped, StoreFactory, fresh_fake, put


struct _BrokenFactory(StoreFactory):
    """Fresh fake stores that fail every write."""

    comptime S = Fake

    def __init__(out self):
        pass

    def open(self) raises -> ArcPointer[Wrapped[Fake]]:
        var store = ArcPointer[Wrapped[Fake]](Wrapped[Fake](fresh_fake()))
        store[].set_fail_batch(True)
        return store^


def test_run_minutes_equal_only_when_every_figure_does() raises:
    var a = RunMinute(minute=1, cores_milli=2, ws_bytes=3)
    assert_true(a == RunMinute(minute=1, cores_milli=2, ws_bytes=3))
    assert_false(a != RunMinute(minute=1, cores_milli=2, ws_bytes=3))
    assert_true(a != RunMinute(minute=2, cores_milli=2, ws_bytes=3))
    assert_true(a != RunMinute(minute=1, cores_milli=3, ws_bytes=3))
    assert_true(a != RunMinute(minute=1, cores_milli=2, ws_bytes=4))


def test_the_sort_puts_a_later_smaller_value_first() raises:
    var values = List[UInt128]()
    for v in [5, 3, 9, 1, 3, 7, 0]:
        values.append(UInt128(v))
    var got = _sorted(values)
    var want = List[UInt128]()
    for v in [0, 1, 3, 3, 5, 7, 9]:
        want.append(UInt128(v))
    assert_true(got == want)


def test_profiles_equal_only_when_every_field_does() raises:
    var r = rig()
    var ps = open_ps(r, 1 << 20, 10)
    learn(ps, "a", 10)
    for _ in range(2):
        _ = ps.run_ended(pk("b"), run(), 10)
    var a = ps.profile(pk("a")).value().copy()
    var b = ps.profile(pk("b")).value().copy()
    assert_true(a == a.copy())
    assert_true(a != b)
    var no_fit = a.copy()
    no_fit.fit = Optional[type_of(a.fit.value())]()
    assert_true(a != no_fit)
    assert_true(no_fit != a)
    var other_fit = b.copy()
    other_fit.runs = a.runs
    other_fit.last_used_day = a.last_used_day
    other_fit.bytes = a.bytes
    assert_true(a != other_fit)
    var later = a.copy()
    later.last_used_day += 1
    assert_true(a != later)
    var bigger = a.copy()
    bigger.bytes += 1
    assert_true(a != bigger)


def test_the_profile_helpers_fail_when_nothing_fails() raises:
    var r = rig()
    var ps = open_ps(r, 1 << 20, 10)
    learn(ps, "a", 10)
    var raised = False
    try:
        _ = run_err(ps, "a", run(), 10)
    except:
        raised = True
    assert_true(raised)
    raised = False
    try:
        _ = persist_err(ps)
    except:
        raised = True
    assert_true(raised)
    raised = False
    try:
        _ = profile_err(ps, "a")
    except:
        raised = True
    assert_true(raised)
    raised = False
    try:
        _ = row_bytes(r, "absent")
    except e:
        raised = String(e) == "no row"
    assert_true(raised)


def test_the_tail_helpers_fail_when_nothing_fails() raises:
    var s = sink(ArcPointer[Wrapped[Fake]](Wrapped[Fake](fresh_fake())))
    var raised = False
    try:
        expect(False, "the check")
    except e:
        raised = String(e) == "the check"
    assert_true(raised)
    expect(True, "never")
    raised = False
    try:
        _ = flush_err(s)
    except e:
        raised = String(e) == "the flush did not fail"
    assert_true(raised)
    raised = False
    try:
        _ = load_err(s)
    except e:
        raised = String(e) == "the load did not fail"
    assert_true(raised)


def test_row_lists_compare_by_key_and_bytes() raises:
    var store = fresh_fake()
    put(store, "k/a", List[UInt8](length=1, fill=UInt8(1)))
    put(store, "k/b", List[UInt8](length=1, fill=UInt8(2)))
    var first = store[].scan_prefix("k/")
    var short = store[].scan_prefix("k/a")
    assert_true(same_rows(first, first))
    assert_false(same_rows(first, short))
    put(store, "k/b", List[UInt8](length=1, fill=UInt8(3)))
    assert_false(same_rows(first, store[].scan_prefix("k/")))
    assert_equal(keys_of(first)[1], "k/b")
    assert_equal(value_of(first, "k/a").value()[0], UInt8(1))
    assert_false(Bool(value_of(first, "k/zz")))


def test_a_failing_scenario_is_named_in_its_error() raises:
    assert_equal(
        scenario_name(0), "every_counter_is_stored_in_its_own_row_and_read_back"
    )
    assert_equal(scenario_name(1), "tail_counter_deltas_from_two_writers_both_land")
    assert_equal(scenario_name(2), "a_conflicting_write_is_retried_not_lost")
    assert_equal(
        scenario_name(3), "a_write_beaten_on_every_try_waits_for_the_next_flush"
    )
    assert_equal(
        scenario_name(4),
        "tail_counters_with_other_bucket_edges_are_refused_and_not_misread",
    )
    assert_equal(
        scenario_name(5), "an_edges_row_that_does_not_read_refuses_the_set"
    )
    assert_equal(
        scenario_name(6), "counter_rows_with_no_edges_row_are_refused_and_left"
    )
    assert_equal(scenario_name(7), "a_newer_row_version_is_skipped_not_fatal")
    assert_equal(
        scenario_name(8), "a_store_that_cannot_be_written_costs_counters_only"
    )
    assert_equal(scenario_name(9), "a_flush_with_nothing_waiting_writes_nothing")
    assert_equal(scenario_name(10), "stored_counters_saturate")
    assert_equal(
        scenario_name(11),
        "a_flush_waits_for_one_under_way_and_writes_what_it_put_back",
    )
    assert_equal(
        scenario_name(12), "counts_added_during_a_write_wait_for_the_next_flush"
    )
    assert_equal(
        scenario_name(13), "a_conflict_on_one_row_leaves_no_part_of_a_delta_written"
    )
    assert_equal(
        scenario_name(14), "edges_written_between_a_read_and_a_write_refuse_it"
    )
    assert_equal(
        scenario_name(15),
        "tail_rows_leave_the_node_and_profile_rows_as_they_read",
    )
    assert_equal(SCENARIOS, 16)
    var text = String()
    try:
        run_all(_BrokenFactory())
    except e:
        text = String(e)
    assert_true(text.startswith(scenario_name(0) + ": "))


def test_a_put_that_does_not_commit_fails() raises:
    var store = ArcPointer[Wrapped[Fake]](Wrapped[Fake](fresh_fake()))
    store[].set_fail_batch(True)
    var raised = False
    try:
        put(store, "k", List[UInt8]())
    except e:
        raised = True
    assert_true(raised)


def main() raises:
    test_run_minutes_equal_only_when_every_figure_does()
    test_the_sort_puts_a_later_smaller_value_first()
    test_profiles_equal_only_when_every_field_does()
    test_the_profile_helpers_fail_when_nothing_fails()
    test_the_tail_helpers_fail_when_nothing_fails()
    test_row_lists_compare_by_key_and_bytes()
    test_a_failing_scenario_is_named_in_its_error()
    test_a_put_that_does_not_commit_fails()
    print("test_kits: PASS")
