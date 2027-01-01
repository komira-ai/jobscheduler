# =============================================================================
# test_memory_sum_young.mojo: the memory sum of a young class: nine short small
# runs and one long large one, as the black-box placer test teaches its young
# class.
#
# The port of the last three tests of crates/js-sched-placer/src/memory_sum_tests.rs:
# a_young_job_of_short_small_and_long_large_runs_is_booked_the_long_run_from_its_first_second,
# a_host_running_five_young_jobs_that_end_in_a_second_refuses_a_sixth and
# a_young_job_is_placed_where_the_long_runs_fit_exactly_and_refused_a_mib_short, with the
# helpers `teach_young` and `young_beside`.
#
# Differences from Rust:
#
#   - The rig is js_placer.testing_memory_sum (`sum_world`, `live_on`, `hear_used`,
#     `walk_ab`, `place_on_a`); `young_beside` answers the engine and the placements as a
#     `Beside`.
# =============================================================================

from std.testing import assert_equal

from js_jobs import JobRecord
from js_placer.engine import Engine
from js_placer.engine_memory import queued_memory
from js_placer.engine_predict import take_refused
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import queued_of
from js_placer.testing_memory import assert_list, held_mib, ms_list
from js_placer.testing_memory_sum import (
    NOW_MS,
    hear_used,
    live_on,
    mib,
    mibs,
    place_on_a,
    sum_world,
    teach_all,
    walk_ab,
)
from js_sched import RefusalKind
from js_sizing import GIB, MIB


def _teach_young(mut engine: Engine, tables: Tables) raises:
    # Teaches the class `young`: nine runs of 2 s at 1 GiB and one of 40 s at 46.5 GiB (47,616
    # MiB), a second a point.
    var series = List[List[UInt32]]()
    for _ in range(9):
        series.append(held_mib(2, 1_024))
    series.append(held_mib(40, 47_616))
    teach_all(engine, tables, "young", series)


struct _Beside(Movable):
    var engine: Engine
    var placed: List[String]

    def __init__(out self, var engine: Engine, var placed: List[String]):
        self.engine = engine^
        self.placed = placed^


def _young_beside(running: Int, limit: UInt64) raises -> _Beside:
    # `running` jobs of `young` 39 s old live on `a`, which a reading shows holding their 46.5
    # GiB each, and a queued job of `young`, walked over `a` held to `limit`: the placements.
    var w = sum_world(Curves.On)
    _teach_young(w.engine, w.tables)
    var model = queued_of(w.tables, "young-model", "young")
    for n in range(running):
        var name = "young-old-" + String(n)
        _ = live_on(w.engine, "a", name, Optional[JobRecord](model.copy()), 8 * GIB, 39_000)
    hear_used(w.engine, "a", UInt64(running) * mib(47_616), NOW_MS - 1_000)
    var queued = List[JobRecord]()
    queued.append(queued_of(w.tables, "young-new", "young"))
    var placed = place_on_a(w.engine, queued, limit)
    var spare = Tables()
    var engine = w^.split(spare)
    return _Beside(engine^, placed^)


# Asserts a queued job of a class of nine short small runs and one long large one (the
# black-box placer test's young class) is booked the long run's 47,616 MiB from its first
# second to its 40th, and nothing after: the long run is the only run that reaches its later
# seconds. Catches the mean of the ten runs at its first two seconds (5,683.2 MiB), the term
# that let a host hold six such jobs.
def test_a_young_job_of_short_small_and_long_large_runs_is_booked_the_long_run_from_its_first_second() raises:
    var w = sum_world(Curves.On)
    _teach_young(w.engine, w.tables)
    hear_used(w.engine, "a", GIB, NOW_MS - 1_000)
    hear_used(w.engine, "b", GIB, NOW_MS - 1_000)
    walk_ab(w.engine, List[JobRecord]())
    var queued = queued_of(w.tables, "young-new", "young")
    var booked = queued_memory(w.engine, queued, 8 * GIB, at(NOW_MS))
    var got = List[UInt64]()
    for ms in ms_list(0, 999, 1_000, 1_999, 2_000, 39_999, 40_000):
        got.append(booked.value_at(ms))
    assert_list(got, mibs(47_616, 47_616, 47_616, 47_616, 47_616, 47_616, 0))
    assert_equal(booked.end_ms(), UInt64(40_000))


# Asserts a host of 256 GiB running five young jobs whose long runs end in 1 s refuses a
# sixth as `memory-curve` at its first second, with the five jobs' 232.5 GiB counted and its
# 46.5 GiB new: six would hold 279 GiB until the five end. Catches the young job booked the
# ten runs' mean at its first two seconds, which fits beside the five (238 GiB) and places it.
def test_a_host_running_five_young_jobs_that_end_in_a_second_refuses_a_sixth() raises:
    var beside = _young_beside(5, 256 * GIB)
    assert_equal(len(beside.placed), 0)
    var refused = take_refused(beside.engine)
    var latest = refused.latest(host("a"), RefusalKind.MemoryCurve).value().copy()
    assert_equal(String(latest.job.as_str()), "young-new")
    assert_equal(latest.refusal.counted, 5 * mib(47_616))
    assert_equal(latest.refusal.new, mib(47_616))
    assert_equal(latest.refusal.limit, 256 * GIB)


# Asserts a young job is placed beside four on a host held to five long runs exactly (5 x
# 47,616 MiB) and refused on one held to a MiB less: its booking is the long run's figure,
# with nothing added and nothing taken off. Catches a margin on the booking (refused at the
# exact limit) and a booking below the long run (placed a MiB under it).
def test_a_young_job_is_placed_where_the_long_runs_fit_exactly_and_refused_a_mib_short() raises:
    var fits = _young_beside(4, 5 * mib(47_616))
    assert_equal(len(fits.placed), 1)
    assert_equal(fits.placed[0], "young-new@a")
    var short = _young_beside(4, 5 * mib(47_616) - MIB)
    assert_equal(len(short.placed), 0)


def main() raises:
    test_a_young_job_of_short_small_and_long_large_runs_is_booked_the_long_run_from_its_first_second()
    test_a_host_running_five_young_jobs_that_end_in_a_second_refuses_a_sixth()
    test_a_young_job_is_placed_where_the_long_runs_fit_exactly_and_refused_a_mib_short()
    print("test_memory_sum_young: PASS")
