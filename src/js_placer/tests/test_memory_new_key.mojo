# =============================================================================
# test_memory_new_key.mojo: a job of an action key with no history of its own,
# under `--placement-curves on`: it is charged by the history nearest to it that
# has runs, its target class (whose runs are its sibling actions'), then its
# kind's runs that reached its age.
#
# The port of crates/js-sched-placer/src/memory_new_key_tests.rs: the tests
# twenty_test_compiles_hold_more_than_the_host_books_and_its_swap,
# a_compile_of_a_new_key_is_charged_what_its_sibling_actions_held,
# compiles_of_new_keys_do_not_fill_the_host_past_its_room,
# a_job_refused_by_its_target_s_curve_is_refused_where_the_curve_grows,
# a_key_with_a_run_of_its_own_is_charged_its_own_row and
# a_key_of_a_target_that_never_ran_is_charged_its_kind_s_curve.
#
# The rig is the farm's case: a host that books 219,119 MiB and whose reading
# shows 16,445 MiB beyond its jobs; compiles of one target, `sdk_exec`, whose
# coverage test compiles hold 2,048 MiB for their first 64 s and 15,360 MiB from
# then to their end at 600 s; and the kind's last 32 runs, four of those and 28
# library compiles of another target, `json`, of 1,536 MiB for 64 s, so the
# kind's mean is 3,264 MiB.
#
# Differences from Rust:
#
#   - The rig is `testing_memory.mojo`'s; a tuple argument is separate arguments.
#   - `Engine::jobs_memory_heard` is `jobs_memory_heard(engine, host, reports, now)`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobId, JobRecord, JobSpec
from js_placer.engine import Engine
from js_placer.engine_memory import jobs_memory_heard
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import memory_run_of, queued_spec, run_booking, spec_of_action
from js_placer.testing_memory import (
    BIG,
    MemoryRefusal,
    assert_refusal,
    charge,
    hear,
    memory_refusal_at,
    naming,
    names_of,
    offer_a,
    open_of,
    placed_on,
    running,
    walk,
    world,
)
from js_sched.ordered import OrderedMap
from js_sizing import GIB, MIB, faded

# The farm time of the walks, in milliseconds.
comptime NOW_MS: UInt64 = 5_000_000
# What host `a` books: its schedulable memory, as the farm's hosts booked it.
comptime ROOM: UInt64 = 219_119 * MIB
# What `a`'s reading shows beyond what its jobs hold, in MiB.
comptime RESIDUAL_MIB: UInt64 = 16_445
# The seconds of a point of the runs' memory series.
comptime EVERY: UInt32 = 8
# What a coverage test compile of `sdk_exec` holds from its 64th second to its end, in MiB.
comptime FULL_MIB: UInt64 = 15_360
# The `size-class` label of `sdk_exec`'s compiles: its target and kind.
comptime SDK_EXEC = "sdk-exec.mojo-compile.build"
# The `size-class` label of `json`'s compiles.
comptime JSON = "json.mojo-compile.build"
# The `size-fallback` label of every Mojo compile: its kind.
comptime KIND = "mojo-compile.build.kind"


def _test_compile(test: String) -> String:
    # The history key of `sdk_exec`'s coverage test compile of `test`.
    return "komira//src/sdk_exec:sdk_exec mojo_compile cov/tests/" + test + "/" + test


def _full() -> List[UInt32]:
    # A coverage test compile of `sdk_exec`: 2,048 MiB for 64 s, then `FULL_MIB` to 600 s.
    var out = List[UInt32]()
    for _ in range(8):
        out.append(2_048)
    for _ in range(67):
        out.append(15_360)
    return out^


def _small() -> List[UInt32]:
    # A library compile of `json`: 1,536 MiB for 64 s.
    var out = List[UInt32]()
    for _ in range(8):
        out.append(1_536)
    return out^


