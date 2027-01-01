# =============================================================================
# test_per_job_reads.mojo: how a heartbeat's listing is read: the listed jobs'
# rows are read together before the first commit, and each entry is still
# judged and committed as if its job were read by itself just before it.
#
# The port of the tests a_job_listed_twice_is_judged_again_after_its_first_
# entry_committed, an_unreadable_listed_row_fails_the_beat_after_the_jobs_
# listed_before_it and ids_that_are_no_job_ids_leave_each_listed_job_its_own_
# rows of crates/js-lease-server/src/per_job_reads_tests.rs.
#
# Differences from the Rust tests: the unreadable row is written through the
# store under the rig's wrapper, not through the job store; the error is
# matched by its kind and its key.
#
# Catches: a second entry judged against the rows read before the first commit,
# a beat that commits nothing once any listed row is unreadable, an unreadable
# job taken as unknown, and the rows read for the jobs handed to the wrong
# entries when an id that is no job id reads none.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobState
from js_jobs.keys import job as job_key
from js_state import Cond, Txn
from js_wire import Ack, HeldJob, HeldState, JobResult, Outcome

from js_server_passes.limits import JobLimits
from js_server_passes.metrics import PassMetrics
from js_server_passes.testing import booked_share, placed, spec, tables
from js_server_passes.testing_per_job import (
    beat_context,
    failure_of,
    listed,
    result,
    running,
    serve_beat,
    status,
)


def test_a_job_listed_twice_is_judged_again_after_its_first_entry_committed() raises:
    """A listing that names one job twice, running and then with its result,
    ends the job: its second entry is judged against what its first committed,
    not against the rows read before the first commit, which would try to move
    the job from placed again and fail the beat."""
    var r = tables()
    var made = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())
    var ended = listed(
        "job-a",
        HeldState.ExitedUnacked,
        Optional[JobResult](
            result("job-a", String(made[1].allocation_id), Outcome.Succeeded, status(0))
        ),
    )
    var listing = List[HeldJob]()
    listing.append(running("job-a"))
    listing.append(ended^)
    var context = beat_context(PassMetrics(), JobLimits.default(), None)
    var reply = serve_beat(r.jobs, context, listing, List[String](), 8)
    assert_equal(len(reply.job_acks), 1)
    assert_true(reply.job_acks[0].ack == Ack.Accepted)
    assert_true(r.jobs.get_job(made[0].id).value().state == JobState.Succeeded)


def test_an_unreadable_listed_row_fails_the_beat_after_the_jobs_listed_before_it() raises:
    """A listed job whose row this build cannot read fails the beat with that
    row's error, and what the listing committed of the jobs listed before it
    stays committed, as when each job was read by itself."""
    var r = tables()
    var first = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].id.copy()
    var broken = placed(r.jobs, "job-b", "host-a", spec(None), booked_share())[0].id.copy()
    var after = placed(r.jobs, "job-c", "host-a", spec(None), booked_share())[0].id.copy()
    var key = job_key(broken)
    # The row's format byte and a field cut short.
    var cut = List[UInt8]()
    cut.append(1)
    cut.append(0)
    var inner = r.store[].inner()
    _ = inner[].txn(Txn().put(key.copy(), cut^, Cond.any()))
    var listing = List[HeldJob]()
    listing.append(running("job-a"))
    listing.append(running("job-b"))
    listing.append(running("job-c"))
    var context = beat_context(PassMetrics(), JobLimits.default(), None)
    var failed = failure_of(r.jobs, context, listing, List[String](), 8)
    assert_true(Bool(failed))
    assert_true(failed.value().is_corrupt(), String(failed.value()))
    assert_equal(failed.value().key, key)
    assert_true(r.jobs.get_job(first).value().state == JobState.Running)
    assert_true(r.jobs.get_job(after).value().state == JobState.Placed)


def test_ids_that_are_no_job_ids_leave_each_listed_job_its_own_rows() raises:
    """Listed ids that are no job ids, between and around listed jobs, leave
    each job judged by its own rows: both jobs move on and the ids are named
    unknown."""
    var r = tables()
    var first = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].id.copy()
    var second = placed(r.jobs, "job-b", "host-a", spec(None), booked_share())[0].id.copy()
    var long = String("x") * 101
    var longer = String("y") * 102
    var listing = List[HeldJob]()
    listing.append(running(long))
    listing.append(listed("job-a", HeldState.Starting, None))
    listing.append(running(longer))
    listing.append(running("job-b"))
    var context = beat_context(PassMetrics(), JobLimits.default(), None)
    var reply = serve_beat(r.jobs, context, listing, List[String](), 8)
    assert_equal(len(reply.unknown_jobs), 2)
    assert_equal(reply.unknown_jobs[0], long)
    assert_equal(reply.unknown_jobs[1], longer)
    assert_true(r.jobs.get_job(first).value().state == JobState.Starting)
    assert_true(r.jobs.get_job(second).value().state == JobState.Running)


def main() raises:
    test_a_job_listed_twice_is_judged_again_after_its_first_entry_committed()
    test_an_unreadable_listed_row_fails_the_beat_after_the_jobs_listed_before_it()
    test_ids_that_are_no_job_ids_leave_each_listed_job_its_own_rows()
    print("test_per_job_reads: PASS")
