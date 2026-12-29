# Ported from crates/js-sched-placer/src/sizes_target_tests.rs (all seven of its tests are here).
#
# A job's target class (`target_key_of`): the class its `size-class` label names beside its
# history key, which every run teaches, its peak and its memory series, and which a restarted
# server loads as the last one kept it.
#
# Differences from the Rust file: `a_restarted_server_keeps_the_target_class_s_memory_runs`
# has no SchedPlacer: a server is a `JobSizes` over one host of 88 cores and 256 GiB
# (`js_placer.testing_stored.sizes_in`), `load_sizes`, `begin_teaching`, `teach` and
# `sizes_pass` stand for the placer's start and pass. `mean_memory_of` (a test-only method
# of the Rust file `sizes_mean_tests.rs`) is `_mean_memory_of` below. A `Duration` is
# nanoseconds.

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, CpuPeak, JobEnd, JobRecord, JobSpec, ResultReason
from js_sizing import Bounds, Day, Key
from js_types import (
    CpuSeries,
    HistoryKey,
    Labels,
    MemoryBasis,
    MemorySeries,
)

from js_placer import (
    BRIDGE_PAGES,
    Curves,
    JobSizes,
    KindCurves,
    client_key_of,
    key_of,
    load_sizes,
    observe,
    set_bounds,
    begin_teaching,
    teach,
)
from js_placer.sizes_mean import MeanKeys, mean_keys_of
from js_placer.sizes_mean_on import class_mean_memory_of, mean_memory_under
from js_placer.sizes_profile_on import (
    curve_counts,
    memory_basis,
    memory_charge_of,
    memory_curve_counts,
)
from js_placer.sizes_target import target_key_of
from js_placer.testing import Tables, at
from js_placer.testing_curves import memory_run_of, queued_spec, run_booking, spec_of_action
from js_placer.testing_sizes import (
    GIB,
    MIB,
    booked,
    exited,
    needs,
    of_class,
    output,
    ran,
    ran_for,
    sizes_pass,
)
from js_placer.testing_stored import sizes_in as placer_in

# The farm time of the placers: after every run the tests record.
comptime NOW_MS: UInt64 = 5_000_000

# The `size-class` label of the tests' actions: their target and kind.
comptime TARGET = "sdk-exec.mojo-compile.build"

# The `size-fallback` label of the tests' actions: their kind.
comptime KIND = "mojo-compile.build.kind"

# The history key of the compile that makes `json` a target of its own.
comptime JSON_ACTION = "komira//src/json:json mojo_compile lib/json.mojoc"


def _secs(n: UInt64) -> UInt64:
    """A duration of `n` seconds, in nanoseconds."""
    return n * 1_000_000_000


# The history key of `sdk_exec`'s coverage test compile of `test`.
def _action(test: String) -> String:
    return String(
        "komira//src/sdk_exec:sdk_exec mojo_compile cov/tests/", test, "/", test
    )


# The spec of `sdk_exec`'s coverage test compile of `test`.
def _spec(test: String) raises -> JobSpec:
    return spec_of_action(_action(test), String(TARGET), String(KIND))


# The estimator's key of the class a queued job of `spec` is of.
def _key_of(var spec: JobSpec) raises -> Key:
    var tables = Tables()
    return key_of(queued_spec(tables, "probe", spec^))


# The target class's key of a queued job of `spec`.
def _target_of(var spec: JobSpec) raises -> Optional[Key]:
    var tables = Tables()
    return target_key_of(queued_spec(tables, "probe", spec^))


# The flat figure on `day` of a job whose figure `keys` read, under the bounds the history
# holds; nothing while no host's bounds are known (`mean_memory_of` of `sizes_mean_tests.rs`).
def _mean_memory_of(
    sizes: JobSizes, keys: MeanKeys, day: Day
) -> Optional[UInt64]:
    if not sizes.bounds:
        return Optional[UInt64]()
    return Optional[UInt64](mean_memory_under(sizes, keys, day, sizes.bounds.value()))


def _same_key(found: Optional[Key], want: Key) -> Bool:
    """Whether `found` is `Some(want)`."""
    return Bool(found) and found.value() == want


