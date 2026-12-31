# =============================================================================
# test_alloc_history_more.mojo: what else the usage history row of a free
# carries: the name of its class, its series, its attempt, its prediction and
# its start.
#
# The port of the tests `a_repeat_run_of_one_build_writes_its_row_under_the_
# same_name`, `a_build_targets_class_names_its_history_row`, `a_history_key_is_
# kept_byte_for_byte_in_the_history_row`, `the_history_row_of_a_free_carries_
# the_jobs_cpu_series`, `the_history_row_of_a_free_carries_the_jobs_memory_
# series`, `each_attempt_of_a_retried_job_writes_its_own_usage_row` and `the_
# history_row_of_a_free_carries_the_prediction_and_the_start` of
# crates/js-lease-server/src/job_alloc_tests.rs.
#
# Differences from the Rust tests: a `Duration` is a number of nanoseconds; the
# rows are read through `EndedHistory` over the rig's store
# (`testing_alloc.history_rows`).
#
# Catches a row keyed by its job id, image digest or args, a class cut, lowered
# or dropped on its way to the usage store, a series lost between the job's
# result and its usage row, an attempt left out of the row or counted on the
# first attempt, and a prediction or a start dropped.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import (
    AttemptOutcome,
    AttemptRecord,
    JobEnd,
    JobId,
    JobSpec,
    NewJob,
    Placement,
    ResourceUsage,
)
from js_types import (
    CpuSeries,
    HistoryKey,
    HostId,
    MemorySeries,
    Prediction,
    RetryPolicy,
    SIZE_CLASS_LABEL,
    SizeClass,
)
from js_usage import EndedRow, ProfileKey

from js_server_passes.alloc import Freed, free_allocation
from js_server_passes.alloc_history import profile_of
from js_server_passes.testing import (
    booked_share,
    exited,
    placed,
    policy,
    run,
    secs,
    spec,
    tables,
)
from js_server_passes.testing_alloc import (
    history_rows,
    labels,
    output,
    predicted,
    usage,
)


def _ms(ns: UInt64) -> UInt64:
    """`ns` nanoseconds in whole milliseconds."""
    return ns // 1_000_000


def _row(rows: List[EndedRow], name: String) raises -> EndedRow:
    """The row of the allocation named `name`."""
    for i in range(len(rows)):
        if rows[i].id.as_str() == name:
            return rows[i].copy()
    raise Error("no row named " + name)


def test_a_repeat_run_of_one_build_writes_its_row_under_the_same_name() raises:
    """A job's history row is kept under the name of what it builds, the same
    for a repeat run under another job id: the `size-class` label as it is,
    else `run-` and the hash of its image name and command (one name for two
    jobs that run the same command, whatever their args, another for another
    command). Each row keeps what its own run used. A label that is no profile
    key names none."""
    var r = tables()
    var peaks = List[UInt64]()
    peaks.append(UInt64(3) << 30)
    peaks.append(UInt64(5) << 30)
    var names = List[String]()
    names.append("build-1")
    names.append("build-2")
    for i in range(2):
        var named = spec(None)
        named.labels = labels("size-class", "kbf.cargo-test.kbf-server")
        var job = placed(r.jobs, names[i], "host-a", named^, booked_share())[0].copy()
        _ = run(r.jobs, job.id)
        r.clock.advance_ns(secs(10))
        _ = r.jobs.end_job(
            job.id,
            JobEnd.exited(
                0,
                output(
                    Optional[ResourceUsage](usage(20, peaks[i])),
                    Optional[CpuSeries](),
                    Optional[MemorySeries](),
                ),
            ),
        )
        _ = free_allocation(r.jobs, job.id, Freed.HostConfirmed)
    var name = ProfileKey.parse("kbf.cargo-test.kbf-server")
    var rows = history_rows(r)
    assert_equal(len(rows), 2)
    assert_equal(rows[0].id.as_str(), "build-1")
    assert_true(rows[0].profile.value() == name)
    assert_equal(rows[0].used.value().memory_bytes, peaks[0])
    assert_equal(rows[1].id.as_str(), "build-2")
    assert_true(rows[1].profile.value() == name)
    assert_equal(rows[1].used.value().memory_bytes, peaks[1])

    var first = placed(r.jobs, "plain-1", "host-a", spec(None), booked_share())[0].copy()
    var again = placed(r.jobs, "plain-2", "host-a", spec(None), booked_share())[0].copy()
    var with_args = spec(None)
    with_args.args = List[String]()
    with_args.args.append("--lease")
    with_args.args.append("plain-3")
    var args = placed(r.jobs, "plain-3", "host-a", with_args^, booked_share())[0].copy()
    var other_command = spec(None)
    other_command.command = List[String]()
    other_command.command.append("bench")
    var other = placed(r.jobs, "plain-4", "host-a", other_command^, booked_share())[0].copy()
    var plain = profile_of(first).value().copy()
    var bytes = plain.as_str().as_bytes()
    assert_equal(len(bytes), 20)
    assert_equal(String(plain.as_str()[byte=0:4]), "run-")
    for i in range(4, len(bytes)):
        var digit = bytes[i]
        var hex = (digit >= 48 and digit <= 57) or (digit >= 97 and digit <= 102)
        assert_true(hex, plain.as_str())
    assert_true(profile_of(again).value() == plain, "same command")
    assert_true(profile_of(args).value() == plain, "other args")
    assert_true(profile_of(other).value() != plain, "another command")

    var odd = spec(None)
    odd.labels = labels("size-class", "-odd")
    var oddity = placed(r.jobs, "odd", "host-a", odd^, booked_share())[0].copy()
    assert_true(profile_of(oddity) is None, "no profile key")


