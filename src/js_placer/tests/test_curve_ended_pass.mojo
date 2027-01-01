# =============================================================================
# test_curve_ended_pass.mojo: what a curve host's CPU sum holds of a job whose
# allocation is not freed yet though its host has reported its end, through whole
# passes over the job tables: a host of 88 cores, and a class `compile` whose runs
# use four cores for their first 200 s and a quarter core to 240 s. The sum is
# over running jobs, so such a job is no term of it, and what it used of the
# newest window is not left in the reading's correction; a job that ended any
# other way may still run, and stays.
#
# The port of crates/js-sched-placer/src/curve_ended_pass_tests.rs: the five tests
# jobs_whose_exit_the_host_reported_are_not_charged_and_a_waiting_job_takes_their_room,
# what_an_ended_job_used_of_the_window_is_taken_out_of_the_reading,
# an_ended_job_with_no_usage_is_not_charged_and_its_use_stays_in_the_reading,
# a_releasing_job_its_host_has_not_reported_ended_stays_charged and
# an_ended_jobs_record_is_read_again_until_its_end_is_found.
#
# Differences from the Rust tests: the events of the first test are a list of
# `_Event` sorted by (time, job, ends); the five ways a releasing job leaves are
# cases selected by number; the engine is taken with `engine()`.
# =============================================================================

from js_jobs import (
    AllocationRecord,
    AttemptOutcome,
    AttemptRecord,
    AttemptUsage,
    ClientName,
    CpuPeak,
    CpuThrottle,
    EndReason,
    JobEnd,
    JobId,
    JobState,
    NewJob,
    Output,
    ResourceUsage,
    ResultReason,
    StartFailure,
)
from js_placer.curves import CurveSettings
from js_placer.engine_curve import table_of
from js_placer.engine_hosts import heard
from js_placer.placer_sizes import read_live_curves
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host, store
from js_placer.testing_curve_pass import PassRig, offering
from js_placer.testing_curve_room import MIB, NOW_MS, assert_texts, busy_until, figures, names_of, reading, spec_of_class
from js_placer.testing_curves import teach
from js_types.sched.usage import NodeLoad
from std.testing import assert_equal, assert_true

comptime COMPILE: UInt64 = 4_000
"""What a job of `compile` is charged in its first 200 s, in millicores."""


def _placer() raises -> PassRig:
    # A placer that books the host `a` by curve, with `compile` taught (24 runs). The runs are recorded in tables of their own: they take
    # longer than the store's clock may run before `NOW_MS`.
    var rig = PassRig(Curves.On, CurveSettings())
    var scratch = Tables()
    var `guard` = rig.placer.engine()
    teach(`guard`.cell[].engine.sizes, scratch, "compile", 24, busy_until(200, 64, 240))
    `guard`.release()
    return rig^


def _clock_to(rig: PassRig, ms: UInt64) raises:
    # Moves the store's clock to `ms`, which it must not have passed by more than the millisecond each commit of the events of one instant
    # takes.
    rig.tables.set_ms(ms)
    var now = rig.tables.clock.now_ns() // 1_000_000
    assert_true(now >= ms and now - ms < 50, String(now) + " for " + String(ms))


def _compile(mut rig: PassRig, id: String) raises -> AllocationRecord:
    # The running job `id` of `compile` on `a`, started at the store's time now: its allocation.
    return rig.running(id, "compile", COMPILE, True)


def _exit(cpu_ns: Optional[UInt64]) -> JobEnd:
    # An exit with code 0 after `cpu_ns` of CPU time, or with no usage reported.
    var output = Output()
    if cpu_ns:
        output.usage = Optional[ResourceUsage](
            ResourceUsage(
                cpu_time_ns=cpu_ns.value(),
                peak_memory_bytes=64 * MIB,
                cpu_throttle=Optional[CpuThrottle](),
                cpu_pressure_some_ns=Optional[UInt64](),
                cpu_peak=Optional[CpuPeak](),
                peak_swap_bytes=Optional[UInt64](),
                peak_open_files=Optional[UInt64](),
            )
        )
    return JobEnd.exited(0, output^)


def _queue(rig: PassRig, id: String, cpu: UInt64) raises:
    # Queues the job `id` that names `cpu` millicores and 64 MiB.
    var new = NewJob(
        id=Optional[JobId](JobId.parse(id)),
        spec=spec_of_class(id, cpu, 64 * MIB),
        priority=0,
        client=Optional[ClientName](),
    )
    _ = rig.tables.jobs.insert_queued(new)


