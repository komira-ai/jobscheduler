# =============================================================================
# test_per_job.mojo: the per-job half of a heartbeat on the job tables alone:
# what the route tests cannot reach (a retired id that is no job id, listed
# states that move nothing, a failed end commit, a start the wire cannot
# carry, the room for commands, a whole-host job).
#
# The port of the tests a_retired_id_that_is_no_job_id_is_acknowledged,
# a_listed_state_that_names_no_step_moves_nothing, a_failed_end_commit_is_an_
# error, an_unsendable_start_is_not_sent_and_starts_stop_at_the_room and
# a_whole_host_job_is_started_only_once_ready_and_never_stopped_while_preparing
# of crates/js-lease-server/src/per_job_tests.rs. The other tests of that file
# are in test_per_job_end.mojo and test_per_job_usage.mojo.
#
# Differences from the Rust tests: the beat is `serve_beat` over a
# `BeatContext` that `beat_context` builds; the failed commit is compared with
# the `JobStoreError` the store raises for the injected failure; ids and
# allocation ids are compared as text.
#
# Catches: a retired id that is no job id dropped from the answer, a listing
# read as a step it does not name, an end whose failed commit is acknowledged,
# a start sent with made-up device indices, a reply over its room, a stop for
# a preparing whole host, a start before the host is ready, a start with the
# booking of a share, a start resent after it is listed, and a reply that names
# a cancelled job's host.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, JobEnd, JobSpec, JobState, JobStoreError, Needs
from js_jobs_suite.interfere import INJECTED
from js_state import StoreError
from js_types import Resources
from js_wire import HeldJob, HeldState, JobResult, JobStartSpec, Outcome

from js_server_passes.limits import JobLimits
from js_server_passes.metrics import PassMetrics
from js_server_passes.start import BeatContext
from js_server_passes.testing import (
    booked_share,
    placed,
    run,
    spec,
    tables,
)
from js_server_passes.testing_per_job import (
    beat_context,
    failure_of,
    listed,
    result,
    running,
    serve_beat,
    starts_of,
    status,
    stops_of,
)


def _context() raises -> BeatContext:
    return beat_context(PassMetrics(), JobLimits.default(), None)


def test_a_retired_id_that_is_no_job_id_is_acknowledged() raises:
    """A retired id that is no job id (longer than a job id may be) is
    acknowledged and changes nothing."""
    var r = tables()
    var long = String("x") * 101
    var retired = List[String]()
    retired.append(long.copy())
    var before = r.store[].commit_stats().txns
    var reply = serve_beat(r.jobs, _context(), List[HeldJob](), retired, 8)
    assert_equal(len(reply.retired_acks), 1)
    assert_equal(reply.retired_acks[0], long)
    assert_true(len(reply.commands) == 0 and reply.clean)
    assert_equal(r.store[].commit_stats().txns, before)


def test_a_listed_state_that_names_no_step_moves_nothing() raises:
    """A job listed as exited with no result, or in a state this version does
    not know, is not moved: there is no step to commit."""
    var r = tables()
    var exited = placed(r.jobs, "job-exited", "host-a", spec(None), booked_share())[0].id.copy()
    var unknown = placed(r.jobs, "job-unknown", "host-a", spec(None), booked_share())[0].id.copy()
    var listing = List[HeldJob]()
    listing.append(listed("job-exited", HeldState.ExitedUnacked, None))
    listing.append(listed("job-unknown", HeldState.Unknown, None))
    var before = r.store[].commit_stats().txns
    var reply = serve_beat(r.jobs, _context(), listing, List[String](), 8)
    assert_equal(r.store[].commit_stats().txns, before)
    assert_true(len(reply.commands) == 0 and len(reply.job_acks) == 0)
    assert_true(r.jobs.get_job(exited).value().state == JobState.Placed)
    assert_true(r.jobs.get_job(unknown).value().state == JobState.Placed)


def test_a_failed_end_commit_is_an_error() raises:
    """A store failure at the commit of a listed end is the error the heartbeat
    answers 500 for, and the job is left running."""
    var r = tables()
    var made = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())
    var id = made[0].id.copy()
    _ = run(r.jobs, id)
    var ended = result("job-a", String(made[1].allocation_id), Outcome.Succeeded, status(0))
    var listing = List[HeldJob]()
    listing.append(listed("job-a", HeldState.ExitedUnacked, Optional[JobResult](ended^)))
    r.store[].fail_next()
    var failed = failure_of(r.jobs, _context(), listing, List[String](), 8)
    assert_true(Bool(failed))
    assert_true(failed.value() == JobStoreError.store(StoreError.failed(String(INJECTED))))
    assert_true(r.jobs.get_job(id).value().state == JobState.Running)


def _ids(specs: List[JobStartSpec]) -> List[String]:
    var out = List[String]()
    for i in range(len(specs)):
        out.append(specs[i].job_id.copy())
    return out^


def _assert_ids(found: List[String], want: List[String], what: String) raises:
    assert_equal(len(found), len(want), what)
    for i in range(len(want)):
        assert_equal(found[i], want[i], what)


