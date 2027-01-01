# =============================================================================
# test_store_health.mojo: how a tick's job pass went, as far as the store is
# concerned: the closed set of reasons a store call fails, told apart from an
# operation the store answered and refused, how each is spelled for the status
# routes and for a failed assertion, and the pass's answer to the tick.
#
# The port of the behaviour of `FailureKind` and `Pass` of crates/js-lease-
# server/src/store_health.rs, which the Rust file's window tests reach through
# the tick; the part of the file the job pass uses has no test of its own in
# Rust, so these are the Mojo port's own, named for what each shows.
#
# Catches a store failure taken for a refusal (a streak of failures that never
# starts), a refusal taken for a store failure (an unreachable store reported
# on a job that was not found), a kind spelled as another, and a pass that is
# equal to one that ran differently or failed otherwise.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobId, JobStoreError
from js_server_passes.store_health import FailureKind, Pass
from js_state import Revision, StoreError


def _kind(error: StoreError) -> Optional[FailureKind]:
    return FailureKind.of(JobStoreError.store(error))


def test_each_way_the_store_fails_has_its_kind() raises:
    """A disconnected store, a failed call, a feed read past its trim and a store
    too busy are the four kinds, and each is spelled for the status routes."""
    var disconnected = _kind(StoreError.disconnected("gone"))
    var failed = _kind(StoreError.failed("no"))
    var stale = _kind(StoreError.stale_cursor(Revision(1), Revision(5)))
    var busy = _kind(StoreError.unavailable("busy"))
    assert_true(disconnected.value() == FailureKind.Disconnected, "disconnected")
    assert_true(failed.value() == FailureKind.Failed, "failed")
    assert_true(stale.value() == FailureKind.StaleCursor, "stale cursor")
    assert_true(busy.value() == FailureKind.Unavailable, "unavailable")
    assert_equal(disconnected.value().name(), "disconnected")
    assert_equal(failed.value().name(), "failed")
    assert_equal(stale.value().name(), "stale_cursor")
    assert_equal(busy.value().name(), "unavailable")
    assert_equal(String(disconnected.value()), "Disconnected")
    assert_equal(String(failed.value()), "Failed")
    assert_equal(String(stale.value()), "StaleCursor")
    assert_equal(String(busy.value()), "Unavailable")
    assert_true(FailureKind.Failed != FailureKind.Unavailable, "different kinds differ")
    assert_true(FailureKind.Failed == FailureKind.Failed, "a kind equals itself")


def test_an_operation_the_store_refused_is_no_failure_of_the_store() raises:
    """A job the pass expected and did not find is the store's answer: it has no
    kind."""
    var refused = FailureKind.of(JobStoreError.not_found(JobId.parse("job-x")))
    assert_false(Bool(refused), "the store answered")


def test_a_pass_that_ran_or_failed_compares_by_what_it_says() raises:
    """A pass that ran holds how long; a pass that failed holds the kind; two
    passes are equal when both ran for as long or both failed the same way."""
    var ran = Pass.ran(5)
    assert_true(ran.did_run(), "it ran")
    assert_equal(ran.ran_ns, 5)
    var failed = Pass.failed(FailureKind.Disconnected)
    assert_false(failed.did_run(), "it failed")
    assert_equal(failed.ran_ns, 0)
    assert_true(ran == Pass.ran(5), "the same run")
    assert_false(ran == Pass.ran(6), "another run")
    assert_true(failed == Pass.failed(FailureKind.Disconnected), "the same failure")
    assert_false(failed == Pass.failed(FailureKind.Failed), "another failure")
    assert_false(ran == failed, "a run is not a failure")
    assert_false(failed == ran, "a failure is not a run")
    assert_equal(String(ran), "Ran(5)")
    assert_equal(String(failed), "Failed(Disconnected)")


def main() raises:
    test_each_way_the_store_fails_has_its_kind()
    test_an_operation_the_store_refused_is_no_failure_of_the_store()
    test_a_pass_that_ran_or_failed_compares_by_what_it_says()
    print("test_store_health: PASS")
