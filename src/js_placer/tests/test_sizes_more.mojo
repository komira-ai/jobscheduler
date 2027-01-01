# =============================================================================
# test_sizes_more.mojo: the sizes of the jobs that book nothing (`JobSizes`): the
# tests of the Rust file after the first eight (test_sizes.mojo holds those).
#
# Ported from crates/js-sched-placer/src/sizes_tests.rs.
#
# The last three tests went through a placer's pass in Rust (`pass(&placer,
# &tables)`, `placer.learn_freed`, `placer.learn_ended`); here they are written
# over `sizes_pass` (the sizes half of a pass: learn the freed runs, size and
# place each queued job on host `a`, write the sizes), `learn_freed` and
# `learn_ended` with an explicit `now`. The placer's own clock is at zero in the
# Rust file and stays `at(0)` here; the store's clock is `tables.clock`. A Rust
# `Duration` is a `UInt64` of nanoseconds (`SEC` is one second); Rust's
# `Duration::MAX` has no nanosecond form, so the saturating case of
# `days_and_durations_convert_whole_and_saturating` is asserted at
# `UInt64.MAX` nanoseconds (see the test).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    AllocationRecord,
    AllocationStep,
    Booked,
    EndReason,
    JobEnd,
    JobId,
    JobRecord,
    JobState,
    Output,
)
from js_sizing import Bounds, Day, GIB, MIB
from js_types.sched import Resources
from js_placer import (
    JobSizes,
    bounds_of,
    class_name,
    day_of,
    freed,
    key_of,
    learn_ended,
    learn_freed,
    micros,
    millis,
    observe,
    sized,
    set_bounds,
)
from js_placer.testing import Tables, at, host, spec_of
from js_placer.testing_sizes import (
    MODULE_COLD,
    allocation,
    booked,
    bounds,
    capacity,
    exited,
    finish,
    finish_at,
    needs,
    of_class,
    queued,
    ran,
    runs,
    size,
    sizes_pass,
    submit,
    taught,
)

comptime SEC: UInt64 = 1_000_000_000


def _books(
    sizes: JobSizes, job: JobRecord, cpu: UInt64, memory: UInt64, msg: String = ""
) raises:
    """Asserts that `sizes` books `cpu` millicores and `memory` bytes for `job`."""
    var got = size(sizes, job)
    assert_equal(got[0], cpu, msg + " (cpu)")
    assert_equal(got[1], memory, msg + " (memory)")


def _memory_of(sizes: JobSizes, job: JobRecord) raises -> UInt64:
    """The memory `sizes` books for `job`."""
    var got = size(sizes, job)
    return got[1]


def _one_host(cpu_millis: UInt64, memory_bytes: UInt64) -> Optional[Bounds]:
    """The bounds of the one host of `cpu_millis` and `memory_bytes`."""
    var hosts = List[Resources]()
    hosts.append(capacity(cpu_millis, memory_bytes))
    return bounds_of(hosts)


def _module_sizes() raises -> JobSizes:
    """Sizes with the cold size of these tests, over the one host `a` of 32 cores and 16 GiB
    the Rust file's placer opens."""
    var sizes = JobSizes.with_cold(MODULE_COLD)
    set_bounds(sizes, Optional[Bounds](bounds()))
    return sizes^


def _padded(n: Int) -> String:
    """`n` in decimal, zero-padded to four digits."""
    var text = String(n)
    while text.byte_length() < 4:
        var joined = "0" + text
        text = joined^
    return text^


def _is_hex(text: String, from_byte: Int) -> Bool:
    """Whether every byte of `text` from `from_byte` is an ASCII hex digit."""
    var bytes = text.as_bytes()
    for i in range(from_byte, len(bytes)):
        var c = bytes[i]
        var digit = c >= UInt8(ord("0")) and c <= UInt8(ord("9"))
        var lower = c >= UInt8(ord("a")) and c <= UInt8(ord("f"))
        var upper = c >= UInt8(ord("A")) and c <= UInt8(ord("F"))
        if not (digit or lower or upper):
            return False
    return True


