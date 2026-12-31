# =============================================================================
# test_memory_burst.mojo: a burst of build actions whose memory is not yet known,
# under `--placement-curves on`, on a host judged by the memory sum: a running job
# whose class has no memory curve with a point at its age keeps a term for as long
# as it runs, from the nearest history that has one: its class's curve, its target
# class's, its kind's (the class its `size-fallback` label names, under
# `--placement-kind-curves on`, the default), and else its flat figure, for its
# life. No percentile, margin or floor is added.
#
# The port of crates/js-sched-placer/src/memory_burst_tests.rs. The rig is the
# farm's case: Mojo coverage compiles of one library, `so`, each of a history key
# that has never run and of a target class that has kept no run, so the kind is the
# nearest history with a curve. The kind's last 32 runs are eight coverage compiles
# of another library, `big`, whose memory grows over 5 minutes to 20 GiB and holds
# there to their end at 1,024 s, and 24 library compiles of `json` of 1,536 MiB for
# 64 s. So the kind's curve is 20 GiB from a job's 296th second to its 1,024th, and
# its flat figure, the mean of its last 32 peaks, is 6,272 MiB.
#
# Differences from Rust:
#
#   - What a placed job holds at its age is chosen by a `_Holds` mode (`LAGGING`
#     or `FLAT_15`) in place of a function pointer.
#   - A walk's refusal and where it was found are one `MemoryRefusal`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, JobId, JobRecord, JobSpec
from js_placer.engine import Engine

from js_placer.sizes_class import Curves
from js_placer.sizes_kind import KindCurves
from js_placer.sizes_mean import mean_keys_of
from js_placer.sizes_observe_on import observe
from js_placer.sizes_profile_ahead import CurveCache, Resource
from js_placer.sizes_profile_ahead_on import ahead_of
from js_placer.sizes_profile_on import memory_charge_of
from js_placer.testing import Tables, at
from js_placer.testing_curves import memory_run_of, queued_spec, run_booking, spec_of_action
from js_placer.testing_memory import (
    MemoryRefusal,
    assert_list,
    assert_refusal,
    charge,
    hear,
    memory_of,
    memory_refusal_at,
    naming,
    names_of,
    no_jobs,
    offer_a,
    open_of,
    placed_on,
    running,
    walk,
    world,
)
from js_sizing import GIB, MIB

comptime NOW_MS: UInt64 = 5_000_000
"""The farm time `running` dates a job's start by its age at."""
comptime START_MS: UInt64 = 4_000_000
"""The farm time of the first walk of a burst, before `NOW_MS`."""
comptime EVERY_WALK_MS: UInt64 = 2_000
"""The milliseconds between two walks."""
comptime WALKS: UInt64 = 151
"""How many walks a burst runs: five minutes of them."""
comptime BURST = 30
"""How many compiles of `so` the burst queues."""
comptime BIG: UInt64 = 256 * GIB
"""The memory the scheduler's hosts have: enough for every flat booking of the tests."""
comptime ROOM: UInt64 = 228_646_187_008
"""What host `a` books: the schedulable memory of the farm's 213 GiB build host."""
comptime EVERY: UInt32 = 8
"""The seconds of a point of the runs' memory series."""
comptime FULL_MIB: UInt64 = 20_480
"""What a coverage compile of `big` holds at its fullest, in MiB."""
comptime FLAT: UInt64 = 6_272 * MIB
"""The flat figure of a compile of `so`: the mean of the kind's last 32 peaks."""
comptime SO = "so.mojo-compile.cov.build"
"""The `size-class` label of `so`'s coverage compiles."""
comptime BIG_CLASS = "big.mojo-compile.cov.build"
"""The `size-class` label of `big`'s coverage compiles."""
comptime JSON = "json.mojo-compile.build"
"""The `size-class` label of `json`'s library compiles."""
comptime KIND = "mojo-compile.build.kind"
"""The `size-fallback` label of every Mojo compile: its kind."""
comptime SIZED_KIND = "mojo-compile.sized.build.kind"
"""The `size-fallback` label of the burst's sized compiles: a kind of their own."""

comptime LAGGING = 0
"""What a compile of `so` holds in the bursts here: what the kind's long runs held, a minute late."""
comptime FLAT_15 = 1
"""What a compile of `so` holds when its target class has kept 15 GiB from its start to its 1,024th second."""


