# =============================================================================
# test_node_usage_faults.mojo: what the sink does when its store fails: a run that
# cannot be written, a prune whose profile half fails, and history reads that fail.
#
# Behaviour tests of the failure arms of crates/js-lease-server/src/usage_js.rs
# (`run_ended`, `prune`, `ended_rows`, `ended_rows_after`), which the Rust tests
# reach through the same `Flaky` store.
#
# Differences from the Rust tests: the store that fails on cue is
# `js_usage.testkit.Wrapped` over `Fake`; a key is marked used past its stored day
# through the sink's own profile store, as the owner of the sink would.
#
# Catches: a failed run write taken as taught; a failed profile prune swallowed; a
# failed history read answered as an empty history.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_usage import EndedQuery

from js_server_usage.testing import finished, profile, rig


def test_a_run_whose_write_fails_is_raised_and_not_taught() raises:
    var r = rig()
    var key = profile("est.row-1")
    r.flaky.set_fail_batch(True)
    var failed = False
    try:
        finished(r.sink, key, 10)
    except e:
        failed = True
        assert_true(e.text.find("boom").or_else(-1) >= 0)
    assert_true(failed)
    r.flaky.set_fail_batch(False)
    assert_true(not r.sink.key_profile(key))


def test_a_prune_whose_profile_half_fails_raises_that_failure() raises:
    var r = rig()
    var key = profile("est.row-1")
    finished(r.sink, key, 10)
    r.sink._inner[].profiles.touch(key, 20)
    r.flaky.set_fail_batch(True)
    var failed = False
    try:
        r.sink.prune(20)
    except e:
        failed = True
        assert_true(e.text.find("boom").or_else(-1) >= 0)
    assert_true(failed)
    r.flaky.set_fail_batch(False)
    r.sink.prune(20)
    assert_equal(r.sink.key_profile(key).value().last_used_day, UInt64(20))


def test_a_history_read_that_fails_is_raised() raises:
    var r = rig()
    r.flaky.set_fail_scan(True)
    var range_failed = False
    try:
        _ = r.sink.ended_rows(0, UInt64.MAX, 10)
    except e:
        range_failed = True
        assert_true(e.text.find("boom").or_else(-1) >= 0)
    assert_true(range_failed)
    var page_failed = False
    try:
        _ = r.sink.ended_rows_after(
            EndedQuery(
                after=None,
                from_ms=0,
                before_ms=None,
                host=None,
                id=None,
                limit=2,
            )
        )
    except e:
        page_failed = True
        assert_true(e.text.find("boom").or_else(-1) >= 0)
    assert_true(page_failed)


def main() raises:
    test_a_run_whose_write_fails_is_raised_and_not_taught()
    test_a_prune_whose_profile_half_fails_raises_that_failure()
    test_a_history_read_that_fails_is_raised()
    print("test_node_usage_faults: PASS")