# Asserts that a job that never ran, booked the whole host or was lost with no result
# teaches nothing. Catches a run built from a job with no start, no result or no share.
def test_a_job_that_never_ran_had_the_whole_host_or_no_result_teaches_nothing() raises:
    var tables = Tables()
    var sizes = JobSizes.with_cold(MODULE_COLD)
    var ok = ran(
        tables,
        "ok",
        Optional[String](),
        of_class("build", needs(0, 0)),
        booked(1, GIB),
        exited(0, GIB, 0),
    )
    assert_false(observe(sizes, ok, Booked.whole_host()), "the whole host")
    var lost = ran(
        tables,
        "lost",
        Optional[String](),
        of_class("build", needs(0, 0)),
        booked(1, GIB),
        JobEnd.lost(),
    )
    assert_false(observe(sizes, lost, booked(1, GIB)), "no result")
    _ = tables.submit_with("unstarted", of_class("build", needs(0, 0)))
    var id = JobId.parse("unstarted")
    _ = tables.jobs.place(id, host("a"), booked(1, GIB))
    var cancelled = JobEnd.cancelled(Optional[Int32](), Output())
    var ended = tables.jobs.end_and_free(id, cancelled^, EndReason.Cancelled)
    var unstarted = ended[0].copy()
    assert_false(observe(sizes, unstarted, booked(1, GIB)), "never started")


# Asserts that a success's peak sizes its class at least from its peak whatever its booking,
# since a booking is no limit (a contained job has no `memory.max`): five runs at 4 GiB less
# 100 MiB under a 4 GiB booking book the next job 5 GiB (they reached their booking, a step
# above it, which is also their peak with the margin), one run that used 6 GiB under a 4 GiB
# booking raises the next booking to 7.5 GiB at once and nothing kills it (it is a success,
# which teaches no floor), and runs at 90% of the booking book theirs. Catches a run at or
# above its booking taken as held at it with no margin, which keeps the class at a booking its
# jobs outgrow.
def test_a_success_at_or_above_its_booking_books_its_peak_and_raises_the_next_at_once() raises:
    var tables = Tables()
    var near = exited(0, 4 * GIB - 100 * MIB, 10 * SEC)
    var jobs = runs(tables, "near", 5, "build", booked(2000, 4 * GIB), near)
    var next = queued("next", of_class("build", needs(0, 0)))
    assert_equal(
        _memory_of(taught(jobs, booked(2000, 4 * GIB)), next), 5 * GIB
    )
    var over = exited(0, 6 * GIB, 10 * SEC)
    var more = runs(tables, "over", 1, "build", booked(2000, 4 * GIB), over)
    for job in more:
        jobs.append(job.copy())
    var sizes = taught(jobs, booked(2000, 4 * GIB))
    assert_equal(_memory_of(sizes, next), 30 * 256 * MIB, "raised at once")
    var class_ = sizes.summaries.get(key_of(next))
    assert_true(Bool(class_))
    assert_equal(UInt64(class_.value().oom_floor()), UInt64(0), "a success raises no floor")
    var below = exited(0, 4 * GIB - 400 * MIB, 10 * SEC)
    var lower = runs(tables, "below", 5, "build", booked(2000, 4 * GIB), below)
    assert_equal(
        _memory_of(taught(lower, booked(2000, 4 * GIB)), next), 18 * 256 * MIB
    )
    var unbooked = runs(tables, "zero", 1, "build", booked(2000, 0), near)
    var fresh = _module_sizes()
    assert_true(
        observe(fresh, unbooked[0], booked(2000, 0)),
        "a run with no booking is a run",
    )


# Asserts that runs taught before any host is known are kept and taught when the first
# bounds come, and that bounds of no host keep the last ones. Catches the runs a server
# replays at its start being taught against bounds no host has, or lost.
def test_runs_taught_before_any_host_is_known_are_taught_when_one_is() raises:
    var tables = Tables()
    var end = exited(0, 2 * GIB, 30 * SEC)
    var jobs = runs(tables, "build", 5, "build", booked(2000, 4 * GIB), end)
    var sizes = JobSizes.with_cold(MODULE_COLD)
    for job in jobs:
        assert_true(observe(sizes, job, booked(2000, 4 * GIB)))
    var next = queued("next", of_class("build", needs(0, 0)))
    set_bounds(sizes, Optional[Bounds]())
    assert_true(sized(sizes, next, Day(0)) == next)
    set_bounds(sizes, Optional[Bounds](bounds()))
    _books(sizes, next, 3000, 11 * 256 * MIB)
    set_bounds(sizes, Optional[Bounds]())
    _books(sizes, next, 3000, 11 * 256 * MIB, "the last bounds stay")