def _sum(rig: PassRig) raises -> List[String]:
    # The sum of `a` as the last walk began: now, and 60 s ahead.
    var `guard` = rig.placer.engine()
    var table = `guard`.cell[].engine.book.tables.get(host("a")).value().copy()
    `guard`.release()
    return figures(Int(table.total_at(0)), Int(table.total_at(60_000)))


def _read(rig: PassRig, used: UInt64) raises:
    # `a` is read twice, the newest window 5 s long and closed at `NOW_MS`, with `used` millicores busy over it.
    var `guard` = rig.placer.engine()
    heard(`guard`.cell[].engine, host("a"), Optional[NodeLoad](reading(1, 0)), at(NOW_MS - 5_000))
    heard(`guard`.cell[].engine, host("a"), Optional[NodeLoad](reading(2, used)), at(NOW_MS))
    `guard`.release()


@fieldwise_init
struct _Event(Copyable, Movable):
    # A start or an end of a job at a time of the store's clock.
    var when: UInt64
    var id: String
    var ends: Bool

    def before(self, other: Self) -> Bool:
        if self.when != other.when:
            return self.when < other.when
        if self.id != other.id:
            return self.id < other.id
        return (not self.ends) and other.ends


# How long each of 16 compiles of one host ran and how long before a pass it had ended, in milliseconds, none of them freed yet: recorded on
# a farm host as one pass ran, 5 other jobs running beside them.
def _recorded() -> List[Tuple[UInt64, UInt64]]:
    var out = List[Tuple[UInt64, UInt64]]()
    out.append((UInt64(56_500), UInt64(55_000)))
    out.append((UInt64(56_400), UInt64(55_000)))
    out.append((UInt64(40_400), UInt64(55_000)))
    out.append((UInt64(50_800), UInt64(45_000)))
    out.append((UInt64(59_100), UInt64(45_000)))
    out.append((UInt64(98_100), UInt64(45_000)))
    out.append((UInt64(66_900), UInt64(45_000)))
    out.append((UInt64(67_000), UInt64(45_000)))
    out.append((UInt64(51_100), UInt64(45_000)))
    out.append((UInt64(93_300), UInt64(34_000)))
    out.append((UInt64(73_500), UInt64(22_000)))
    out.append((UInt64(120_600), UInt64(22_000)))
    out.append((UInt64(33_800), UInt64(22_000)))
    out.append((UInt64(35_600), UInt64(11_000)))
    out.append((UInt64(44_200), UInt64(8_000)))
    out.append((UInt64(41_700), UInt64(8_000)))
    return out^


# Behaviour: the sum of a host rebuilt from the leases and runs recorded on one: 5 running compiles and 16 whose exits the host reported 8
# to 55 s ago and has not confirmed removed. The host is booked the 5 that run, 20 000 m now and 60 s ahead, though the store and the
# scheduler still hold all 21 bookings, and a job of 30 000 m is placed there. Catches the 16 charged as if they ran (84 000 m of 88 000 m,
# the job refused on a host running 20 000 m), and their bookings counted as leases of the scheduler's once they are no jobs of the sum.
def test_jobs_whose_exit_the_host_reported_are_not_charged_and_a_waiting_job_takes_their_room() raises:
    var rig = _placer()
    # The starts and the ends in the order of the clock.
    var events = List[_Event]()
    var recorded = _recorded()
    for index in range(len(recorded)):
        var id = "ended-" + ("0" if index < 10 else "") + String(index)
        events.append(_Event(NOW_MS - recorded[index][1] - recorded[index][0], id, False))
        events.append(_Event(NOW_MS - recorded[index][1], id, True))
    for index in range(5):
        events.append(_Event(NOW_MS - 20_000, "runs-" + String(index), False))
    for i in range(1, len(events)):
        var j = i
        while j > 0 and events[j].before(events[j - 1]):
            var held = events[j].copy()
            events[j] = events[j - 1].copy()
            events[j - 1] = held^
            j -= 1
    for event in events:
        _clock_to(rig, event.when)
        if event.ends:
            _ = rig.tables.jobs.end_job(JobId.parse(event.id), _exit(Optional[UInt64](200_000_000_000)))
        else:
            _ = _compile(rig, event.id)
    _clock_to(rig, NOW_MS)
    _queue(rig, "next", 30_000)
    var placed = rig.pass_(offering(96_800))
    assert_equal(len(placed), 1)
    assert_equal(String(placed[0].as_str()), "next")
    var sums = rig.placer.curve_view().value().host_sums.copy()
    assert_equal(sums.get(host("a")).value().now, 5 * COMPILE + 30_000)
    assert_equal(len(rig.pass_(offering(96_800))), 0)
    var both = Int(5 * COMPILE + 30_000)
    assert_texts(_sum(rig), figures(both, both))