def test_a_build_targets_class_names_its_history_row() raises:
    """A job labelled with the class of a build target (`SizeClass.of_target`)
    keeps its history row under exactly that name, for a short target and for
    one long enough to be cut and hashed."""
    var r = tables()
    var long = "root//" + "deep/" * 20 + ":integration_test"
    var targets = List[String]()
    targets.append("root//crates/js-sched:js-sched")
    targets.append(long)
    var ids = List[String]()
    ids.append("target-1")
    ids.append("target-2")
    for i in range(2):
        var class_ = SizeClass.of_target(targets[i]).value().copy()
        var labelled = spec(None)
        labelled.labels = labels(SIZE_CLASS_LABEL, class_.as_str())
        var job = placed(r.jobs, ids[i], "host-a", labelled^, booked_share())[0].copy()
        var name = ProfileKey.parse(class_.as_str())
        assert_true(profile_of(job).value() == name, targets[i])


def test_a_history_key_is_kept_byte_for_byte_in_the_history_row() raises:
    """The history row of a job that sends a 200-byte history key (a build
    target's full name with slashes, a colon, capitals and spaces) keeps that
    class byte for byte as its `class_`, with no profile (the name is no
    profile key), and a job labelled with a short class keeps it as both."""
    var r = tables()
    var long = "Komira//" + "src/" * 40 + "json:json mojo_compile build"
    long += " x" * ((200 - long.byte_length()) // 2)
    long += "y" * (200 - long.byte_length())
    assert_equal(long.byte_length(), 200)
    var full = spec(None)
    full.history_key = Optional[HistoryKey](HistoryKey.parse(long))
    var short = spec(None)
    short.labels = labels("size-class", "compile")
    var ids = List[String]()
    ids.append("full-1")
    ids.append("short-1")
    var specs = List[JobSpec]()
    specs.append(full^)
    specs.append(short^)
    for i in range(2):
        var job = placed(r.jobs, ids[i], "host-a", specs[i].copy(), booked_share())[0].copy()
        _ = run(r.jobs, job.id)
        _ = r.jobs.end_job(job.id, exited(0))
        _ = free_allocation(r.jobs, job.id, Freed.HostConfirmed)
    var rows = history_rows(r)
    assert_equal(len(rows), 2)
    assert_equal(rows[0].id.as_str(), "full-1")
    assert_equal(rows[0].class_.value(), long)
    assert_true(rows[0].profile is None)
    assert_equal(rows[1].id.as_str(), "short-1")
    assert_equal(rows[1].class_.value(), "compile")
    assert_true(rows[1].profile.value() == ProfileKey.parse("compile"))


def _cpu_series() -> CpuSeries:
    """The CPU series of the series tests."""
    var points = List[UInt16]()
    points.append(0)
    points.append(16)
    points.append(40)
    return CpuSeries.new(2, points^, 5_500_000, True).value().copy()


def test_the_history_row_of_a_free_carries_the_jobs_cpu_series() raises:
    """The history row of a freed job carries the CPU series its result holds,
    as stored and whatever else the result reports: with a usage, without one
    (the series is not tied to it), and a job whose result holds no series, and
    one that was lost and has no result at all, are recorded with none."""
    var series = _cpu_series()
    var cases = List[String]()
    cases.append("with-usage")
    cases.append("no-usage")
    cases.append("no-series")
    var r = tables()
    for i in range(3):
        var job = placed(r.jobs, cases[i], "host-a", spec(None), booked_share())[0].copy()
        _ = run(r.jobs, job.id)
        r.clock.advance_ns(secs(5))
        var used = Optional[ResourceUsage]()
        if i != 1:
            used = Optional[ResourceUsage](usage(10, UInt64(1) << 20))
        var reported = Optional[CpuSeries]()
        if i != 2:
            reported = Optional[CpuSeries](series.copy())
        _ = r.jobs.end_job(
            job.id,
            JobEnd.exited(0, output(used, reported, Optional[MemorySeries]())),
        )
        _ = free_allocation(r.jobs, job.id, Freed.HostConfirmed)
    var lost = placed(r.jobs, "lost", "host-a", spec(None), booked_share())[0].copy()
    _ = r.jobs.end_job(lost.id, JobEnd.lost())
    _ = free_allocation(r.jobs, lost.id, Freed.ProviderAbsent)

    var rows = history_rows(r)
    assert_true(_row(rows, "with-usage").cpu_series.value() == series)
    assert_true(_row(rows, "with-usage").used is not None)
    assert_true(_row(rows, "no-usage").cpu_series.value() == series)
    assert_true(_row(rows, "no-usage").used is None)
    assert_true(_row(rows, "no-series").cpu_series is None)
    assert_true(_row(rows, "lost").cpu_series is None)


def test_the_history_row_of_a_free_carries_the_jobs_memory_series() raises:
    """The history row of a freed job carries the memory series its result
    holds, as stored (points above 16 bits kept whole) and whatever else the
    result reports: with a usage whose peak differs from the series' peak,
    without a usage, and beside a CPU series, which stays as it is; and a job
    whose result holds no memory series, and one that was lost and has no
    result at all, are recorded with none."""
    var points = List[UInt32]()
    points.append(1)
    points.append(70_000)
    points.append(UInt32.MAX)
    var memory = MemorySeries.new(4, points^, 9_500_000, False).value().copy()
    var cpu_points = List[UInt16]()
    cpu_points.append(16)
    cpu_points.append(32)
    var cpu = CpuSeries.new(4, cpu_points^, 9_500_000, False).value().copy()
    var names = List[String]()
    names.append("with-usage")
    names.append("no-usage")
    names.append("with-cpu")
    names.append("no-memory")
    var r = tables()
    for i in range(4):
        var job = placed(r.jobs, names[i], "host-a", spec(None), booked_share())[0].copy()
        _ = run(r.jobs, job.id)
        r.clock.advance_ns(secs(5))
        var used = Optional[ResourceUsage]()
        if i == 0 or i == 3:
            used = Optional[ResourceUsage](usage(10, UInt64(3) << 30))
        var cpu_series = Optional[CpuSeries]()
        if i >= 2:
            cpu_series = Optional[CpuSeries](cpu.copy())
        var memory_series = Optional[MemorySeries]()
        if i != 3:
            memory_series = Optional[MemorySeries](memory.copy())
        _ = r.jobs.end_job(
            job.id,
            JobEnd.exited(0, output(used, cpu_series, memory_series)),
        )
        _ = free_allocation(r.jobs, job.id, Freed.HostConfirmed)
    var lost = placed(r.jobs, "lost", "host-a", spec(None), booked_share())[0].copy()
    _ = r.jobs.end_job(lost.id, JobEnd.lost())
    _ = free_allocation(r.jobs, lost.id, Freed.ProviderAbsent)

    var rows = history_rows(r)
    var with_usage = _row(rows, "with-usage")
    assert_true(with_usage.memory_series.value() == memory)
    assert_true(with_usage.cpu_series is None)
    var no_usage = _row(rows, "no-usage")
    assert_true(no_usage.memory_series.value() == memory)
    assert_true(no_usage.cpu_series is None)
    var with_cpu = _row(rows, "with-cpu")
    assert_true(with_cpu.memory_series.value() == memory)
    assert_true(with_cpu.cpu_series.value() == cpu)
    var no_memory = _row(rows, "no-memory")
    assert_true(no_memory.memory_series is None)
    assert_true(no_memory.cpu_series.value() == cpu)
    var lost_row = _row(rows, "lost")
    assert_true(lost_row.memory_series is None)
    assert_true(lost_row.cpu_series is None)


def test_each_attempt_of_a_retried_job_writes_its_own_usage_row() raises:
    """A job on its first attempt writes a usage row with no attempt, after one
    retry (its host lost) the job's second placement, end and free write a
    second row with attempt 2, the first attempt's row, written at its own free
    after the retry queued the job again, still says none, and both rows exist,
    one per attempt, under the job's name."""
    var r = tables()
    var retrying = spec(Optional[RetryPolicy](policy(3)))
    var job = placed(r.jobs, "job-retry", "host-a", retrying^, booked_share())[0].copy()
    r.clock.advance_ns(secs(1))
    _ = run(r.jobs, job.id)
    r.clock.advance_ns(secs(2))
    var lost = AttemptRecord(
        outcome=AttemptOutcome.HostLost,
        exit_code=Optional[Int32](),
        reason=None,
        start_failure=None,
        start_failure_detail=Optional[String](),
        usage=None,
    )
    var not_before = r.jobs.now().saturating_add(secs(1))
    var queued = r.jobs.retry_txn(job.id, lost^, not_before)
    assert_equal(queued.attempt.number(), UInt32(1))
    _ = free_allocation(r.jobs, job.id, Freed.ProviderAbsent)
    var first = history_rows(r)
    assert_equal(len(first), 1)
    assert_true(first[0].attempt is None, "first attempt's row")
    assert_equal(first[0].id.as_str(), "job-retry")
    var entry = queued.attempt.history()[0].copy()
    var started = entry.started_at.value()
    assert_equal(
        first[0].queued_ms.value(),
        _ms(entry.placed_at.since(entry.queued_at)),
    )
    assert_equal(first[0].run_ms.value(), _ms(entry.ended_at.since(started)))
    assert_true(first[0].run_ms.value() >= 2000, "the first attempt ran two seconds")

    r.clock.advance_ns(secs(3))
    var second = r.jobs.place(job.id, HostId.new("host-a"), booked_share())[1].copy()
    assert_equal(r.jobs.get_job(job.id).value().attempt.number(), UInt32(2))
    r.clock.advance_ns(secs(1))
    _ = r.jobs.end_job(job.id, JobEnd.lost())
    _ = free_allocation(r.jobs, job.id, Freed.ProviderAbsent)
    var rows = history_rows(r)
    assert_equal(len(rows), 2)
    assert_equal(rows[0], first[0])
    assert_equal(rows[1].attempt.value(), UInt32(2))
    assert_equal(rows[1].id.as_str(), "job-retry")
    assert_equal(
        rows[1].queued_ms.value(),
        _ms(second.created_at.since(not_before)),
    )
    assert_equal(rows[1].run_ms.value(), UInt64(0))


def test_the_history_row_of_a_free_carries_the_prediction_and_the_start() raises:
    """The history row of a freed job carries the prediction its placement
    stored and the start of its attempt (in milliseconds, as the job's record
    holds it), a job placed with no prediction writes none, and a job that
    never started writes no start."""
    var r = tables()
    var id = JobId.parse("job-p")
    _ = r.jobs.insert_queued(
        NewJob(
            id=Optional[JobId](id.copy()),
            spec=spec(None),
            priority=0,
            client=None,
        )
    )
    r.clock.advance_ns(secs(2))
    var placement = Placement()
    placement.prediction = Optional[Prediction](predicted())
    _ = r.jobs.place_with(id, HostId.new("host-a"), booked_share(), placement^)
    _ = run(r.jobs, id)
    r.clock.advance_ns(secs(3))
    _ = r.jobs.end_job(id, exited(0))
    _ = free_allocation(r.jobs, id, Freed.HostConfirmed)

    var unplaced = placed(r.jobs, "job-n", "host-a", spec(None), booked_share())[0].copy()
    _ = r.jobs.end_job(unplaced.id, JobEnd.lost())
    _ = free_allocation(r.jobs, unplaced.id, Freed.ProviderAbsent)

    var rows = history_rows(r)
    var started = r.jobs.get_job(id).value().started_at.value()
    var predicted_row = _row(rows, "job-p")
    assert_true(predicted_row.prediction.value() == predicted())
    assert_equal(predicted_row.started_ms.value(), _ms(started.ns))
    var unplaced_row = _row(rows, "job-n")
    assert_true(unplaced_row.prediction is None)
    assert_true(unplaced_row.started_ms is None)


def main() raises:
    test_a_repeat_run_of_one_build_writes_its_row_under_the_same_name()
    test_a_build_targets_class_names_its_history_row()
    test_a_history_key_is_kept_byte_for_byte_in_the_history_row()
    test_the_history_row_of_a_free_carries_the_jobs_cpu_series()
    test_the_history_row_of_a_free_carries_the_jobs_memory_series()
    test_each_attempt_of_a_retried_job_writes_its_own_usage_row()
    test_the_history_row_of_a_free_carries_the_prediction_and_the_start()
    print("test_alloc_history_more: PASS")