# Asserts that each allocation gone from the live set since the last call is named once,
# with what it booked. Catches a run taught twice, or a free never seen.
def test_freed_names_each_allocation_gone_since_the_last_call_once() raises:
    var tables = Tables()
    var ids = List[AllocationRecord]()
    var names = List[String]()
    names.append("first")
    names.append("second")
    for name in names:
        _ = tables.submit_with(name.copy(), spec_of(needs(1, 1), 600))
        var placed = tables.jobs.place(JobId.parse(name), host("a"), booked(1, 2))
        ids.append(placed[1].copy())
    var sizes = JobSizes.with_cold(MODULE_COLD)
    assert_equal(len(freed(sizes, ids)), 0)
    var rest = List[AllocationRecord]()
    rest.append(ids[1].copy())
    var gone = freed(sizes, rest)
    assert_equal(len(gone), 1)
    assert_true(gone[0].job == ids[0].job)
    assert_true(gone[0].booked == booked(1, 2))
    assert_equal(len(freed(sizes, rest)), 0)


# Asserts the bounds of a set of hosts: none with no host or no memory; otherwise the
# largest host's memory and cores, with a cold booking of the default 4 GiB held at that
# memory (4 GiB on a host of 16 GiB and 100 bytes or of 251 GiB, 2 GiB on a host of 2 GiB),
# and cores beyond what the estimator counts held at its most. Catches a cold booking taken
# from the host's size, one above the host, or a count that wraps.
def test_the_bounds_are_the_largest_hosts_with_the_default_cold_memory() raises:
    assert_false(Bool(bounds_of(List[Resources]())))
    assert_false(Bool(_one_host(8000, 0)))
    var hosts = List[Resources]()
    hosts.append(capacity(8000, 16 * GIB + 100))
    hosts.append(capacity(1000, GIB))
    var found = bounds_of(hosts)
    assert_true(Bool(found))
    var odd = found.value()
    assert_equal(odd.default_memory, 4 * GIB)
    assert_equal(odd.host_memory, 16 * GIB + 100)
    assert_equal(UInt64(odd.node_cpu_millis), UInt64(8000))
    var farm = _one_host(88_000, 251 * GIB)
    assert_true(Bool(farm))
    assert_equal(farm.value().default_memory, 4 * GIB)
    var small = _one_host(1000, 2 * GIB)
    assert_true(Bool(small))
    assert_equal(small.value().default_memory, 2 * GIB)
    var many = _one_host(UInt64.MAX, GIB)
    assert_true(Bool(many))
    assert_equal(UInt64(many.value().node_cpu_millis), UInt64(UInt32.MAX))