def _teach(mut engine: Engine, mut tables: Tables) raises:
    # Teaches the engine's history four coverage test compiles of `sdk_exec`, each of its own key, then 28 library compiles of `json`, each of its own key: the kind's last 32 runs.
    var siblings = List[String]()
    siblings.append("test_run_sql_cte")
    siblings.append("test_run_sql_window")
    siblings.append("test_run_sql_q5")
    siblings.append("test_run_sql_partition_topn")
    for n in range(len(siblings)):
        var spec = spec_of_action(_test_compile(siblings[n]), SDK_EXEC, KIND)
        var job = memory_run_of(tables, "sdk-" + String(n), spec^, EVERY, _full())
        assert_true(observe(engine.sizes, job, run_booking()), job.id.as_str())
    for n in range(28):
        var key = "komira//src/json:json mojo_compile lib" + String(n) + "/json.mojoc"
        var spec = spec_of_action(key, JSON, KIND)
        var job = memory_run_of(tables, "json-" + String(n), spec^, EVERY, _small())
        assert_true(observe(engine.sizes, job, run_booking()), job.id.as_str())


struct _Farm(Movable):
    var engine: Engine
    var tables: Tables

    def __init__(out self) raises:
        # An engine over host `a`, its memory judged by curve, taught `_teach`'s runs.
        var w = world(Curves.On, naming(names_of("a")), names_of("a"), BIG)
        _teach(w.engine, w.tables)
        self.tables = Tables()
        self.engine = w^.split(self.tables)


def _queued(mut tables: Tables, id: String, test: String) raises -> JobRecord:
    # The queued coverage test compile `id` of `sdk_exec`'s `test`, whose key has never run.
    return queued_spec(tables, id, spec_of_action(_test_compile(test), SDK_EXEC, KIND))


def _two(n: Int) -> String:
    return String("0") + String(n) if n < 10 else String(n)


def _queue_many(mut tables: Tables, count: Int) raises -> List[JobRecord]:
    var out = List[JobRecord]()
    for n in range(count):
        out.append(_queued(tables, "cov-" + _two(n), "test_run_sql_t" + _two(n)))
    return out^


def _faded_to(correction: Int64, ms: UInt64) -> UInt64:
    # `correction` faded to `ms` ahead, as the sum fades it, in bytes.
    return UInt64(faded(correction, ms))


def _charged_alone(
    mut farm: _Farm, var spec: JobSpec, offsets_ms: List[UInt64]
) raises -> List[UInt64]:
    # What a compile of `spec`'s key, 310 s old and reporting nothing, alone on `a`, is charged at each of `offsets_ms` ahead by the walk at `NOW_MS`.
    var model = queued_spec(farm.tables, "alone-model", spec^)
    var booked = running(
        farm.engine, "a", "alone-on-a", Optional[JobRecord](model^), 4 * GIB, Optional[UInt64](310_000)
    )
    hear(farm.engine, "a", 1, RESIDUAL_MIB * MIB, NOW_MS - 1_000)
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    var on = List[Tuple[String, Booked]]()
    on.append(Tuple[String, Booked](String("a"), booked^))
    _ = walk(farm.engine, List[JobRecord](), open, on, NOW_MS)
    var held = charge(farm.engine, "a").value().copy()
    var job = JobId.parse("alone-on-a")
    var out = List[UInt64]()
    for ms in offsets_ms:
        out.append(held.job_at(job, ms).value())
    return out^


