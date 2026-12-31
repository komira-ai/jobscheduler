# =============================================================================
# test_jobs_more.mojo: the queue status a pass records for the jobs it places and the jobs it does not, and the capabilities a placement is held to.
#
# Covers js_placer/placer_passes.mojo; the port of the second half of crates/js-sched-placer/src/jobs_tests.rs (the tests after `a_job_is_backfilled_on_a_marked_host_only_when_it_ends_within_the_tail`).
#
# Differences from Rust:
#
#   - `events` answers the kinds and times of a job's events as two lists; the host of an event is asserted where Rust names one.
#   - `share_with` takes the capabilities and the execution mode of the job as arguments in place of a closure.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import RefusalCode
from js_jobs import ClientName, JobId, JobRecord, JobState, Needs, NewJob
from js_placer.pass_sinks import JobHosts
from js_placer.placer_passes import place_jobs_with
from js_placer.testing import host, spec_of, store
from js_placer.testing_engine import hosts, settings, share, submit_needs, whole
from js_placer.testing_jobs import Recorder, Rig, caps, placed_on, reports, same_ids, seqs, share_with
from js_sched.failover import PassUntil, Refused
from js_sched.queue_status import Outcome
from js_types import ExecMode, HostId, JobEventKind, ProviderId, QueueCode, RequestId, Resources
from js_whole import WholeNodeConfig


def _one(id: JobId) -> List[JobId]:
    var out = List[JobId]()
    out.append(id.copy())
    return out^


def _full() raises -> Rig:
    # Both hosts full: eight one-core allocations on each of their eight cores.
    var held = List[Tuple[String, List[UInt64]]]()
    held.append(("a", seqs(1, 8)))
    held.append(("b", seqs(9, 16)))
    return Rig(held)


def _read(rig: Rig, id: JobId) raises -> JobRecord:
    return rig.tables.jobs.get_job(id).value().copy()


def _kinds(job: JobRecord) -> List[JobEventKind]:
    var out = List[JobEventKind]()
    for event in job.queue.events():
        out.append(event.kind)
    return out^