# Behaviour: what an ended job used of the newest window is taken out of the reading by its own measured CPU time, so it stays in no part
# of the sum: beside a running compile (4000 m), `long` ran 57.5 s at a mean of 6000 m and ended halfway through the 5 s window (3000 m of
# it), `short` used 2.001 s of CPU time in the one second it ran inside the window (400 m of it), and `before` ended as the window opened
# (none of it). The window reads 8400 m and the sum is the running compile's 4000 m with the 1000 m the window shows beyond the jobs, now,
# and 4020 m 60 s ahead (2 % of the 1000 m). Catches an ended job's past use left in the correction, its mean charged for the whole window,
# and use of before the window taken out of it.
def test_what_an_ended_job_used_of_the_window_is_taken_out_of_the_reading() raises:
    var rig = _placer()
    _clock_to(rig, NOW_MS - 60_000)
    for id in names_of("before", "long", "runs"):
        _ = _compile(rig, id)
    _end(rig, "before", NOW_MS - 5_000, 330_000)
    _clock_to(rig, NOW_MS - 4_000)
    _ = _compile(rig, "short")
    _end(rig, "short", NOW_MS - 3_000, 2_001)
    _end(rig, "long", NOW_MS - 2_500, 345_000)
    _clock_to(rig, NOW_MS)
    _read(rig, 8_400)
    assert_equal(len(rig.pass_(offering(96_800))), 0)
    assert_texts(_sum(rig), figures(5_000, 4_020))


def _end(mut rig: PassRig, id: String, at_ms: UInt64, cpu_ms: UInt64) raises:
    _clock_to(rig, at_ms)
    _ = rig.tables.jobs.end_job(JobId.parse(id), _exit(Optional[UInt64](cpu_ms * 1_000_000)))


# Behaviour: an ended job that reported no usage is no term either, and its unknown use of the window stays in the correction, which fades:
# beside a running compile, `silent` ended halfway through a window that reads 7000 m, and the sum is 7000 m now (4000 m and the
# correction's 3000 m) and 4060 m 60 s ahead (2 % of the correction). Catches a guess of the use of a job nothing was measured of, and such
# a job still charged its curve.
def test_an_ended_job_with_no_usage_is_not_charged_and_its_use_stays_in_the_reading() raises:
    var rig = _placer()
    _clock_to(rig, NOW_MS - 60_000)
    _ = _compile(rig, "runs")
    _ = _compile(rig, "silent")
    _clock_to(rig, NOW_MS - 2_500)
    _ = rig.tables.jobs.end_job(JobId.parse("silent"), _exit(Optional[UInt64]()))
    _clock_to(rig, NOW_MS)
    _read(rig, 7_000)
    assert_equal(len(rig.pass_(offering(96_800))), 0)
    assert_texts(_sum(rig), figures(7_000, 4_060))


def _stopped() -> AttemptRecord:
    return AttemptRecord(
        outcome=AttemptOutcome.HostLost,
        exit_code=Optional[Int32](),
        reason=Optional[ResultReason](),
        start_failure=Optional[StartFailure](),
        start_failure_detail=Optional[String](),
        usage=Optional[AttemptUsage](),
    )


def _act(mut rig: PassRig, kind: Int, id: JobId) raises:
    # What a test does to a job that runs, so its allocation is releasing.
    if kind == 0:
        _ = rig.tables.jobs.request_cancel(id)
        _ = rig.tables.jobs.mark_releasing(id)
    elif kind == 1:
        _ = rig.tables.jobs.request_cancel(id)
        _ = rig.tables.jobs.end_job(id, JobEnd.cancelled(Optional[Int32](), Output()))
    elif kind == 2:
        _ = rig.tables.jobs.end_job(id, JobEnd.host_silent())
    elif kind == 3:
        _ = rig.tables.jobs.end_job(id, JobEnd.lost())
    else:
        _ = rig.tables.jobs.retry_txn(id, _stopped(), store(NOW_MS + 600_000))


