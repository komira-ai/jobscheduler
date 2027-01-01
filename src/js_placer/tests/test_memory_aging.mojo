# =============================================================================
# test_memory_aging.mojo: what the memory sum a placement was checked against
# becomes as the placed jobs age, through whole passes over the job tables on the
# in-memory store. A job fits if and only if, for every `s >= 0`,
# `sum_n curve_n(t_n + s) + curve_new(s) <= capacity`, each running job `n` at its
# own age `t_n` in its curve and the new job from 0. So once the placer has filled
# a host to what that rule allows, the sum a later pass reads of the same jobs,
# with no new job placed and no reading heard, is never above the sum the placer
# checked.
#
# The port of crates/js-sched-placer/src/memory_aging_tests.rs. The class `mixed`
# keeps runs of one second a point of memory in MiB, which end within a few
# seconds of each other just before the first pass. Host `a`, whose agent reports
# a cap on its jobs and a swap with zswap on, has 20 GiB bookable and no reading
# is ever heard of it, so its sum is its jobs' terms alone. The rule holds for a
# job of a class whose curve reads it at every age it runs. A job read by its own
# class's curve that outlives every run of its class is 0 past their end in the
# sum it was admitted against and its class's flat figure once older; the second
# test shows that rise.
#
# Differences from Rust:
#
#   - `Told` is `_Told`, a shared cell the pass's copy tells its refusals' reasons
#     to; the placer's clock is a copy of the test's `ManualClock` that shares its
#     time.
#   - The jobs the first pass placed are moved to `Running` one by one, as in Rust.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import ManualClock
from js_jobs import Capacity, JobId, JobState
from js_placer.engine import Settings
from js_placer.engine_hosts import host_up
from js_placer.pass_sinks import JobHosts, NoStarts, PassMetrics
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import memory_terms, place_jobs_with
from js_placer.room import OpenHost
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import memory_run_at, queued_of, run_booking
from js_placer.testing_engine import capped_shape
from js_placer.testing_memory import held_mib, joined, naming, names_of
from js_sched.ordered import OrderedMap
from js_sizing import GIB, HALF_LIFE_MS
from js_types import HostId
from js_whole import WholeNodeConfig

comptime NOW_MS: UInt64 = 2 * HALF_LIFE_MS
"""The farm time of the first pass: two half-lives, so that the runs taught just before it weigh about alike and still do a few minutes on."""
comptime LIMIT: UInt64 = 20 * GIB
"""The memory host `a` can book."""


struct _Cell(Movable):
    var refused: List[String]

    def __init__(out self):
        self.refused = List[String]()


struct _Told(PassMetrics, Copyable, Movable):
    # Metrics a pass tells, kept: each refusal's reason.
    var cell: ArcPointer[_Cell]

    def __init__(out self):
        self.cell = ArcPointer[_Cell](_Cell())

    def job_placed(self, waited_ns: UInt64):
        pass

    def store_write_failed(self):
        pass

    def refused(self, host: HostId, reason: String):
        self.cell[].refused.append(reason)

    def refused_memory_curve(self) -> Bool:
        for reason in self.cell[].refused:
            if reason == "memory-curve":
                return True
        return False