# Asserts that a job sending a history key and a `size-class` label has the label's class as its
# target class, the class a job naming only that label is of; and that it has none when it sends
# no history key (the label is its class), when it names no label, when its history key is the
# label's text (one class), or when its label names its kind's class. Catches the target read
# from the history key or the kind, or a label that is already the job's class or its kind,
# which would teach one run to one class twice.
def test_a_job_s_target_class_is_its_size_class_label_beside_its_history_key() raises:
    var by_label = _key_of(of_class(String(TARGET), needs(0, 0)))
    assert_true(_same_key(_target_of(_spec("test_run_sql_q6")), by_label))
    assert_false(Bool(_target_of(of_class(String(TARGET), needs(0, 0)))))
    var keyed = of_class(String(TARGET), needs(0, 0))
    keyed.labels = Labels()
    keyed.history_key = Optional[HistoryKey](
        HistoryKey.parse(_action("test_run_sql_q6"))
    )
    assert_false(Bool(_target_of(keyed^)))
    var same = of_class(String(TARGET), needs(0, 0))
    same.history_key = Optional[HistoryKey](HistoryKey.parse(String(TARGET)))
    assert_false(Bool(_target_of(same^)))
    var kind_named = spec_of_action(
        _action("test_run_sql_q6"), String(KIND), String(KIND)
    )
    assert_false(Bool(_target_of(kind_named^)))


def _teach_peak(
    mut tables: Tables,
    mut sizes: JobSizes,
    id: String,
    var spec: JobSpec,
    peak: UInt64,
    wide: Booked,
) raises:
    """Teaches `sizes` the run `id` of `spec` that peaked at `peak` bytes over ten seconds."""
    var end = exited(0, peak, _secs(10))
    var job = ran(tables, id, Optional[String](), spec^, wide, end^)
    assert_true(observe(sizes, job, wide), id)