def _ms(*values: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for v in values:
        out.append(UInt64(v))
    return out^


# Asserts the rig: fourteen of `sdk_exec`'s coverage test compiles hold 215,040 MiB at their
# fullest (from their 64th second on, when the host's reading has faded out of the sum), within
# the 219,119 MiB `a` books, and fifteen hold 230,400 MiB, past it; twenty hold 307,200 MiB, past
# it by more than a 64 GiB swap file. Catches a rig whose numbers are not the ones the tests here
# reason from.
def test_twenty_test_compiles_hold_more_than_the_host_books_and_its_swap() raises:
    assert_equal(14 * FULL_MIB, UInt64(215_040))
    assert_true(14 * FULL_MIB * MIB <= ROOM)
    assert_equal(15 * FULL_MIB, UInt64(230_400))
    assert_true(15 * FULL_MIB * MIB > ROOM)
    assert_equal(20 * FULL_MIB, UInt64(307_200))
    assert_true(20 * FULL_MIB * MIB > ROOM + 64 * GIB)


# Asserts a running compile of a key that has never run, 310 s old and holding 15,888 MiB (the
# farm's `test_run_sql_q6`), is charged what its sibling actions held at its age and after: its
# report, 15,888 MiB, now, as every sibling run still runs at its age, and the siblings' 15,360 MiB
# for the 290 s they run on (to 600 s), plus the 528 MiB beyond them faded; and nothing at the 290th
# second, past their end. Catches the kind's mean of 3,264 MiB charged for 62 s, which the farm
# logged as `charge=3112MiB held=15888MiB by=flat`.
def test_a_compile_of_a_new_key_is_charged_what_its_sibling_actions_held() raises:
    var farm = _Farm()
    var model = _queued(farm.tables, "q6-model", "test_run_sql_q6")
    var booked = running(
        farm.engine, "a", "q6-on-a", Optional[JobRecord](model^), 4 * GIB, Optional[UInt64](310_000)
    )
    var report = 15_888 * MIB
    hear(farm.engine, "a", 1, report + RESIDUAL_MIB * MIB, NOW_MS - 1_000)
    var reports = OrderedMap[String, UInt64]()
    reports.insert(String("q6-on-a"), report)
    jobs_memory_heard(farm.engine, host("a"), reports, at(NOW_MS - 1_000))
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    var on = List[Tuple[String, Booked]]()
    on.append(Tuple[String, Booked](String("a"), booked^))
    _ = walk(farm.engine, List[JobRecord](), open, on, NOW_MS)
    var held = charge(farm.engine, "a").value().copy()
    var job = JobId.parse("q6-on-a")
    var beyond = Int64(report - FULL_MIB * MIB)
    assert_equal(held.job_at(job, 0).value(), report)
    assert_equal(held.job_at(job, 10_000).value(), FULL_MIB * MIB + _faded_to(beyond, 10_000))
    assert_equal(held.job_at(job, 62_000).value(), FULL_MIB * MIB)
    assert_equal(held.job_at(job, 289_999).value(), FULL_MIB * MIB)
    assert_equal(held.job_at(job, 290_000).value(), UInt64(0))


# Asserts a host is not filled by compiles of keys that have never run: twenty of `sdk_exec`'s
# coverage test compiles, each of its own new key, queued for an empty host that shows only its
# residual, and the walk places fourteen, which hold 215,040 MiB at their fullest. Catches each
# tested and charged at the kind's mean, 3,264 MiB, which places all twenty: they grow to
# 307,200 MiB, past the host and its swap.
def test_compiles_of_new_keys_do_not_fill_the_host_past_its_room() raises:
    var farm = _Farm()
    hear(farm.engine, "a", 1, RESIDUAL_MIB * MIB, NOW_MS - 1_000)
    var queued = _queue_many(farm.tables, 20)
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    var decided = walk(farm.engine, queued, open, List[Tuple[String, Booked]](), NOW_MS)
    var placed = placed_on(decided)
    assert_equal(len(placed), 14)
    for n in range(14):
        assert_equal(placed[n], "cov-" + _two(n) + "@a")


# Asserts a job the walk refuses is refused by its target class's curve at the point it grows at:
# of fifteen coverage test compiles of new keys queued for an empty host that shows only its
# residual, fourteen are placed and the fifteenth refused as `memory-curve` at offset 64 000 ms,
# where the compiles grow to 15,360 MiB (14 x 15,360 MiB counted, 15,360 MiB new, the room the
# limit), with the host's reading faded out of the sum there (no correction). Catches a job tested
# by its kind's mean rather than its target's curve, and a refusal at the first point, where the
# fifteen's 2,048 MiB each fit.
def test_a_job_refused_by_its_target_s_curve_is_refused_where_the_curve_grows() raises:
    var farm = _Farm()
    hear(farm.engine, "a", 1, RESIDUAL_MIB * MIB, NOW_MS - 1_000)
    var queued = _queue_many(farm.tables, 15)
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    var decided = walk(farm.engine, queued, open, List[Tuple[String, Booked]](), NOW_MS)
    assert_equal(len(placed_on(decided)), 14)
    var refused = memory_refusal_at(farm.engine, "a")
    assert_refusal(
        refused,
        Optional[MemoryRefusal](
            MemoryRefusal(String("cov-14"), 14 * FULL_MIB * MIB, FULL_MIB * MIB, ROOM, 64_000, 0)
        ),
    )


# Asserts a key with a kept run of its own is charged its own row, not its target class's, and
# nothing past it: a coverage test compile of `sdk_exec` 310 s old, whose own run held 4,096 MiB
# for 400 s, is charged 4,096 MiB for its next 90 s, where its sibling actions held 15,360 MiB,
# and 0 from there, its siblings' 15,360 MiB not following. Catches the target class read ahead of
# the job's own class, and the target's long compiles charged past the job's own run.
def test_a_key_with_a_run_of_its_own_is_charged_its_own_row() raises:
    var farm = _Farm()
    var spec = spec_of_action(_test_compile("test_run_sql_q6"), SDK_EXEC, KIND)
    var points = List[UInt32]()
    for _ in range(50):
        points.append(4_096)
    var own = memory_run_of(farm.tables, "q6-once", spec.copy(), EVERY, points)
    assert_true(observe(farm.engine.sizes, own, run_booking()))
    var jobs = _charged_alone(farm, spec^, _ms(0, 89_999, 90_000))
    assert_equal(len(jobs), 3)
    assert_equal(jobs[0], 4_096 * MIB)
    assert_equal(jobs[1], 4_096 * MIB)
    assert_equal(jobs[2], UInt64(0))


# Asserts a key whose target class has kept no run either is charged its kind's curve at its age:
# a compile of a target that has never run, 310 s old, is charged what the kind's four runs that
# reached its age held, 15,360 MiB (the kind's 28 shorter runs ended at 64 s and are left out),
# to their end at 600 s: at 0, 61,999 ms, 62,000 ms and 289,999 ms ahead, and nothing from
# 290,000 ms. Catches a target class with no run taken as a curve of nothing, the kind's mean of
# 3,264 MiB charged for 62 s instead of its curve (which counted a job holding 15,360 MiB as 0
# after 62 s), and the kind's curve lost on the way.
def test_a_key_of_a_target_that_never_ran_is_charged_its_kind_s_curve() raises:
    var farm = _Farm()
    var key = "komira//src/fresh:fresh mojo_compile cov/tests/t/t"
    var spec = spec_of_action(key, "fresh.mojo-compile.build", KIND)
    var jobs = _charged_alone(farm, spec^, _ms(0, 61_999, 62_000, 289_999, 290_000))
    assert_equal(len(jobs), 5)
    for n in range(4):
        assert_equal(jobs[n], FULL_MIB * MIB)
    assert_equal(jobs[4], UInt64(0))


def main() raises:
    test_twenty_test_compiles_hold_more_than_the_host_books_and_its_swap()
    test_a_compile_of_a_new_key_is_charged_what_its_sibling_actions_held()
    test_compiles_of_new_keys_do_not_fill_the_host_past_its_room()
    test_a_job_refused_by_its_target_s_curve_is_refused_where_the_curve_grows()
    test_a_key_with_a_run_of_its_own_is_charged_its_own_row()
    test_a_key_of_a_target_that_never_ran_is_charged_its_kind_s_curve()
    print("test_memory_new_key: PASS")