struct _Rig(Movable):
    var placer: SchedPlacer[ManualClock]
    var clock: ManualClock
    var tables: Tables

    def __init__(out self) raises:
        # A placer under `--placement-curves on` over host `a` (88 cores, 256 GiB, its jobs capped at that and a swap with zswap behind them), named for memory, and its clock at `NOW_MS`.
        self.clock = ManualClock()
        self.clock.advance_ns(NOW_MS * 1_000_000)
        var settings = Settings()
        settings.curves = Curves.On
        self.placer = SchedPlacer[ManualClock](settings^, self.clock.copy()).with_curve_settings(
            naming(names_of("a"))
        )
        self.tables = Tables()
        self.tables.set_ms(NOW_MS)
        var `guard` = self.placer.engine()
        host_up(`guard`.cell[].engine, host("a"), capped_shape(88_000, 256 * GIB), at(NOW_MS))
        `guard`.release()

    def teach_mixed(mut self, series: List[List[UInt32]]) raises:
        # Teaches the runs of `mixed`, one second a point, the `n`th of `series` ending `len(series) - n` seconds before `NOW_MS` (each made in a store of its own, so that it ends exactly there).
        var count = UInt64(len(series))
        for n in range(len(series)):
            var secs = UInt64(len(series[n]))
            var end_ms = NOW_MS - (count - UInt64(n)) * 1_000
            var own = Tables()
            own.set_ms(end_ms - secs * 1_000)
            var job = memory_run_at(own, "mixed-" + String(n), "mixed", 1, series[n])
            var `guard` = self.placer.engine()
            var taught = observe(`guard`.cell[].engine.sizes, job, run_booking())
            `guard`.release()
            assert_true(taught, String(n))

    def pass_(mut self, told: _Told) raises -> List[JobId]:
        # One pass over the tables at the time both clocks are at, with `a` open and holding `LIMIT` of memory and no reading heard: the jobs it placed.
        var offer = OpenHost()
        offer.capacity = Optional[Capacity](
            Capacity(
                cpu_millis=88_000, memory_bytes=LIMIT, disk_bytes=0, accelerators=0, open_files=Optional[UInt64]()
            )
        )
        var open = OrderedMap[HostId, OpenHost]()
        open.insert(host("a"), offer^)
        var hosts = JobHosts(open^, List[HostId](), List[HostId](), Optional[WholeNodeConfig]())
        return place_jobs_with(self.placer, self.tables.jobs, hosts, NoStarts(), told.copy())

    def peak_of_a(self) raises -> Tuple[UInt64, UInt64]:
        # The largest total of host `a`'s memory sum the last pass read, over every offset ahead, and where it is first reached, in milliseconds.
        var `guard` = self.placer.engine()
        var found = `guard`.cell[].engine.remaining.charges.get(host("a"))
        `guard`.release()
        var peak = found.value().peak()
        return (peak.total, peak.at_ms)

    def charged_now_on_a(self) raises -> UInt64:
        # What host `a`'s memory sum charges its jobs now, as the last pass ended, over every job of it: each term at offset 0, the readings' correction left out.
        var terms = memory_terms(self.placer, host("a")).value().copy()
        var total = UInt64(0)
        for term in terms:
            total += term[1].value_at(0)
        return total

    def run_all(mut self, placed: List[JobId]) raises:
        for id in placed:
            _ = self.tables.jobs.transition(id, JobState.Placed, JobState.Starting)
            _ = self.tables.jobs.transition(id, JobState.Starting, JobState.Running)

    def move_to(mut self, after_ms: UInt64):
        self.tables.set_ms(NOW_MS + after_ms)
        var now = self.clock.now_ns() // 1_000_000
        if NOW_MS + after_ms > now:
            self.clock.advance_ns((NOW_MS + after_ms - now) * 1_000_000)


def _n2(n: Int) -> String:
    return ("0" if n < 10 else "") + String(n)