def _times(job: JobRecord) -> List[UInt64]:
    var out = List[UInt64]()
    for event in job.queue.events():
        out.append(event.at.ns // 1_000_000)
    return out^


def _refusal(code: RefusalCode, zone: String) raises -> Outcome:
    return Outcome.Refused(
        Refused(ProviderId.new("cloud"), "big", Optional[String](zone), code, Optional[PassUntil](), Optional[RequestId]())
    )


def _outcome(job: JobId, outcome: Outcome) -> List[Tuple[JobId, Outcome]]:
    var out = List[Tuple[JobId, Outcome]]()
    out.append((job.copy(), outcome.copy()))
    return out^


def test_a_job_with_no_room_waits_for_capacity_from_the_pass_that_found_none() raises:
    var rig = _full()
    var j = share(rig.tables, "j")
    rig.at(5_000)
    var recorder = Recorder()
    assert_equal(len(rig.go(recorder)), 0)
    var job = _read(rig, j.id)
    assert_true(job.queue.code() == QueueCode.WaitingForCapacity)
    assert_equal(job.queue.detail(), "no open host that can run the job has room for it now")
    assert_true(job.queue.since().value() == store(5_000))
    assert_equal(job.queue.attempts(), 0)
    assert_equal(len(_kinds(job)), 1)
    assert_true(_kinds(job)[0] == JobEventKind.WaitingForCapacity)
    assert_equal(_times(job)[0], 5_000)
    assert_false(Bool(job.queue.events()[0].host))
    assert_equal(recorder.status_writes(), 1)
    var before = rig.tables.store[].commit_stats().txns
    rig.at(9_000)
    _ = rig.go(recorder)
    assert_equal(rig.tables.store[].commit_stats().txns, before)
    assert_equal(recorder.status_writes(), 1)
    assert_true(_read(rig, j.id) == job)


def test_a_job_no_open_host_can_run_says_so() raises:
    var rig = Rig.quiet()
    var resources = Resources.new(64_000, UInt64(1) << 30, 0, Optional[String]())
    var j = submit_needs(rig.tables, "huge", Needs.shape(resources^), 600)
    rig.at(2_000)
    _ = rig.go(Recorder())
    var job = _read(rig, j.id)
    assert_true(job.queue.code() == QueueCode.WaitingForCapacity)
    assert_equal(job.queue.detail(), "no open host can run the job")


def test_a_whole_host_job_waits_for_a_whole_host_and_then_names_its_mark() raises:
    var rig = Rig.busy()
    var w = whole(rig.tables, "w")
    var recorder = Recorder()
    var capped = settings()
    capped.max_whole_node = Optional[UInt64](0)
    rig.at(1_000)
    var both = List[String]()
    both.append("a")
    both.append("b")
    _ = rig.pass_(Optional[WholeNodeConfig](capped^), both, recorder)
    var job = _read(rig, w.id)
    assert_true(job.queue.code() == QueueCode.WaitingForWholeHost)
    assert_equal(job.queue.detail(), "no whole host is free")
    assert_true(job.queue.since().value() == store(1_000))
    assert_false(Bool(rig.tables.jobs.get_mark(w.id)))
    rig.at(20_000)
    _ = rig.go(recorder)
    job = _read(rig, w.id)
    assert_equal(job.queue.detail(), "host a is being emptied for the job")
    assert_true(job.queue.since().value() == store(1_000))
    assert_equal(len(_kinds(job)), 1)
    assert_true(_kinds(job)[0] == JobEventKind.WaitingForWholeHost)
    assert_equal(_times(job)[0], 1_000)


def test_a_quota_refusal_backs_the_job_off_and_outlives_no_room() raises:
    var rig = _full()
    var j = share(rig.tables, "j")
    var recorder = Recorder()
    rig.at(1_000)
    _ = rig.go(recorder)
    rig.placer.note_outcomes(_outcome(j.id, _refusal(RefusalCode.Quota, "z1")))
    rig.at(3_000)
    _ = rig.go(recorder)
    var job = _read(rig, j.id)
    assert_true(job.queue.code() == QueueCode.QuotaBackoff)
    assert_true(job.queue.since().value() == store(3_000))
    assert_equal(job.queue.attempts(), 1)
    var kinds = _kinds(job)
    assert_equal(len(kinds), 2)
    assert_true(kinds[0] == JobEventKind.WaitingForCapacity and kinds[1] == JobEventKind.QuotaBackoff)
    var times = _times(job)
    assert_true(times[0] == 1_000 and times[1] == 3_000)
    rig.at(4_000)
    _ = rig.go(recorder)
    assert_true(_read(rig, j.id) == job)


def test_a_failover_then_a_launch_is_recorded_in_order() raises:
    var rig = _full()
    var j = share(rig.tables, "j")
    var told = List[Tuple[JobId, Outcome]]()
    told.append((j.id.copy(), _refusal(RefusalCode.Capacity, "z1")))
    told.append((j.id.copy(), _refusal(RefusalCode.Capacity, "z2")))
    told.append((j.id.copy(), Outcome.Launched("m-1")))
    rig.placer.note_outcomes(told^)
    rig.at(2_000)
    _ = rig.go(Recorder())
    var job = _read(rig, j.id)
    assert_true(job.queue.code() == QueueCode.WaitingForMachine)
    assert_equal(job.queue.detail(), "machine m-1 was launched for the job; it waits for the machine to join")
    assert_true(job.queue.since().value() == store(2_000))
    assert_equal(job.queue.attempts(), 2)
    var kinds = _kinds(job)
    assert_equal(len(kinds), 3)
    assert_true(kinds[0] == JobEventKind.FailingOver and kinds[1] == JobEventKind.FailingOver)
    assert_true(kinds[2] == JobEventKind.WaitingForMachine)


def test_a_placement_records_placed_with_what_pass_2_told_before_it() raises:
    var rig = Rig.quiet()
    var j = share(rig.tables, "j")
    rig.placer.note_outcomes(_outcome(j.id, _refusal(RefusalCode.Capacity, "z1")))
    rig.at(6_000)
    var before = rig.tables.store[].commit_stats().txns
    assert_true(same_ids(rig.go(Recorder()), _one(j.id)))
    assert_equal(rig.tables.store[].commit_stats().txns, before + 1)
    var job = _read(rig, j.id)
    assert_true(job.state == JobState.Placed)
    assert_true(job.queue.code() == QueueCode.Placed)
    assert_true(job.queue.since().value() == store(6_000))
    assert_equal(job.queue.attempts(), 2)
    var kinds = _kinds(job)
    assert_equal(len(kinds), 2)
    assert_true(kinds[0] == JobEventKind.FailingOver and kinds[1] == JobEventKind.Placed)
    var times = _times(job)
    assert_true(times[0] == 6_000 and times[1] == 6_000)
    assert_false(Bool(job.queue.events()[0].host))
    assert_true(job.queue.events()[1].host.value() == host("a"))


def test_a_whole_host_commit_records_placed() raises:
    var rig = Rig.quiet()
    var w = whole(rig.tables, "w")
    rig.at(1_000)
    _ = rig.go(Recorder())
    var job = _read(rig, w.id)
    assert_true(job.queue.code() == QueueCode.Placed)
    assert_equal(job.queue.attempts(), 1)
    assert_equal(len(_kinds(job)), 1)
    assert_true(_kinds(job)[0] == JobEventKind.Placed)
    assert_equal(_times(job)[0], 1_000)
    assert_true(job.queue.events()[0].host.value() == host("a"))


def test_a_status_write_that_fails_is_counted_and_written_at_the_next_pass() raises:
    var rig = _full()
    var j = share(rig.tables, "j")
    var recorder = Recorder()
    rig.at(1_000)
    rig.tables.store[].fail_next()
    assert_equal(len(rig.go(recorder)), 0)
    assert_equal(recorder.failures(), 1)
    assert_true(_read(rig, j.id).queue.code() == QueueCode.Unspecified)
    var gone = JobId.parse("gone")
    rig.placer.note_outcomes(_outcome(gone, _refusal(RefusalCode.Capacity, "z1")))
    rig.at(2_000)
    _ = rig.go(recorder)
    assert_true(_read(rig, j.id).queue.since().value() == store(2_000))
    assert_equal(len(rig.placer.take_outcomes()), 0)


def test_what_pass_2_told_survives_a_status_write_that_failed() raises:
    var rig = _full()
    var j = share(rig.tables, "j")
    var recorder = Recorder()
    rig.placer.note_outcomes(_outcome(j.id, _refusal(RefusalCode.Capacity, "z1")))
    rig.at(1_000)
    rig.tables.store[].fail_next()
    _ = rig.go(recorder)
    assert_equal(recorder.failures(), 1)
    assert_true(_read(rig, j.id).queue.code() == QueueCode.Unspecified)
    rig.placer.note_outcomes(_outcome(j.id, Outcome.Launched("m-1")))
    rig.at(2_000)
    _ = rig.go(recorder)
    var job = _read(rig, j.id)
    assert_true(job.queue.code() == QueueCode.WaitingForMachine)
    assert_equal(job.queue.attempts(), 1)
    var kinds = _kinds(job)
    assert_equal(len(kinds), 2)
    assert_true(kinds[0] == JobEventKind.FailingOver and kinds[1] == JobEventKind.WaitingForMachine)
    var times = _times(job)
    assert_true(times[0] == 2_000 and times[1] == 2_000)


def test_what_pass_2_told_survives_a_placement_that_failed() raises:
    var rig = Rig.quiet()
    var j = share(rig.tables, "j")
    rig.placer.note_outcomes(_outcome(j.id, _refusal(RefusalCode.Capacity, "z1")))
    rig.at(1_000)
    rig.tables.store[].fail_next()
    var recorder = Recorder()
    assert_equal(len(rig.go(recorder)), 0)
    assert_equal(recorder.failures(), 1)
    var job = _read(rig, j.id)
    assert_true(job.state == JobState.Queued)
    assert_true(job.queue.code() == QueueCode.FailingOver)
    assert_equal(job.queue.attempts(), 1)
    assert_equal(len(rig.placer.take_outcomes()), 0)


def test_a_job_with_an_exec_mode_is_placed_only_on_a_host_that_reports_it() raises:
    var rig = Rig.reporting(reports(caps("exec", "sandbox-exec"), caps("exec", "container")))
    var id = share_with(rig, "j", Optional[ExecMode](ExecMode.Container), caps())
    assert_true(placed_on(rig, id).value() == host("b"))
    var rig2 = Rig.reporting(reports(caps("exec", "sandbox-exec"), caps()))
    var id2 = share_with(rig2, "j", Optional[ExecMode](ExecMode.Container), caps())
    assert_false(Bool(placed_on(rig2, id2)))
    assert_true(_read(rig2, id2).state == JobState.Queued)


def _only(mut rig: Rig, id: JobId, name: String) raises -> Optional[HostId]:
    # A pass at 1 s with only the host `name` open: where the job was placed.
    var open = rig.open()
    var other = String("b") if name == "a" else String("a")
    _ = open.remove(host(other))
    rig.at(1_000)
    var both = List[String]()
    both.append("a")
    both.append("b")
    var on = JobHosts(open^, hosts(both), List[HostId](), Optional[WholeNodeConfig]())
    var recorder = Recorder()
    rig.beat()
    var placed = place_jobs_with(rig.placer, rig.tables.jobs, on, recorder.copy(), recorder.copy())
    assert_true(same_ids(placed, _one(id)))
    return _read(rig, id).host.copy()


def test_a_job_with_no_exec_mode_is_placed_on_a_host_of_either() raises:
    var rig = Rig.reporting(reports(caps("exec", "sandbox-exec"), caps("exec", "container")))
    var id = share_with(rig, "j", Optional[ExecMode](), caps())
    assert_true(_only(rig, id, "a").value() == host("a"))
    var rig2 = Rig.reporting(reports(caps("exec", "sandbox-exec"), caps("exec", "container")))
    var id2 = share_with(rig2, "j", Optional[ExecMode](), caps())
    assert_true(_only(rig2, id2, "b").value() == host("b"))


def test_a_job_that_needs_layered_rootfs_is_placed_only_on_a_host_that_reports_it() raises:
    var need = caps("layered-rootfs", "true")
    var rig = Rig.reporting(reports(caps("layered-rootfs", "true"), caps()))
    var id = share_with(rig, "j", Optional[ExecMode](), need)
    assert_true(placed_on(rig, id).value() == host("a"))
    var rig2 = Rig.reporting(reports(caps(), caps("layered-rootfs", "false")))
    var id2 = share_with(rig2, "j", Optional[ExecMode](), need)
    assert_false(Bool(placed_on(rig2, id2)))
    assert_true(_read(rig2, id2).state == JobState.Queued)


def test_a_job_that_needs_a_mount_provider_is_placed_only_on_a_host_that_reports_it() raises:
    var need = caps("mount-provider.tierstore", "true")
    var rig = Rig.reporting(reports(caps("mount-provider.tierstore", "true"), caps()))
    var id = share_with(rig, "j", Optional[ExecMode](), need)
    assert_true(placed_on(rig, id).value() == host("a"))
    var rig2 = Rig.reporting(reports(caps("mount-provider.cache", "true"), caps("mount-provider.tierstore", "false")))
    var id2 = share_with(rig2, "j", Optional[ExecMode](), need)
    assert_false(Bool(placed_on(rig2, id2)))
    assert_true(_read(rig2, id2).state == JobState.Queued)


def main() raises:
    test_a_job_with_no_room_waits_for_capacity_from_the_pass_that_found_none()
    test_a_job_no_open_host_can_run_says_so()
    test_a_whole_host_job_waits_for_a_whole_host_and_then_names_its_mark()
    test_a_quota_refusal_backs_the_job_off_and_outlives_no_room()
    test_a_failover_then_a_launch_is_recorded_in_order()
    test_a_placement_records_placed_with_what_pass_2_told_before_it()
    test_a_whole_host_commit_records_placed()
    test_a_status_write_that_fails_is_counted_and_written_at_the_next_pass()
    test_what_pass_2_told_survives_a_status_write_that_failed()
    test_what_pass_2_told_survives_a_placement_that_failed()
    test_a_job_with_an_exec_mode_is_placed_only_on_a_host_that_reports_it()
    test_a_job_with_no_exec_mode_is_placed_on_a_host_of_either()
    test_a_job_that_needs_layered_rootfs_is_placed_only_on_a_host_that_reports_it()
    test_a_job_that_needs_a_mount_provider_is_placed_only_on_a_host_that_reports_it()
