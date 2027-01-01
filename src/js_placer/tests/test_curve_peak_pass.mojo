# =============================================================================
# test_curve_peak_pass.mojo: the retries of jobs an agent's restart stopped,
# placed by whole passes over the job tables on the in-memory store: the jobs of
# a class whose runs burst briefly (`teach_brief_burst`: 40 cores from 20 s to 28
# s of each job's age, a quarter core around it), each stopped on the host `b` and
# queued again, placed on the host `a` of 88 cores, whose agent has just started
# and sent no reading.
#
# The port of crates/js-sched-placer/src/curve_peak_pass_tests.rs: the test
# the_retries_of_jobs_a_restart_stopped_are_placed_only_while_their_summed_burst_fits.
#
# Differences from the Rust test: the pass is `PassRig.pass_`, whose sinks tell
# nothing back.
# =============================================================================

from js_jobs import AttemptOutcome, AttemptRecord, AttemptUsage, ClientName, EndReason, JobId, JobState, NewJob, ResultReason, StartFailure
from js_placer.curves import CurveSettings
from js_placer.sizes_class import Curves
from js_placer.testing import host, store
from js_placer.testing_curve_pass import PassRig, offering
from js_placer.testing_curve_room import MIB, NOW_MS, assert_texts, booking, names_of, spec_of_class, teach_brief_burst
from std.testing import assert_equal, assert_true


def _host_stop() -> AttemptRecord:
    # The end of an attempt its agent stopped for its host's sake (`host-stop`): its host lost.
    return AttemptRecord(
        outcome=AttemptOutcome.HostLost,
        exit_code=Optional[Int32](),
        reason=Optional[ResultReason](),
        start_failure=Optional[StartFailure](),
        start_failure_detail=Optional[String](),
        usage=Optional[AttemptUsage](),
    )


def _stopped_by_restart(mut rig: PassRig, id: String, now_ms: UInt64) raises:
    # Records the job `id` of the class `compile`, which leaves its CPU to its class's history, runs it on `b`, stops it there as a restart
    # of `b`'s agent does, queues its next attempt at once and frees the stopped attempt's allocation, as the host's confirmation does, the
    # store's clock at `now_ms`.
    var job = JobId.parse(id)
    var new = NewJob(
        id=Optional[JobId](job.copy()),
        spec=spec_of_class("compile", 0, 64 * MIB),
        priority=0,
        client=Optional[ClientName](),
    )
    _ = rig.tables.jobs.insert_queued(new)
    _ = rig.tables.jobs.place(job, host("b"), booking(2_000, 64 * MIB))
    _ = rig.tables.jobs.transition(job, JobState.Placed, JobState.Starting)
    _ = rig.tables.jobs.transition(job, JobState.Starting, JobState.Running)
    _ = rig.tables.jobs.retry_txn(job, _host_stop(), store(now_ms))
    _ = rig.tables.jobs.free(job, EndReason.HostAbsent)


def _names(ids: List[JobId]) -> List[String]:
    var out = List[String]()
    for id in ids:
        out.append(String(id.as_str()))
    # The ids are placed in queue order, which is the order of their names here.
    return out^


# Behaviour: the retries of jobs a restart stopped are placed only while their summed burst fits: three jobs of the class, each stopped on
# `b` a minute before the pass and queued again (their second attempt), and the host `a`, whose agent has just started (no reading). The
# first pass places two (80 000 m at 20 s to 28 s ahead, within the 88 000 m) and leaves the third queued; the next pass, the two placed and
# not yet started (each a term at age 0, its burst still 20 s ahead), places nothing. Catches a class curve that averages each run's burst
# away, under which the first pass places all three retries on the one host and their bursts ask 120 000 m of its 88 000 m together.
def test_the_retries_of_jobs_a_restart_stopped_are_placed_only_while_their_summed_burst_fits() raises:
    var rig = PassRig(Curves.On, CurveSettings())
    var `guard` = rig.placer.engine()
    teach_brief_burst(`guard`.cell[].engine.sizes, rig.tables, "compile")
    `guard`.release()
    var stopped_ms = NOW_MS - 60_000
    rig.tables.set_ms(stopped_ms)
    var ids = names_of("compile-job-0", "compile-job-1", "compile-job-2")
    for id in ids:
        _stopped_by_restart(rig, id, stopped_ms)
    rig.tables.set_ms(NOW_MS)
    var first = rig.pass_(offering(88_000))
    assert_texts(_names(first), names_of("compile-job-0", "compile-job-1"))
    var next = rig.pass_(offering(88_000))
    assert_equal(len(next), 0)
    var third = rig.tables.jobs.get_job(JobId.parse(ids[2])).value().copy()
    assert_true(third.state == JobState.Queued, "the third is queued")
    assert_equal(len(third.attempt.history()), 1, "its first attempt ended")


def main() raises:
    test_the_retries_of_jobs_a_restart_stopped_are_placed_only_while_their_summed_burst_fits()
    print("test_curve_peak_pass: PASS")