def _ramp() -> List[UInt32]:
    # A coverage compile of `big`, 8 s a point over 1,024 s: its memory grows by a 38th of `FULL_MIB` a point to its 38th point (its 296th second), then holds there.
    var full = UInt32(FULL_MIB)
    var out = List[UInt32]()
    for k in range(128):
        var step = UInt32(k + 1)
        if step > 38:
            step = 38
        out.append(full * step // 38)
    return out^


def _ramp_to(gib: UInt64) -> List[UInt32]:
    # The memory series of a compile that grows to `gib` GiB as `_ramp` grows to 20 GiB.
    var full = UInt32(gib * 1_024)
    var out = List[UInt32]()
    for k in range(128):
        var step = UInt32(k + 1)
        if step > 38:
            step = 38
        out.append(full * step // 38)
    return out^


def _point_of(points: List[UInt32], age_ms: Int64) -> UInt64:
    # What a series holds at `age_ms`, in bytes (0 before its start and from its end).
    if age_ms < 0:
        return 0
    var point = Int(UInt64(age_ms) // (UInt64(EVERY) * 1_000))
    if point >= len(points):
        return 0
    return UInt64(points[point]) * MIB


def _ramp_at(age_ms: Int64) -> UInt64:
    # What a compile that grows as `_ramp` holds at `age_ms`, in bytes.
    return _point_of(_ramp(), age_ms)


def _ramp_to_at(gib: UInt64, age_ms: Int64) -> UInt64:
    # What a compile that grows to `gib` GiB holds at `age_ms`, in bytes.
    return _point_of(_ramp_to(gib), age_ms)


def _holds(mode: Int, age_ms: Int64) -> UInt64:
    if mode == LAGGING:
        return _ramp_at(age_ms - 60_000)
    if age_ms >= 0 and age_ms < 1_024_000:
        return 15 * GIB
    return 0


def _teach_run(mut engine: Engine, mut tables: Tables, id: String, var spec: JobSpec, points: List[UInt32]) raises:
    # A run of `spec`, recorded as `id`, of the memory series `points`, taught to the engine.
    var job = memory_run_of(tables, id, spec^, EVERY, points)
    assert_true(observe(engine.sizes, job, run_booking()), id)


def _so_key(test: String) -> String:
    # The history key of `so`'s coverage compile of `test`.
    return "komira//src/so:so mojo_compile cov/tests/" + test + "/" + test


def _teach_kind(mut engine: Engine, mut tables: Tables) raises:
    # Teaches the kind its last 32 runs: 24 library compiles of `json`, then eight coverage compiles of `big`, each of a key of its own.
    var flat = List[UInt32]()
    for _ in range(8):
        flat.append(1_536)
    for n in range(24):
        var key = "komira//src/json:json mojo_compile lib" + String(n) + "/json.mojoc"
        _teach_run(engine, tables, "json-" + String(n), spec_of_action(key, JSON, KIND), flat)
    for n in range(8):
        var key = "komira//src/big:big mojo_compile cov/tests/b" + String(n) + "/b" + String(n)
        _teach_run(engine, tables, "big-" + String(n), spec_of_action(key, BIG_CLASS, KIND), _ramp())


def _teach_target(mut engine: Engine, mut tables: Tables, points: List[UInt32]) raises:
    # Teaches `so`'s coverage compiles, its target class, eight runs of `points`, each of a key that no job of the tests' is of.
    for n in range(8):
        var spec = spec_of_action(_so_key("old" + String(n)), SO, KIND)
        _teach_run(engine, tables, "so-old-" + String(n), spec^, points)


struct _Farm(Movable):
    var engine: Engine
    var tables: Tables

    def __init__(out self, kinds: KindCurves) raises:
        # An engine over host `a`, its memory judged by curve, under the kind mode `kinds`, taught the kind's runs.
        var curve = naming(names_of("a"))
        curve.kinds = kinds
        var w = world(Curves.On, curve^, names_of("a"), BIG)
        _teach_kind(w.engine, w.tables)
        self.tables = Tables()
        self.engine = w^.split(self.tables)


def _queued(mut tables: Tables, id: String) raises -> JobRecord:
    # The queued coverage compile `id` of `so`'s `test`, whose key has never run.
    return queued_spec(tables, id, spec_of_action(_so_key(id), SO, KIND))


def _age(now_ms: UInt64, at_ms: UInt64) -> Int64:
    # The age at `now_ms` of a job placed at `at_ms`, in milliseconds: below 0 before it.
    return Int64(now_ms) - Int64(at_ms)


struct _Burst(Movable):
    # What a burst did: each job placed, with the farm time of the walk that placed it.
    var jobs: List[String]
    var times: List[UInt64]

    def __init__(out self):
        self.jobs = List[String]()
        self.times = List[UInt64]()

    def fullest(self, mode: Int) -> UInt64:
        # The most the placed jobs hold together at any second, each holding what `mode` says at its age.
        var last = START_MS + WALKS * EVERY_WALK_MS + 1_100_000
        var most = UInt64(0)
        var now = START_MS
        while now < last:
            var total = UInt64(0)
            for at_ in self.times:
                total += _holds(mode, _age(now, at_))
            if total > most:
                most = total
            now += 1_000
        return most

    def waves(self) -> List[Tuple[UInt64, Int]]:
        # How many jobs each walk that placed any placed, with its farm time.
        var out = List[Tuple[UInt64, Int]]()
        for at_ in self.times:
            if len(out) > 0 and out[len(out) - 1][0] == at_:
                out[len(out) - 1] = (at_, out[len(out) - 1][1] + 1)
            else:
                out.append((at_, 1))
        return out^


def _burst(mut farm: _Farm, mode: Int) raises -> _Burst:
    # Queues `BURST` compiles of `so` and walks them over host `a`, which books `ROOM`, every `EVERY_WALK_MS` for `WALKS` walks from `START_MS`. Each job a walk places runs from then on, and holds what `mode` says at its age; 1 s before each walk the host is read, its reading what the jobs placed hold then. A job of nothing runs on `a` from before the first reading, so every reading counts in full.
    _ = running(farm.engine, "a", "keeper", Optional[JobRecord](), 0, Optional[UInt64](NOW_MS - START_MS + 10_000))
    var queue = List[JobRecord]()
    for n in range(BURST):
        queue.append(_queued(farm.tables, "so-" + String(n)))
    var booked = List[Tuple[String, Booked]]()
    var out = _Burst()
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    for step in range(WALKS):
        var now = START_MS + step * EVERY_WALK_MS
        var read_at = now - 1_000
        var used = UInt64(0)
        for at_ in out.times:
            used += _holds(mode, _age(read_at, at_))
        hear(farm.engine, "a", step + 1, used, read_at)
        var decided = walk(farm.engine, queue, open, booked, now)
        for one in decided:
            var found = -1
            for i in range(len(queue)):
                if queue[i].id == one.job:
                    found = i
            var record = queue.pop(found)
            var on = running(
                farm.engine, "a", String(one.job.as_str()), Optional[JobRecord](record^), memory_of(one.booked), Optional[UInt64](NOW_MS - now)
            )
            booked.append(Tuple[String, Booked](String("a"), on))
            out.jobs.append(String(one.job.as_str()))
            out.times.append(now)
    return out^


def _live_on_a(mut farm: _Farm, count: Int, age_ms: UInt64) raises -> List[Tuple[String, Booked]]:
    # `count` compiles of `so`, `age_ms` old, live on `a` and booking `FLAT`, as jobs that have run that long.
    var out = List[Tuple[String, Booked]]()
    for n in range(count):
        var record = _queued(farm.tables, "old-" + String(n))
        var on = running(farm.engine, "a", "old-" + String(n), Optional[JobRecord](record^), FLAT, Optional[UInt64](age_ms))
        out.append(Tuple[String, Booked](String("a"), on))
    return out^


struct _Beside(Movable):
    var placed: List[String]
    var refused: Optional[MemoryRefusal]
    var farm: _Farm

    def __init__(out self, var placed: List[String], var refused: Optional[MemoryRefusal], var farm: _Farm):
        self.placed = placed^
        self.refused = refused^
        self.farm = farm^


def _beside_outlived(count: Int) raises -> _Beside:
    # Walks one queued compile of `so` over `a`, which books `ROOM` and runs `count` compiles of `so` 1,100 s old (past the kind's every run, which end at 1,024 s): where it is placed and `a`'s refusal of it.
    var farm = _Farm(KindCurves.On)
    var booked = _live_on_a(farm, count, 1_100_000)
    var queued = List[JobRecord]()
    queued.append(_queued(farm.tables, "new"))
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    var decided = walk(farm.engine, queued, open, booked, NOW_MS)
    var refused = memory_refusal_at(farm.engine, "a")
    return _Beside(placed_on(decided), refused^, farm^)


def _walk_empty(mut farm: _Farm, booked: List[Tuple[String, Booked]]) raises:
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    _ = walk(farm.engine, no_jobs(), open, booked, NOW_MS)


def _terms(farm: _Farm, job: String, offsets: List[UInt64]) raises -> List[UInt64]:
    # What `job`'s term on `a` is at each of `offsets` ahead, as the last walk found it.
    var held = charge(farm.engine, "a").value().copy()
    var id = JobId.parse(job)
    var out = List[UInt64]()
    for ms in offsets:
        out.append(held.job_at(id, ms).value())
    return out^


def _list(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for v in values:
        out.append(v)
    return out^


# Asserts the rig: the kind has a memory curve that holds 20 GiB from a job's 296th second to its
# 1,024th; `so`'s compiles have no curve of their own or of their target class's; their flat
# figure, as a walk reads it, is the kind's mean, 6,272 MiB; ten compiles at their fullest hold
# 200 GiB, within the 213 GiB the host books, and eleven 220 GiB, past it. Catches a rig whose
# numbers are not the ones the tests here reason from.
def test_ten_compiles_fit_the_host_at_their_fullest_and_eleven_do_not() raises:
    assert_equal(_ramp()[37], UInt32(20_480))
    assert_equal(_ramp()[36], UInt32(19_941))
    assert_equal(_ramp_at(296_000), FULL_MIB * MIB)
    assert_equal(_ramp_at(1_024_000), UInt64(0))
    assert_true(10 * FULL_MIB * MIB <= ROOM)
    assert_true(11 * FULL_MIB * MIB > ROOM)
    var farm = _Farm(KindCurves.On)
    var probe = _queued(farm.tables, "probe")
    var keys = mean_keys_of(probe)
    var now = at(START_MS)
    # A walk tells the history the hosts' bounds, which it reads a flat figure under.
    _walk_empty(farm, List[Tuple[String, Booked]]())
    var target = keys.target.value().copy()
    var kind = keys.fallback.value().copy()
    assert_true(not Bool(memory_charge_of(farm.engine.sizes, keys.own, FLAT, now)))
    assert_true(not Bool(memory_charge_of(farm.engine.sizes, target, FLAT, now)))
    assert_true(Bool(memory_charge_of(farm.engine.sizes, kind, FLAT, now)))
    var cache = CurveCache()
    var ahead = ahead_of(farm.engine.sizes, keys, Resource.Memory, 0, now, cache)
    assert_true(Bool(ahead))
    assert_equal(ahead.value().flat, FLAT)


# Asserts a burst of 30 compiles of a class with no kept memory run, on a host with room, never
# holds more than the host books at any second: walked every 2 s for five minutes while the
# readings lag the kind's curve by a minute, the host takes ten of them in its first walk, the
# ten fill it at their fullest (200 GiB, from their 296th second to their 1,024th) and no later
# walk adds one. Catches each job charged its flat figure, 6,272 MiB, for 62 s and nothing after,
# which took all 30 in one walk: 600 GiB at their fullest on a host that books 213 GiB.
def test_a_burst_of_a_class_with_no_kept_memory_run_never_overfills_the_host() raises:
    var farm = _Farm(KindCurves.On)
    var burst = _burst(farm, LAGGING)
    var fullest = burst.fullest(LAGGING)
    assert_true(fullest <= ROOM, String(fullest) + " > " + String(ROOM))
    var waves = burst.waves()
    assert_equal(len(waves), 1)
    assert_equal(waves[0][0], START_MS)
    assert_equal(waves[0][1], 10)
    assert_equal(fullest, 10 * FULL_MIB * MIB)


# Asserts a burst of 30 compiles whose target class has a curve (15 GiB for 1,024 s) is placed
# by that curve, as before: the host takes fourteen in its first walk (210 GiB, within the
# 213 GiB it books; fifteen would hold 225 GiB) and no later walk adds one, though the kind's
# curve, 20 GiB at its fullest, would have taken ten. Catches the kind's curve read ahead of the
# target class's.
def test_a_burst_of_a_class_with_a_curve_is_placed_by_it() raises:
    var farm = _Farm(KindCurves.On)
    var flat_15 = List[UInt32]()
    for _ in range(128):
        flat_15.append(15_360)
    _teach_target(farm.engine, farm.tables, flat_15)
    var burst = _burst(farm, FLAT_15)
    var waves = burst.waves()
    assert_equal(len(waves), 1)
    assert_equal(waves[0][0], START_MS)
    assert_equal(waves[0][1], 14)
    assert_true(burst.fullest(FLAT_15) <= ROOM)


# Asserts a running compile that has outlived every run its classes kept (1,100 s old, the kind's
# runs ending at 1,024 s) is charged its flat figure, 6,272 MiB, now, a minute on and an hour on:
# its term lasts as long as it runs. Catches the term that ended 62 s ahead, which left nothing of
# the job in the sum past its next minute.
def test_a_job_that_has_outlived_every_kept_run_keeps_its_flat_figure_while_it_runs() raises:
    var beside = _beside_outlived(1)
    var terms = _terms(beside.farm, "old-0", _list(0, 61_999, 62_000, 3_600_000))
    assert_list(terms, _list(FLAT, FLAT, FLAT, FLAT))


# Asserts a queued compile, whose kind's curve reaches 17,785 MiB at its 256th second, is refused
# beside 32 compiles that have outlived every kept run (32 x 6,272 MiB, 196 GiB, for as long as
# they run): at its 33rd point, with 200,704 MiB counted, 17,785 MiB new and the 213 GiB the host
# books; and that it is placed beside 31 of them, which leave room for its fullest 20 GiB.
# Catches outlived jobs dropped from the sum 62 s ahead, which placed it beside 32 and the 20 GiB
# it then grew to.
def test_a_job_is_refused_where_outlived_jobs_and_its_growth_meet_and_placed_where_they_fit() raises:
    var full = _beside_outlived(32)
    assert_equal(len(full.placed), 0)
    assert_refusal(full.refused, Optional[MemoryRefusal](MemoryRefusal("new", 32 * FLAT, 17_785 * MIB, ROOM, 256_000, 0)))
    var room = _beside_outlived(31)
    assert_equal(len(room.placed), 1)
    assert_equal(room.placed[0], "new@a")
    assert_true(not Bool(room.refused))


# Asserts a running compile that has outlived its target class's runs (4,096 MiB for 128 s) at
# 200 s old is charged its kind's curve at its age: 14,012 MiB now (the kind's 26th point,
# 20,480 x 26 / 38 MiB) and 20 GiB from its 296th second. Catches a job past its target class's
# curve charged its flat figure for 62 s.
def test_a_job_past_its_target_class_curve_is_charged_its_kinds_curve_at_its_age() raises:
    var farm = _Farm(KindCurves.On)
    var points = List[UInt32]()
    for _ in range(16):
        points.append(4_096)
    _teach_target(farm.engine, farm.tables, points)
    var booked = _live_on_a(farm, 1, 200_000)
    _walk_empty(farm, booked)
    var terms = _terms(farm, "old-0", _list(0, 96_000, 823_999, 824_000))
    assert_list(terms, _list(14_012 * MIB, FULL_MIB * MIB, FULL_MIB * MIB, 0))


# Asserts under `--placement-kind-curves shadow` a compile whose classes have no memory curve is
# charged its flat figure, 6,272 MiB, for as long as it runs, and not its kind's curve, which
# that mode only records. Catches the kind's memory curve read in a mode that books nothing by
# a kind.
def test_under_kind_shadow_a_job_with_no_curve_is_charged_its_flat_figure_while_it_runs() raises:
    var farm = _Farm(KindCurves.Shadow)
    var booked = _live_on_a(farm, 1, 200_000)
    _walk_empty(farm, booked)
    var terms = _terms(farm, "old-0", _list(0, 62_000, 3_600_000))
    assert_list(terms, _list(FLAT, FLAT, FLAT))


def _sized_class(gib: UInt64) -> String:
    # The `size-class` label of the coverage compiles of a target whose compiles grow to `gib` GiB.
    return "lib" + String(gib) + ".mojo-compile.cov.build"


def _sized_key(gib: UInt64, test: String) -> String:
    return "komira//src/lib" + String(gib) + ":lib" + String(gib) + " mojo_compile cov/tests/" + test + "/t"


def _size_gib(n: Int) -> UInt64:
    # The size, in GiB, of the burst's `n`th compile, each its class's fullest: one target class each.
    var sizes: List[UInt64] = [15, 20, 30, 50]
    return sizes[n % 4]


def _fullest(placed: List[UInt64], extra: Optional[UInt64]) -> UInt64:
    # The most the sum, second by second over the next 1,100 s, of the jobs placed (each at its age from now, its class's curve) and the three of no history (their flat figure while they run) reaches, with `extra` placed too.
    var most = UInt64(0)
    for s in range(1_100):
        var total = 3 * FLAT
        for gib in placed:
            total += _ramp_to_at(gib, Int64(s) * 1_000)
        if extra:
            total += _ramp_to_at(extra.value(), Int64(s) * 1_000)
        if total > most:
            most = total
    return most


# Asserts a burst of 34 compiles of 15 to 50 GiB each (955 GiB at their fullest together, more
# than four times the host), on the host that books 228,646,187,008 B and runs three compiles
# whose classes have no history left at their age (1,100 s old, each its flat figure,
# 6,272 MiB, for as long as it runs), is admitted only while the sum of every job's curve at its
# own age, time-aligned, stays within the host at every second ahead; and that admission stops
# there: each compile left queued would put that sum past the host at some second. The
# compiles' classes have kept runs: each grows to its size over 296 s and holds it to 1,024 s.
# Catches a running job of no history dropped from the sum 62 s ahead (its 18 GiB taken again
# by the burst) and a burst judged by its first minute alone.
def test_a_burst_of_compiles_of_15_to_50_gib_stops_where_their_sum_passes_the_host() raises:
    var farm = _Farm(KindCurves.On)
    for g in range(4):
        var gib = _size_gib(g)
        for n in range(8):
            var spec = spec_of_action(_sized_key(gib, "old" + String(n)), _sized_class(gib), SIZED_KIND)
            _teach_run(farm.engine, farm.tables, "lib" + String(gib) + "-old-" + String(n), spec^, _ramp_to(gib))
    var booked = _live_on_a(farm, 3, 1_100_000)
    hear(farm.engine, "a", 1, 3 * FLAT, NOW_MS - 1_000)
    var flat_gib = UInt64(0)
    var queue = List[JobRecord]()
    for n in range(34):
        var gib = _size_gib(n)
        flat_gib += gib
        var spec = spec_of_action(_sized_key(gib, "b" + String(n)), _sized_class(gib), SIZED_KIND)
        queue.append(queued_spec(farm.tables, "burst-" + String(n), spec^))
    assert_equal(flat_gib, UInt64(955))
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    var decided = walk(farm.engine, queue, open, booked, NOW_MS)
    var placed = List[UInt64]()
    var taken = List[String]()
    for one in decided:
        var id = String(one.job.as_str())
        taken.append(id)
        placed.append(_size_gib(Int(String(id[byte=6:]))))
    assert_true(len(placed) > 0)
    var within = _fullest(placed, Optional[UInt64]())
    assert_true(within <= ROOM, String(within) + " > " + String(ROOM))
    var left = 0
    for n in range(34):
        var id = "burst-" + String(n)
        var was_placed = False
        for t in taken:
            if t == id:
                was_placed = True
        if was_placed:
            continue
        left += 1
        var gib = _size_gib(n)
        assert_true(
            _fullest(placed, Optional[UInt64](gib)) > ROOM,
            "a " + String(gib) + " GiB compile was left with room for it",
        )
    assert_true(left > 0)


def main() raises:
    test_ten_compiles_fit_the_host_at_their_fullest_and_eleven_do_not()
    test_a_burst_of_a_class_with_no_kept_memory_run_never_overfills_the_host()
    test_a_burst_of_a_class_with_a_curve_is_placed_by_it()
    test_a_job_that_has_outlived_every_kept_run_keeps_its_flat_figure_while_it_runs()
    test_a_job_is_refused_where_outlived_jobs_and_its_growth_meet_and_placed_where_they_fit()
    test_a_job_past_its_target_class_curve_is_charged_its_kinds_curve_at_its_age()
    test_under_kind_shadow_a_job_with_no_curve_is_charged_its_flat_figure_while_it_runs()
    test_a_burst_of_compiles_of_15_to_50_gib_stops_where_their_sum_passes_the_host()
    print("test_memory_burst: PASS")