# Asserts that every run of an action teaches its target class its peak, and that a job of a
# key with no sample of its own is charged its target class's mean ahead of its kind's: two
# sibling compiles of `sdk_exec` peaked at 15 GiB and a compile of another target of the kind at
# 1 GiB, so the kind's mean is about 10.3 GiB, and a compile of `sdk_exec` that never ran is
# charged the target's 15 GiB. Once one of its own peaked at 3 GiB it is charged its own 3 GiB,
# and the kind has learned all four runs (8.5 GiB). Catches the target class not taught, read
# after the kind, or read ahead of the job's own class.
def test_every_run_teaches_its_target_class_whose_mean_comes_before_the_kind_s() raises:
    var tables = Tables()
    var sizes = JobSizes.new()
    set_bounds(sizes, Optional[Bounds](Bounds(4 * GIB, 64 * GIB, 32_000)))
    var wide = booked(2_000, 32 * GIB)
    _teach_peak(tables, sizes, "cte", _spec("test_run_sql_cte"), 15 * GIB, wide)
    _teach_peak(tables, sizes, "window", _spec("test_run_sql_window"), 15 * GIB, wide)
    var other = spec_of_action(
        String(JSON_ACTION), "json.mojo-compile.build", String(KIND)
    )
    _teach_peak(tables, sizes, "json", other^, GIB, wide)
    var first_job = queued_spec(tables, "q6-first", _spec("test_run_sql_q6"))
    var first = _mean_memory_of(sizes, mean_keys_of(first_job), Day(0))
    assert_true(first == Optional[UInt64](15 * GIB))
    var own = ran(
        tables,
        "q6",
        Optional[String](),
        _spec("test_run_sql_q6"),
        wide,
        exited(0, 3 * GIB, _secs(10)),
    )
    assert_true(observe(sizes, own, wide))
    var second_job = queued_spec(tables, "q6-second", _spec("test_run_sql_q6"))
    var second = _mean_memory_of(sizes, mean_keys_of(second_job), Day(0))
    assert_true(second == Optional[UInt64](3 * GIB))
    var kind = _key_of(of_class(String(KIND), needs(0, 0)))
    var kind_mean = class_mean_memory_of(sizes, kind, Day(0))
    assert_true(kind_mean == Optional[UInt64]((15 + 15 + 1 + 3) * GIB // 4))


def _concat(a: List[UInt32], b: List[UInt32]) -> List[UInt32]:
    var out = List[UInt32]()
    for i in range(len(a)):
        out.append(a[i])
    for i in range(len(b)):
        out.append(b[i])
    return out^


def _rep32(value: UInt32, n: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(n):
        out.append(value)
    return out^


# Asserts that a restarted server charges a new action by its target class's memory runs as the
# last server learned them: a sibling compile of `sdk_exec` with a whole memory series, taught to
# one server, gives the next server's target class a kept run, and the new key none. Catches the
# target class's profile learned and never written, which would charge every new action its kind's
# mean again after each restart.
def test_a_restarted_server_keeps_the_target_class_s_memory_runs() raises:
    var tables = Tables()
    var first = placer_in(Curves.On)
    assert_false(Bool(load_sizes(tables.jobs, first)))
    var teaching = begin_teaching(tables.jobs, first, at(NOW_MS), BRIDGE_PAGES)
    _ = teach(first, teaching^, at(NOW_MS))
    var points = _concat(_rep32(2_048, 8), _rep32(15_360, 67))
    var run = memory_run_of(tables, "cte", _spec("test_run_sql_cte"), 8, points)
    assert_true(observe(first, run, run_booking()))
    _ = sizes_pass(tables, first, at(NOW_MS))
    var second = placer_in(Curves.On)
    assert_true(Bool(load_sizes(tables.jobs, second)))
    var target = _target_of(_spec("test_run_sql_q6")).value().copy()
    var now = at(NOW_MS)
    var curve = memory_charge_of(second, target, 4 * GIB, now)
    assert_true(Bool(curve))
    var charge = curve.value().mean_charge(0, Optional[UInt64]())
    assert_true(Bool(charge))
    assert_equal(charge.value()[0], 2_048 * MIB)
    var own = _key_of(_spec("test_run_sql_q6"))
    assert_false(Bool(memory_charge_of(second, own, 4 * GIB, now)))


# The bounds of the tests that teach actions: hosts of 64 GiB and 32 cores, 4 GiB booked cold.
def _farm_bounds() -> Bounds:
    return Bounds(4 * GIB, 64 * GIB, 32_000)


# A history under `_farm_bounds` that keeps the profiles `curves` names and teaches no kind.
def _sizes_under(curves: Curves) -> JobSizes:
    var sizes = JobSizes.new().with_curves(curves).with_kind_curves(KindCurves.Off)
    set_bounds(sizes, Optional[Bounds](_farm_bounds()))
    return sizes^


# A successful run `id` of `spec` of `secs` seconds that records both series: a CPU series of
# `cpu` sixteenths of a core at every point (two seconds a point) and a memory series of
# `memory` MiB at every second.
def _both_run(
    mut tables: Tables, id: String, var spec: JobSpec, cpu: UInt16, memory: UInt32, secs: Int
) raises -> JobRecord:
    var wall = UInt64(secs)
    var used = UInt64(cpu) * wall * 62_500 * 1000
    var out = output(UInt64(memory) * MIB, used)
    var cpu_points = List[UInt16]()
    for _ in range(secs // 2):
        cpu_points.append(cpu)
    out.cpu_series = CpuSeries.new(2, cpu_points^, wall * 1_000_000, False)
    out.memory_series = MemorySeries.new(
        1, _rep32(memory, secs), wall * 1_000_000, False
    )
    var usage = out.usage.value().copy()
    usage.cpu_peak = Optional[CpuPeak]()
    out.usage = Optional(usage^)
    return ran_for(
        tables,
        id,
        Optional[String](),
        spec^,
        booked(2_000, 4 * GIB),
        JobEnd.exited(0, out^),
        _secs(wall),
    )


# The kill floor of the class `key` in `sizes`, 0 when the history keeps no sample of it.
def _floor_of(sizes: JobSizes, key: Key) -> UInt64:
    var summary = sizes.summaries.get(key)
    if summary:
        return summary.value().oom_floor()
    return 0


# Asserts that a run ended at its own memory limit raises the kill floor of the job's own class,
# its target class and its kind, and not the client's whole history: a compile of `sdk_exec`
# killed at its 4 GiB booking leaves each of the three floors above 4 GiB, the target's the
# same as the job's, while the client's has no sample and no floor, and a sibling action's
# class (never run) has none. Catches a memory kill taught to the client's whole history, which
# would book every class of the client at the size one target outgrew, and a target class that
# a kill never reaches.
def test_a_memory_kill_raises_the_target_class_s_floor_and_not_the_client_s() raises:
    var tables = Tables()
    var sizes = _sizes_under(Curves.Off)
    var end = JobEnd.memory(Optional[Int32](), output(4 * GIB, _secs(5)))
    var booking = booked(2_000, 4 * GIB)
    var job = ran(
        tables, "kill", Optional[String](), _spec("test_run_sql_q6"), booking, end^
    )
    assert_true(observe(sizes, job, booking), "the kill teaches")
    var target = _target_of(_spec("test_run_sql_q6")).value().copy()
    var own = _key_of(_spec("test_run_sql_q6"))
    var kind = _key_of(of_class(String(KIND), needs(0, 0)))
    var client = client_key_of(job)
    assert_true(_floor_of(sizes, target) > 4 * GIB, "the target's floor")
    assert_equal(_floor_of(sizes, target), _floor_of(sizes, own), "as the job's own")
    assert_equal(_floor_of(sizes, kind), _floor_of(sizes, own), "as its kind's")
    assert_equal(_floor_of(sizes, client), 0, "the client's whole history")
    assert_false(Bool(sizes.summaries.get(client)), "no client sample")
    assert_equal(
        _floor_of(sizes, _key_of(_spec("test_run_sql_cte"))), 0, "a sibling"
    )


# Asserts that a run its host's memory ended is scored in its target class's check 3 as well as
# its own: after a compile of `sdk_exec` held 6 GiB when it was charged 4 GiB, the memory basis
# of its target class and of its own class says a run held more than it was charged (`HeldOut`),
# where both had no profile before; a sibling action's class and the client have none. Catches
# a node-pressure kill scored in the job's own class alone, which leaves the target class
# charging by its rows after a run of its siblings outgrew them.
def test_a_node_pressure_kill_is_scored_in_the_target_class_s_check_too() raises:
    var tables = Tables()
    var sizes = _sizes_under(Curves.On)
    var target = _target_of(_spec("test_run_sql_q6")).value().copy()
    var own = _key_of(_spec("test_run_sql_q6"))
    var now = at(NOW_MS)
    assert_true(
        memory_basis(sizes, target, 4 * GIB, now) == MemoryBasis.NoProfile(), "before"
    )
    var booking = booked(2_000, 4 * GIB)
    var end = exited(0, 6 * GIB, _secs(10))
    var job = ran(
        tables, "kill", Optional[String](), _spec("test_run_sql_q6"), booking, end^
    )
    var result = job.result.value().copy()
    result.reason = ResultReason.HostMemory
    result.exit_code = Optional[Int32](137)
    job.result = Optional(result^)
    assert_true(observe(sizes, job, booking), "the kill teaches")
    assert_true(
        memory_basis(sizes, target, 4 * GIB, now) == MemoryBasis.HeldOut(), "its target"
    )
    assert_true(
        memory_basis(sizes, own, 4 * GIB, now) == MemoryBasis.HeldOut(), "its own class"
    )
    var sibling = _key_of(_spec("test_run_sql_cte"))
    assert_true(
        memory_basis(sizes, sibling, 4 * GIB, now) == MemoryBasis.NoProfile(), "a sibling"
    )
    var client = client_key_of(job)
    assert_true(
        memory_basis(sizes, client, 4 * GIB, now) == MemoryBasis.NoProfile(),
        "the client",
    )


# Asserts that a target class with a profile and no kept memory run charges nothing by rows and
# gives a new key its mean peak: runs of three actions that peaked at 3 GiB and 5 GiB (two
# compiles of `sdk_exec`) and 1 GiB (one of another target) and recorded no memory series leave
# seven classes with a profile (three action keys, two targets and their two target kind classes)
# and none with a memory run;
# the `sdk_exec` target has no memory charge and an unscored memory basis, and a compile of
# `sdk_exec` that never ran has the target's mean peak of 4 GiB as its flat figure, not the
# 3 GiB mean of the whole client. Catches a target class that is read as a source of rows
# when it kept no run, and a flat figure read from the client's history ahead of the target's.
def test_a_target_class_with_no_memory_run_gives_a_new_key_its_mean_peak() raises:
    var tables = Tables()
    var sizes = _sizes_under(Curves.On)
    var wide = booked(2_000, 32 * GIB)
    _teach_peak(tables, sizes, "cte", _spec("test_run_sql_cte"), 3 * GIB, wide)
    _teach_peak(tables, sizes, "window", _spec("test_run_sql_window"), 5 * GIB, wide)
    var json = spec_of_action(
        String(JSON_ACTION), "json.mojo-compile.build", String(KIND)
    )
    _teach_peak(tables, sizes, "json", json^, GIB, wide)
    var counts = memory_curve_counts(sizes)
    assert_equal(counts[0], 0, "profiles, none with a memory run")
    assert_equal(counts[1], 7, "profiles, none with a memory run")
    var target = _target_of(_spec("test_run_sql_q6")).value().copy()
    var now = at(NOW_MS)
    assert_false(Bool(memory_charge_of(sizes, target, 4 * GIB, now)))
    var basis = memory_basis(sizes, target, 4 * GIB, now)
    assert_true(basis == MemoryBasis.Unscored(), "a profile, no curve")
    var job = queued_spec(tables, "q6-new", _spec("test_run_sql_q6"))
    var keys = mean_keys_of(job)
    assert_true(_same_key(keys.target, target))
    assert_true(_mean_memory_of(sizes, keys, Day(0)) == Optional[UInt64](4 * GIB))
    var client = client_key_of(job)
    assert_true(
        class_mean_memory_of(sizes, client, Day(0)) == Optional[UInt64](3 * GIB)
    )


# Asserts that the counts of classes with and without a kept run count a target class as a class
# of its own: one run each of two compiles of `sdk_exec` that record both series and one run of
# a compile of another target that records a memory series alone leave seven classes with a
# profile (three action keys, the `sdk_exec` target and the other target, and each target's
# target kind class; the kind is not taught and the client's whole history keeps none). The
# memory counts are 7 with a kept run and none without; the CPU counts are 4 with and 3 without,
# the other target's two classes and its action key having kept no CPU run. Catches a target
# class or a target kind class left out of either count.
def test_the_curve_counts_include_the_target_class_as_a_class_of_its_own() raises:
    var tables = Tables()
    var sizes = _sizes_under(Curves.On)
    var ids: List[String] = ["cte", "window"]
    var tests: List[String] = ["test_run_sql_cte", "test_run_sql_window"]
    for i in range(2):
        var job = _both_run(tables, ids[i], _spec(tests[i]), 16, 1_024, 20)
        assert_true(observe(sizes, job, booked(2_000, 4 * GIB)), ids[i])
    var json = spec_of_action(
        String(JSON_ACTION), "json.mojo-compile.build", String(KIND)
    )
    var run = memory_run_of(tables, "json", json^, 1, _rep32(1_024, 20))
    assert_true(observe(sizes, run, booked(2_000, 4 * GIB)), "json")
    var memory = memory_curve_counts(sizes)
    assert_equal(memory[0], 7, "memory runs")
    assert_equal(memory[1], 0, "memory runs")
    var cpu = curve_counts(sizes)
    assert_equal(cpu[0], 4, "CPU runs")
    assert_equal(cpu[1], 3, "CPU runs")


def main() raises:
    test_a_job_s_target_class_is_its_size_class_label_beside_its_history_key()
    test_every_run_teaches_its_target_class_whose_mean_comes_before_the_kind_s()
    test_a_restarted_server_keeps_the_target_class_s_memory_runs()
    test_a_memory_kill_raises_the_target_class_s_floor_and_not_the_client_s()
    test_a_node_pressure_kill_is_scored_in_the_target_class_s_check_too()
    test_a_target_class_with_no_memory_run_gives_a_new_key_its_mean_peak()
    test_the_curve_counts_include_the_target_class_as_a_class_of_its_own()
    print("test_sizes_target: PASS")