# Behaviour: a job whose host has not said it ended stays charged while its allocation is releasing: one asked to be cancelled, one lost,
# one whose host was silent, one cancelled, and one whose attempt was stopped and queued again are each a compile's 4000 m, now and 60 s
# ahead. Catches a releasing allocation taken for an ended container, which would book a host past what still runs on it.
def test_a_releasing_job_its_host_has_not_reported_ended_stays_charged() raises:
    var cases = names_of("cancel asked", "cancelled", "host silent", "lost", "queued again")
    for kind in range(5):
        var rig = _placer()
        _clock_to(rig, NOW_MS - 60_000)
        _ = _compile(rig, "releasing")
        _clock_to(rig, NOW_MS - 10_000)
        _act(rig, kind, JobId.parse("releasing"))
        _clock_to(rig, NOW_MS)
        assert_equal(len(rig.pass_(offering(96_800))), 0, cases[kind])
        assert_texts(_sum(rig), figures(Int(COMPILE), Int(COMPILE)), cases[kind])


def _charged(rig: PassRig) raises -> List[String]:
    var `guard` = rig.placer.engine()
    var table = table_of(`guard`.cell[].engine, host("a"), at(NOW_MS))
    `guard`.release()
    return figures(Int(table.total_at(0)), Int(table.total_at(60_000)))


def _reads(mut rig: PassRig, row: AllocationRecord) raises -> Int:
    _ = rig.tables.store[].take_reads()
    var rows = List[AllocationRecord]()
    rows.append(row.copy())
    read_live_curves(rig.placer, rig.tables.jobs, rows)
    return len(rig.tables.store[].take_reads())


# Behaviour: when the record of a job the engine has already read is read again: not while its allocation is booked; once its allocation is
# releasing, at each pass until a read finds the end (one that fails leaves the job charged), and not after. A job that failed is as ended
# as one that succeeded, one freed is gone, and its memory stays in the host's memory sum until then. Catches an end never seen because the
# start was known, a failed read that drops the charge, and a read of every ended job at every pass.
def test_an_ended_jobs_record_is_read_again_until_its_end_is_found() raises:
    var rig = _placer()
    _clock_to(rig, NOW_MS - 60_000)
    var booked = _compile(rig, "ends")
    var first = List[AllocationRecord]()
    first.append(booked.copy())
    read_live_curves(rig.placer, rig.tables.jobs, first)
    assert_equal(_reads(rig, booked), 0)
    assert_texts(_charged(rig), figures(Int(COMPILE), Int(COMPILE)))
    _clock_to(rig, NOW_MS - 10_000)
    var failed = JobEnd.exited(1, Output())
    var ended = rig.tables.jobs.end_job(JobId.parse("ends"), failed^)
    assert_true(ended.state == JobState.Failed, "the job failed")
    var releasing = rig.tables.jobs.get_allocation(JobId.parse("ends")).value().copy()
    rig.tables.store[].fail_read_after(0)
    var rows = List[AllocationRecord]()
    rows.append(releasing.copy())
    read_live_curves(rig.placer, rig.tables.jobs, rows)
    assert_texts(_charged(rig), figures(Int(COMPILE), Int(COMPILE)), "the read failed")
    assert_equal(_reads(rig, releasing), 1)
    assert_texts(_charged(rig), figures(0, 0))
    assert_equal(_reads(rig, releasing), 0)
    assert_texts(_charged(rig), figures(0, 0))
    var `guard` = rig.placer.engine()
    assert_equal(`guard`.cell[].engine.book.live.get(JobId.parse("ends")).value().memory_bytes, 64 * MIB)
    `guard`.release()
    _ = rig.tables.jobs.free(JobId.parse("ends"), EndReason.Exited)
    var row = rig.tables.jobs.get_allocation(JobId.parse("ends")).value().copy()
    assert_equal(_reads(rig, row), 0)
    var last = rig.placer.engine()
    assert_equal(len(last.cell[].engine.book.live), 0)
    last.release()


def main() raises:
    test_jobs_whose_exit_the_host_reported_are_not_charged_and_a_waiting_job_takes_their_room()
    test_what_an_ended_job_used_of_the_window_is_taken_out_of_the_reading()
    test_an_ended_job_with_no_usage_is_not_charged_and_its_use_stays_in_the_reading()
    test_a_releasing_job_its_host_has_not_reported_ended_stays_charged()
    test_an_ended_jobs_record_is_read_again_until_its_end_is_found()
    print("test_curve_ended_pass: PASS")