def test_an_unsendable_start_is_not_sent_and_starts_stop_at_the_room() raises:
    """A placed job whose start the wire cannot carry (its allocation books
    GPUs by count) is sent no start and stays placed; the starts that can be
    sent stop at the room the reply has."""
    var r = tables()
    var gpus = Booked.shape(1000, UInt64(1) << 30, 0, 2, 0)
    var gpu = placed(r.jobs, "job-gpu", "host-a", spec(None), gpus)[0].id.copy()
    _ = placed(r.jobs, "job-b", "host-a", spec(None), booked_share())
    _ = placed(r.jobs, "job-c", "host-a", spec(None), booked_share())
    var reply = serve_beat(r.jobs, _context(), List[HeldJob](), List[String](), 1)
    var one = List[String]()
    one.append("job-b")
    _assert_ids(_ids(starts_of(reply.commands)), one, "starts at room 1")
    assert_equal(len(stops_of(reply.commands)), 0)
    reply = serve_beat(r.jobs, _context(), List[HeldJob](), List[String](), 8)
    var both = List[String]()
    both.append("job-b")
    both.append("job-c")
    _assert_ids(_ids(starts_of(reply.commands)), both, "starts at room 8")
    assert_equal(len(stops_of(reply.commands)), 0)
    assert_true(r.jobs.get_job(gpu).value().state == JobState.Placed)


def _whole() raises -> JobSpec:
    var found = spec(None)
    found.needs = Needs.whole_host()
    return found^


def _exclusive_is(found: Optional[String], want: String) -> Bool:
    return Bool(found) and found.value() == want


def test_a_whole_host_job_is_started_only_once_ready_and_never_stopped_while_preparing() raises:
    """A job that books the whole host is, while it is placed, sent no stop (the
    agent holds no container for it, so a stop would be answered retired and
    free a host still preparing) and no start, and the reply names its
    allocation unless a cancel intent lets the host go; once it is starting it
    is sent its start, with the CPU, memory and disk the registry books for the
    host, until the host lists it, and the reply goes on naming it while it
    runs; with a cancel intent a running one is stopped."""
    var r = tables()
    var made = placed(r.jobs, "job-w", "host-a", _whole(), Booked.whole_host())
    var leased = String(made[1].allocation_id)
    var booked = Resources.new(8000, UInt64(16) << 30, 0, Optional[String]()).with_disk_bytes(
        UInt64(3) << 30
    )
    var context = beat_context(PassMetrics(), JobLimits.default(), Optional[Resources](booked^))

    var reply = serve_beat(r.jobs, context, List[HeldJob](), List[String](), 8)
    assert_equal(len(reply.commands), 0)
    assert_true(_exclusive_is(reply.exclusive, leased))

    _ = r.jobs.request_cancel(made[0].id)
    reply = serve_beat(r.jobs, context, List[HeldJob](), List[String](), 8)
    assert_equal(len(reply.commands), 0)
    assert_true(not reply.exclusive)

    _ = r.jobs.end_job(made[0].id, JobEnd.lost())
    var next = placed(r.jobs, "job-x", "host-a", _whole(), Booked.whole_host())
    var next_lease = String(next[1].allocation_id)
    _ = r.jobs.transition(next[0].id, JobState.Placed, JobState.Starting)
    reply = serve_beat(r.jobs, context, List[HeldJob](), List[String](), 8)
    assert_true(_exclusive_is(reply.exclusive, next_lease))
    var sent = starts_of(reply.commands)
    assert_equal(len(sent), 1)
    assert_equal(sent[0].job_id, "job-x")
    assert_equal(sent[0].allocation_id, next_lease)
    assert_equal(sent[0].booked.cpu_millis, UInt64(8000))
    assert_equal(sent[0].booked.memory_bytes, UInt64(16) << 30)
    assert_equal(sent[0].booked.disk_bytes.value(), UInt64(3) << 30)

    var held = List[HeldJob]()
    held.append(running("job-x"))
    reply = serve_beat(r.jobs, context, held, List[String](), 8)
    assert_equal(len(reply.commands), 0)
    assert_true(_exclusive_is(reply.exclusive, next_lease))

    _ = r.jobs.request_cancel(next[0].id)
    reply = serve_beat(r.jobs, context, held, List[String](), 8)
    assert_true(_exclusive_is(reply.exclusive, next_lease))
    var stopped = stops_of(reply.commands)
    assert_equal(len(stopped), 1)
    assert_equal(stopped[0], "job-x")
    assert_equal(len(starts_of(reply.commands)), 0)


def main() raises:
    test_a_retired_id_that_is_no_job_id_is_acknowledged()
    test_a_listed_state_that_names_no_step_moves_nothing()
    test_a_failed_end_commit_is_an_error()
    test_an_unsendable_start_is_not_sent_and_starts_stop_at_the_room()
    test_a_whole_host_job_is_started_only_once_ready_and_never_stopped_while_preparing()
    print("test_per_job: PASS")