# Asserts that the estimator's day is the whole days since the epoch, held at its most past
# what a day counts, and that durations convert saturating. Catches a day off by one at
# midnight or a conversion that wraps.
#
# A Rust `Duration` is a `UInt64` of nanoseconds here, so the longest duration is
# `UInt64.MAX` nanoseconds and its conversions are `UInt64.MAX // 1_000_000`
# milliseconds and `UInt64.MAX // 1_000` microseconds (Rust's `Duration::MAX` saturates
# the `u64` count of milliseconds; this one cannot exceed it).
def test_days_and_durations_convert_whole_and_saturating() raises:
    assert_equal(day_of(at(0)), Day(0))
    assert_equal(day_of(at(86_399_999)), Day(0))
    assert_equal(day_of(at(86_400_000)), Day(1))
    assert_equal(day_of(at(UInt64.MAX)), Day(UInt32.MAX))
    assert_equal(millis(UInt64.MAX), UInt64.MAX // 1_000_000)
    assert_equal(micros(UInt64.MAX), UInt64.MAX // 1_000)
    assert_equal(millis(1_500_000), UInt64(1))
    assert_equal(micros(1_500_000), UInt64(1500))


def _plain(id: String, command: String, flag: String, value: String) raises -> JobRecord:
    """The queued job `id` that runs `command` with the arguments `flag` and `value`."""
    var spec = spec_of(needs(0, 0), 600)
    spec.command = List[String]()
    spec.command.append(command)
    spec.args = List[String]()
    spec.args.append(flag)
    spec.args.append(value)
    return queued(id, spec)


# Asserts the name a class is recorded under: the `size-class` label as it is, else `run-` and
# 16 hex digits that are the same for one command, whatever its arguments, and differ for
# another command. Catches a name built from the job's id or its arguments, which a repeat run
# never shares.
def test_a_class_is_named_by_its_label_else_by_the_hash_of_its_command() raises:
    var labelled = queued("one", of_class("kbf.cargo-test.kbf-server", needs(0, 0)))
    assert_equal(class_name(labelled), "kbf.cargo-test.kbf-server")
    var name = class_name(_plain("first", "test", "--lease", "1"))
    assert_true(name.startswith("run-"), name)
    assert_equal(name.byte_length(), 4 + 16, name)
    assert_true(_is_hex(name, 4), name)
    assert_equal(
        class_name(_plain("second", "test", "--lease", "2")), name, "a repeat run"
    )
    assert_true(
        class_name(_plain("third", "bench", "--lease", "1")) != name,
        "another command",
    )


# Asserts the pass end to end: a job that books nothing is placed booked the cold size (its
# own needs stay as submitted), each run is learned once its allocation is freed (from the
# first run on, the class books what its runs used: their CPU and `1.2 x` their peak plus
# 128 MiB), and after five runs the next job of the class is booked the same.
# Catches a pass that books 0 for a job that names nothing (which packs a host without
# bound), a size written over the job's own needs (a retried submit would no longer be the
# same job), and a job placed and freed between two passes never learned.
def test_a_pass_books_a_job_that_books_nothing_from_its_class_and_learns_each_freed_run() raises:
    var tables = Tables()
    var sizes = _module_sizes()
    for run in range(5):
        var id = "build-" + String(run)
        submit(tables, id, "build")
        var placed = sizes_pass(tables, sizes, at(0))
        assert_equal(len(placed), 1)
        assert_true(placed[0] == JobId.parse(id))
        var expected = booked(2000, 4 * GIB)
        if run != 0:
            expected = booked(3000, 11 * 256 * MIB)
        assert_true(
            allocation(tables, id) == expected,
            "run " + String(run) + ": cold until a run is learned, then what the runs used",
        )
        var record = tables.jobs.get_job(JobId.parse(id))
        assert_true(Bool(record))
        assert_true(record.value().spec.needs == needs(0, 0), "the job's own needs stay")
        finish(tables, id)
    submit(tables, "next", "build")
    _ = sizes_pass(tables, sizes, at(0))
    assert_true(allocation(tables, "next") == booked(3000, 11 * 256 * MIB))


# Asserts that a freed job the store no longer holds, or whose read fails, teaches nothing
# and ends nothing: the class stays cold. Catches a failed read that stops the pass.
def test_a_freed_job_that_cannot_be_read_teaches_nothing() raises:
    var tables = Tables()
    var other = Tables()
    var sizes = _module_sizes()
    submit(other, "elsewhere", "build")
    var id = JobId.parse("elsewhere")
    var placed = other.jobs.place(id, host("a"), booked(1, 1))
    var rows = List[AllocationRecord]()
    rows.append(placed[1].copy())
    learn_freed(tables.jobs, sizes, rows)
    learn_freed(tables.jobs, sizes, List[AllocationRecord]())
    submit(tables, "held", "build")
    var held = JobId.parse("held")
    var held_row = tables.jobs.place(held, host("a"), booked(1, 1))
    var held_rows = List[AllocationRecord]()
    held_rows.append(held_row[1].copy())
    learn_freed(tables.jobs, sizes, held_rows)
    tables.store[].fail_read_after(0)
    learn_freed(tables.jobs, sizes, List[AllocationRecord]())
    var next = queued("next", of_class("build", needs(0, 0)))
    set_bounds(sizes, Optional[Bounds](bounds()))
    _books(sizes, next, 2000, 4 * GIB)


# Asserts what a server's start teaches: every ended job the store holds whose allocation is
# freed, over more than one page of the table, with what it booked, and nothing of a queued, a
# live or an ended but still releasing job; those are learned when a later pass sees them
# freed. A store that fails the read
# answers its error. Catches a restart that forgets the history, a replay that stops at the
# first page, and a live job taught twice or never.
def test_a_start_teaches_every_ended_job_and_a_later_pass_each_job_live_then() raises:
    var tables = Tables()
    var end = exited(0, 2 * GIB, 30 * SEC)
    _ = runs(tables, "build", 4, "build", booked(2000, 4 * GIB), end)
    for filler in range(1000):
        var name = "zz-" + _padded(filler)
        _ = tables.submit_with(name.copy(), spec_of(needs(1, 1), 600))
        var id = JobId.parse(name)
        _ = tables.jobs.place(id, host("a"), booked(1, 1))
        var cancelled = JobEnd.cancelled(Optional[Int32](), Output())
        _ = tables.jobs.end_and_free(id, cancelled^, EndReason.Cancelled)
    submit(tables, "live", "build")
    var live = JobId.parse("live")
    _ = tables.jobs.place(live, host("a"), booked(2000, 4 * GIB))
    submit(tables, "releasing", "build")
    var releasing = JobId.parse("releasing")
    _ = tables.jobs.place(releasing, host("a"), booked(2000, 4 * GIB))
    _ = tables.jobs.transition(releasing, JobState.Placed, JobState.Starting)
    _ = tables.jobs.transition(releasing, JobState.Starting, JobState.Running)
    var started = tables.clock.now_ns() // 1_000_000
    tables.set_ms(started + 10_000)
    var releasing_end = exited(0, 2 * GIB, 30 * SEC)
    _ = tables.jobs.end_job(releasing, releasing_end^)
    _ = tables.jobs.mark_releasing(releasing)
    var sizes = _module_sizes()
    assert_equal(
        learn_ended(tables.jobs, sizes, at(0)),
        4,
        "a job ended but not yet freed waits for its free",
    )
    submit(tables, "next", "build")
    _ = sizes_pass(tables, sizes, at(0))
    assert_true(
        allocation(tables, "next") == booked(3000, 11 * 256 * MIB),
        "four runs: what they used",
    )
    finish_at(tables, "live", 3 * GIB)
    var freed_row = tables.jobs.free(releasing, EndReason.Exited)
    assert_true(freed_row.step == AllocationStep.Freed)
    submit(tables, "after", "build")
    _ = sizes_pass(tables, sizes, at(0))
    assert_true(
        allocation(tables, "after") == booked(3000, 15 * 256 * MIB),
        "six with the live one (3 GiB) and the releasing one",
    )
    assert_equal(learn_ended(tables.jobs, sizes, at(0)), 6, "each ended run once")
    tables.store[].fail_read_after(0)
    var failed = False
    try:
        _ = learn_ended(tables.jobs, sizes, at(0))
    except e:
        failed = True
    assert_true(failed, "a store that fails the read answers its error")


def main() raises:
    test_a_job_that_never_ran_had_the_whole_host_or_no_result_teaches_nothing()
    test_a_success_at_or_above_its_booking_books_its_peak_and_raises_the_next_at_once()
    test_runs_taught_before_any_host_is_known_are_taught_when_one_is()
    test_freed_names_each_allocation_gone_since_the_last_call_once()
    test_the_bounds_are_the_largest_hosts_with_the_default_cold_memory()
    test_days_and_durations_convert_whole_and_saturating()
    test_a_class_is_named_by_its_label_else_by_the_hash_of_its_command()
    test_a_pass_books_a_job_that_books_nothing_from_its_class_and_learns_each_freed_run()
    test_a_freed_job_that_cannot_be_read_teaches_nothing()
    test_a_start_teaches_every_ended_job_and_a_later_pass_each_job_live_then()
    print("test_sizes_more: PASS")