# Asserts the sum the placer checked a burst of one class against is the most the same jobs are
# later counted at: the first pass places jobs of `mixed` on `a` until one is refused as
# `memory-curve` (the sum with the walk's placements in it then peaks within the limit), the jobs
# placed start at once, and passes 5 s, 30 s, 60 s and 110 s later, which place nothing new and
# hear no reading, read a sum of the same jobs whose peak is never above the one checked. Catches
# a new job charged its class's curve with the short runs counted 0 (2432 MiB for 4 s and
# 2048 MiB to 120 s, so eight are placed) while the same job, once it has outlived the short runs,
# is charged the long run alone (8192 MiB): eight such jobs then count 64 GiB on a host of 20.
def test_a_burst_placed_to_the_limit_is_not_counted_above_the_sum_it_was_checked_against_as_it_ages() raises:
    var rig = _Rig()
    var series = List[List[UInt32]]()
    for _ in range(3):
        series.append(held_mib(4, 512))
    series.append(held_mib(120, 8_192))
    rig.teach_mixed(series)
    var queued = 12
    for n in range(1, queued + 1):
        _ = queued_of(rig.tables, "burst-" + _n2(n), "mixed")
    var told = _Told()
    var placed = rig.pass_(told)
    assert_true(len(placed) > 0)
    assert_true(len(placed) < queued, String(len(placed)))
    assert_true(told.refused_memory_curve())
    var checked = rig.peak_of_a()
    assert_true(checked[0] <= LIMIT, String(checked[0]) + " at " + String(checked[1]) + " ms")
    rig.run_all(placed)
    var over = 0
    var later = String()
    for after_ms in [UInt64(5_000), 30_000, 60_000, 110_000]:
        rig.move_to(after_ms)
        var again = rig.pass_(_Told())
        assert_equal(len(again), 0, String(after_ms) + " ms on")
        var peak = rig.peak_of_a()
        later += String(after_ms) + ":" + String(peak[0]) + "@" + String(peak[1]) + " "
        if peak[0] > checked[0]:
            over += 1
    assert_equal(
        over,
        0,
        String(len(placed))
        + " jobs placed, checked at a peak of "
        + String(checked[0])
        + " bytes ("
        + String(checked[1])
        + " ms ahead) of a "
        + String(LIMIT)
        + " byte limit; later (ms on:peak bytes@ms ahead): "
        + later,
    )


# Asserts what a burst of an action whose runs peak at different offsets is charged once it has
# outlived them, against the sum it was admitted against. `mixed` keeps two runs of 60 s: one
# holds 8 GiB for its first 30 s and 1 GiB after, the other 1 GiB and then 8 GiB. Its curve is the
# mean of the two, 4.5 GiB for 60 s and nothing after; its flat figure is the mean of their peaks,
# 8 GiB. The first pass places four (18 GiB of the 20 GiB limit) and refuses a fifth as
# `memory-curve`. 30 s on, the four are charged no more than the sum checked. 61 s on, past every
# run of their class, each is charged its flat 8 GiB for as long as it runs: 32 GiB, where the
# curves they were admitted with give 0 at that age, and above the limit.
def test_a_burst_whose_runs_peak_apart_is_charged_above_the_sum_it_was_admitted_against_once_past_them() raises:
    var rig = _Rig()
    var early = joined(held_mib(30, 8_192), held_mib(30, 1_024))
    var late = joined(held_mib(30, 1_024), held_mib(30, 8_192))
    var series = List[List[UInt32]]()
    series.append(early^)
    series.append(late^)
    rig.teach_mixed(series)
    for n in range(1, 7):
        _ = queued_of(rig.tables, "apart-" + _n2(n), "mixed")
    var told = _Told()
    var placed = rig.pass_(told)
    assert_equal(len(placed), 4)
    assert_true(told.refused_memory_curve())
    var checked = rig.peak_of_a()[0]
    assert_true(checked <= LIMIT, String(checked))
    rig.run_all(placed)
    var charged = List[UInt64]()
    for after_ms in [UInt64(30_000), 61_000]:
        rig.move_to(after_ms)
        var again = rig.pass_(_Told())
        assert_equal(len(again), 0, String(after_ms) + " ms on")
        charged.append(rig.charged_now_on_a())
    assert_true(charged[0] <= checked, String(charged[0]) + " against " + String(checked))
    assert_equal(charged[1], UInt64(4 * 8) * GIB)
    assert_true(charged[1] > LIMIT)


def main() raises:
    test_a_burst_placed_to_the_limit_is_not_counted_above_the_sum_it_was_checked_against_as_it_ages()
    test_a_burst_whose_runs_peak_apart_is_charged_above_the_sum_it_was_admitted_against_once_past_them()
    print("test_memory_aging: PASS")
