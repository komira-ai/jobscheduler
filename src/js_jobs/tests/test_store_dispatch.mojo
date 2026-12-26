# =============================================================================
# test_store_dispatch.mojo: which ends send a stop, and the unit a start's
# placement time is sent in.
#
# The port of the two tests inside crates/js-jobs/src/store/dispatch.rs
# (`only_the_servers_own_ends_send_a_stop`,
# `a_start_is_sent_its_placement_time_in_milliseconds`). Differences from the
# Rust code: a `StoreTime` is nanoseconds in a `UInt64`, so the largest time is
# 18446744073709 ms and not `u64::MAX` (the second test asserts that value). The
# tests of the claims, acknowledgements and stops need the suite's rig and are
# in js_jobs_suite.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import StoreTime

from js_jobs.result import JobEnd, Output
from js_jobs.states import StartFailure
from js_jobs.store.dispatch import millis, told_by_host


def test_only_the_servers_own_ends_send_a_stop() raises:
    """The ends the host reported are told by the host, the ends the server
    decided are not. Catches a stop sent for an end the host reported (it has
    already acted on it) and none sent for an end the server decided."""
    var none = Optional[Int32]()
    var reported = List[JobEnd]()
    reported.append(JobEnd.exited(0, Output()))
    reported.append(JobEnd.wall_limit(none, Output()))
    reported.append(JobEnd.memory(none, Output()))
    reported.append(JobEnd.host_memory(Optional[Int32](137), Output()))
    reported.append(JobEnd.input_failed(none, String("tree-gone"), Output()))
    reported.append(JobEnd.refused(StartFailure.AgentRefused, String("image-pull")))
    reported.append(JobEnd.failed_to_start(StartFailure.AgentRefused))
    reported.append(JobEnd.failed_to_start(StartFailure.InputUnavailable))
    for i in range(len(reported)):
        assert_true(told_by_host(reported[i]), reported[i].name())
    var decided = List[JobEnd]()
    decided.append(JobEnd.lost())
    decided.append(JobEnd.host_silent())
    decided.append(JobEnd.cancelled(none, Output()))
    decided.append(JobEnd.failed_to_start(StartFailure.NoCapacity))
    decided.append(JobEnd.failed_to_start(StartFailure.StartTimeout))
    decided.append(JobEnd.failed_to_start(StartFailure.ExclusiveNotReady))
    for i in range(len(decided)):
        assert_false(told_by_host(decided[i]), decided[i].name())


def test_a_start_is_sent_its_placement_time_in_milliseconds() raises:
    """A placement time is sent in milliseconds. Catches a placement time sent
    in another unit."""
    assert_equal(millis(StoreTime(1_234_000_000)), UInt64(1_234))
    assert_equal(millis(StoreTime(1_999_999)), UInt64(1))
    assert_equal(millis(StoreTime(UInt64.MAX)), UInt64(18446744073709))


def main() raises:
    test_only_the_servers_own_ends_send_a_stop()
    test_a_start_is_sent_its_placement_time_in_milliseconds()
    print("test_store_dispatch: PASS")
