# =============================================================================
# test_curve_two_servers.mojo: two ways a curve host could be booked past its CPU
# room, each through the code that books it: two servers placing on one curve
# host at once (an update runs the new server beside the old one), each judging
# the host by its own table, through whole passes over one in-memory store; and a
# job placed and not started under a reading that shows the running jobs above
# their bookings, through the engine's table and walk.
#
# The port of crates/js-sched-placer/src/curve_two_servers_tests.rs: the tests
# two_servers_placing_on_one_curve_host_at_once_never_book_it_past_its_cpu_room,
# a_job_placed_and_not_started_is_never_netted_away_by_the_reading and
# a_reading_below_a_started_job_lowers_the_sum_now_and_it_rises_back_as_the_reading_fades.
#
# Differences from the Rust tests:
#
#   - The sink `Silent` is a `Recorder` of `testing_jobs`, which tells nothing
#     back to a test that does not ask.
#   - The other server of the overlap runs its pass through a second handle of
#     the one store (`JobStore.new` over the same `ArcPointer`), where Rust
#     passes the one `JobStore` to both servers; `Overlap` is a `JobStarts` that
#     holds its handles behind `ArcPointer`s, as a sink is a shared handle in
#     Mojo. A pass that failed inside the hook is kept in `Overlap` and asserted
#     not to have.
#   - The refusal is a `Said`.
#
# Catches a store that holds a curve host to no CPU while each server judges the
# host from its own table, a reading that nets every live job's term from it, one
# that nets a job started inside its window whole, one that nets no job's, a
# reading below the jobs that is dropped, and one that lowers the sum for the
# whole 62 s.
# =============================================================================

from clock import ManualClock
from std.memory import ArcPointer
from js_jobs import Booked, Capacity, ClientName, JobId, JobRecord, JobState, JobStore, NewJob, RandomIds
from js_placer.curves import CurveSettings
from js_placer.engine import Engine
from js_placer.engine_curve import table_of
from js_placer.engine_hosts import heard, host_up
from js_placer.pass_sinks import JobHosts, JobStarts
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs_with
from js_placer.room import OpenHost
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import (
    GIB,
    MIB,
    NOW_MS,
    Said,
    aged,
    assert_said,
    assert_texts,
    booking,
    engine_in,
    figures,
    jobs_of,
    live,
    mode,
    ms_list,
    names_of,
    naming,
    no_class,
    reading,
    said,
    spec_of_class,
    totals,
    walk,
)
from js_placer.testing_curves import GRANULARITY, burst_at, queued_of, run_booking, series_run
from js_placer.testing_engine import capped_shape
from js_placer.testing_jobs import Recorder
from js_placer.testing_store import TestStore
from js_sched.ordered import OrderedMap
from js_types import HostId
from js_types.sched.usage import NodeLoad
from js_whole import WholeNodeConfig
from std.testing import assert_equal, assert_true

comptime STORE_CPU: UInt64 = 96_800
"""The CPU the store offers for the host `a` of the tests (88 cores times the default CPU slack, 96 800 m), which a curve host's commit lifts."""
comptime LIMIT: UInt64 = 88_000
"""The limit of the host `a` of the tests judged by curve: its cores, 88 000 m."""


def _early_runs(mut tables: Tables) raises -> List[JobRecord]:
    # The 24 runs of `early` (a burst of 22 cores from its 20th second, a quarter core otherwise) recorded in `tables`: what a
    # class needs to book its curve.
    var points = burst_at(20, 352, 140)
    var out = List[JobRecord]()
    for n in range(24):
        var id = "early-" + ("0" if n < 10 else "") + String(n)
        out.append(series_run(tables, id, "early", points, UInt32(GRANULARITY)))
    return out^


def _server(runs: List[JobRecord]) raises -> SchedPlacer[ManualClock]:
    # A server's placer under `--placement-curves on` that books the host `a` of 88 cores by curve, its history taught `runs`, at
    # `NOW_MS`.
    var clock = ManualClock()
    clock.advance_ns(NOW_MS * 1_000_000)
    var placer = SchedPlacer[ManualClock](mode(Curves.On), clock.copy()).with_curve_settings(naming(names_of("a")))
    var `guard` = placer.engine()
    host_up(`guard`.cell[].engine, host("a"), capped_shape(88_000, 256 * GIB), at(NOW_MS))
    for run in runs:
        assert_true(observe(`guard`.cell[].engine.sizes, run, run_booking()), String(run.id.as_str()))
    `guard`.release()
    return placer^


def _pass[
    T: JobStarts
](placer: SchedPlacer[ManualClock], mut jobs: JobStore[TestStore, RandomIds], starts: T) raises -> List[JobId]:
    # One pass of `placer` over `jobs` with `a` open, held by the store to its 96 800 m (which a curve host's commit lifts) and 256
    # GiB, telling `starts`: the jobs it placed.
    placer.heard(host("a"), Optional[NodeLoad]())
    var offer = OpenHost()
    offer.capacity = Optional[Capacity](
        Capacity(cpu_millis=STORE_CPU, memory_bytes=256 * GIB, disk_bytes=0, accelerators=0, open_files=None)
    )
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), offer^)
    var on = JobHosts(open^, List[HostId](), List[HostId](), Optional[WholeNodeConfig]())
    return place_jobs_with(placer, jobs, on, starts, Recorder())


def _submit(mut jobs: JobStore[TestStore, RandomIds], id: String, class_: String, cpu: UInt64, priority: Int32) raises -> JobRecord:
    # Records the queued job `id` of `class_` that names `cpu` millicores (0: its class's history sizes it) and 64 MiB, at
    # `priority`.
    var new = NewJob(
        id=Optional[JobId](JobId.parse(id)),
        spec=spec_of_class(class_, cpu, 64 * MIB),
        priority=priority,
        client=Optional[ClientName](),
    )
    return jobs.insert_queued(new).record.copy()


def _named(mut tables: Tables, id: String, cpu: UInt64) raises -> JobRecord:
    # `_submit`: the job `id` of its own class that names `cpu` millicores, at priority 0.
    return _submit(tables.jobs, id, id, cpu, 0)


struct _State(Movable):
    var pending: Bool
    var placed: List[JobId]
    var failed: Bool

    def __init__(out self):
        self.pending = True
        self.placed = List[JobId]()
        self.failed = False


struct _Overlap(JobStarts, Copyable, Movable):
    """The other server of an update's overlap, run between two commits of one server's pass: at the first commit it is told of, the job `first` of `early` is submitted ahead of every queued job and the other server runs a whole pass, which places it."""

    var _other: SchedPlacer[ManualClock]
    var _jobs: ArcPointer[JobStore[TestStore, RandomIds]]
    var _state: ArcPointer[_State]

    def __init__(out self, other: SchedPlacer[ManualClock], var jobs: JobStore[TestStore, RandomIds]):
        self._other = other.copy()
        self._jobs = ArcPointer[JobStore[TestStore, RandomIds]](jobs^)
        self._state = ArcPointer[_State](_State())

    def placed(self, job: JobId, host: HostId):
        """Runs the other server's pass, once."""
        if not self._state[].pending:
            return
        self._state[].pending = False
        try:
            _ = _submit(self._jobs[], "first", "early", 0, 1)
            self._state[].placed = _pass(self._other, self._jobs[], Recorder())
        except:
            self._state[].failed = True

    def tainted(self, host: HostId, job: JobId):
        """Tells nothing."""
        pass

    def pass_placed(self) -> List[JobId]:
        """What the other server's pass placed."""
        return self._state[].placed.copy()

    def pass_failed(self) -> Bool:
        """Whether the other server's pass raised."""
        return self._state[].failed


def _state_of(mut tables: Tables, id: String) raises -> JobState:
    return tables.jobs.get_job(JobId.parse(id)).value().state


def _ids(ids: List[JobId]) -> List[String]:
    var out = List[String]()
    for id in ids:
        out.append(String(id.as_str()))
    return out^


# Asserts that two servers placing on one curve host at once never book it past its CPU room. The host `a` (88 000 m) holds a
# running job that names 60 000 m. Server B's pass decides two placements on its table: `tick` (a job that names 1000 m) and
# `second` (a job of `early`, whose burst of 22 000 m fits 61 000 m: 83 000 m). Between B's two commits, server A runs a pass from
# its own table: a job of `early` submitted ahead of the queue, `first`, fits (83 000 m at the burst) and is committed, and
# `second` no longer fits A's table. B's commit of `second`, decided on a picture of the host without `first`, is refused by the
# store, so `second` stays queued and a later pass of B leaves it queued too; the host's largest total is then the 83 000 m of the
# running job, `tick` and `first`, within the 88 000 m, where the two bursts together would book 105 000 m.
def test_two_servers_placing_on_one_curve_host_at_once_never_book_it_past_its_cpu_room() raises:
    var tables = Tables()
    # The runs move the store's clock on by their wall time (56 minutes, ending well before).
    var runs = _early_runs(tables)
    tables.set_ms(NOW_MS - 10_000)
    var a = _server(runs)
    var b = _server(runs)
    var fill = _named(tables, "fill", 60_000)
    _ = tables.jobs.place(fill.id, host("a"), booking(60_000, 64 * MIB))
    _ = tables.jobs.transition(fill.id, JobState.Placed, JobState.Starting)
    _ = tables.jobs.transition(fill.id, JobState.Starting, JobState.Running)
    # Submitted in this order, a second apart, so that B's pass commits `tick` first.
    tables.set_ms(NOW_MS - 2_000)
    var tick = _named(tables, "tick", 1_000)
    tables.set_ms(NOW_MS - 1_000)
    var second = queued_of(tables, "second", "early")
    tables.set_ms(NOW_MS)

    var other = JobStore[TestStore, RandomIds].new(tables.store, RandomIds())
    var overlap = _Overlap(a, other^)
    var by_b = _pass(b, tables.jobs, overlap.copy())
    assert_true(not overlap.pass_failed(), "server A's pass ran")
    assert_texts(_ids(overlap.pass_placed()), names_of("first"), "server A's pass")
    assert_texts(_ids(by_b), names_of("tick"), "server B's pass")
    assert_true(_state_of(tables, "second") == JobState.Queued, "second stays queued")

    var later = _pass(b, tables.jobs, Recorder())
    assert_equal(len(later), 0, "B's next pass")
    assert_true(_state_of(tables, "second") == JobState.Queued, "second stays queued")
    var view = b.curve_view()
    assert_true(Bool(view), "a curve view")
    assert_equal(len(view.value().host_peaks), 1)
    assert_equal(view.value().host_peaks.get(host("a")).value(), UInt64(83_000))
    _ = tick


def _above_its_booking(fresh_age: Optional[UInt64]) raises -> Engine:
    # A host `a` whose reading shows 40 000 m demanded over a window that opened 5 s ago, holding a job of no class booked 1000 m
    # that started a minute ago and a job of no class booked 30 000 m placed on it before the window opened, started `fresh_age`
    # ms ago (none: not started).
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    live(engine, "a", "hot", 1_000, no_class(), aged(60_000))
    live(engine, "a", "fresh", 30_000, no_class(), fresh_age)
    heard(engine, host("a"), Optional[NodeLoad](reading(1, 0)), at(NOW_MS - 5_000))
    heard(engine, host("a"), Optional[NodeLoad](reading(2, 40_000)), at(NOW_MS))
    return engine^


# Asserts that a job placed and not started is never netted away by the reading, and one started inside its window is netted by
# the share of the window it ran. Under a reading of 40 000 m, a host whose only started job is booked 1000 m has 39 000 m beyond
# it, which the table keeps as 39 000 m now beside the 31 000 m of the jobs' terms (the job not started being in no reading),
# 70 000 m in all, fading over the next 62 s (60 640 m at 2 s, 31 000 m from 62 s, the jobs, which name no class, being charged
# their booking for their life), so a job that names 30 000 m is refused as `cpu-curve` at offset 0 with 70 000 m counted and the
# correction of +39 000 m (it would have been placed on 9000 m, on top of the start), and one of 18 000 m, which fills the host to
# its 88 000 m, is placed. Started a second ago, inside the reading's window of 5 s, the job of 30 000 m is in the reading by a
# fifth, 6000 m, so what is beyond the jobs is 33 000 m and the sum 64 000 m now; started 6 s ago, before the window opened, the
# reading holds it whole, and what is beyond the jobs is 9000 m and the sum 40 000 m.
def test_a_job_placed_and_not_started_is_never_netted_away_by_the_reading() raises:
    var tables = Tables()
    var engine = _above_its_booking(Optional[UInt64]())
    var table = table_of(engine, host("a"), at(NOW_MS))
    assert_equal(table.total_at(0), UInt64(70_000))
    assert_equal(table.correction_at(0), Int64(39_000))
    assert_equal(table.total_at(2_000), UInt64(60_640))
    assert_equal(table.total_at(62_000), UInt64(31_000))
    var big = _named(tables, "big", 30_000)
    var walked = walk(engine, jobs_of(big), names_of("a"), NOW_MS)
    assert_texts(walked.placed_text(), List[String]())
    assert_said(said(engine, "a"), Optional[Said](Said("big", 70_000, 30_000, LIMIT, 0, 39_000)))
    var fits = _named(tables, "fits", 18_000)
    walked = walk(engine, jobs_of(fits), names_of("a"), NOW_MS)
    assert_texts(walked.placed_text(), names_of("fits@a"))

    var ages = ms_list(1_000, 6_000)
    var beyonds = List[Int64]()
    beyonds.append(33_000)
    beyonds.append(9_000)
    var sums = ms_list(64_000, 40_000)
    for n in range(2):
        var label = "started " + String(ages[n]) + " ms ago"
        var engine2 = _above_its_booking(Optional[UInt64](ages[n]))
        var table2 = table_of(engine2, host("a"), at(NOW_MS))
        assert_equal(table2.correction_at(0), beyonds[n], label)
        assert_equal(table2.total_at(0), sums[n], label)


def _below_its_booking() raises -> Engine:
    # A host `a` whose reading shows 10 000 m demanded, holding a job of no class booked 30 000 m that started a minute ago.
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    live(engine, "a", "hot", 30_000, no_class(), aged(60_000))
    heard(engine, host("a"), Optional[NodeLoad](reading(1, 0)), at(NOW_MS - 5_000))
    heard(engine, host("a"), Optional[NodeLoad](reading(2, 10_000)), at(NOW_MS))
    return engine^


# Asserts that a reading below a started job lowers the sum now and the sum rises back as the reading fades. A host whose only job
# (30 000 m, of no class, started a minute ago) is read at 10 000 m has 20 000 m less than the job is predicted to use: the sum is
# 10 000 m now, 14 800 m at 2 s (30 000 m less 20 000 m at 760 thousandths), 29 600 m at 60 s and 30 000 m from 62 s, where the job
# is still charged for its life. A job that names 80 000 m is charged the same, so it is refused as `cpu-curve` where the sum is
# largest over its life, at 62 000 ms, with 30 000 m counted and no correction; one of 58 000 m, which fills the host to its
# 88 000 m there, is placed, and one of 58 001 m is refused.
def test_a_reading_below_a_started_job_lowers_the_sum_now_and_it_rises_back_as_the_reading_fades() raises:
    var tables = Tables()
    var engine = _below_its_booking()
    var table = table_of(engine, host("a"), at(NOW_MS))
    assert_texts(totals(table, ms_list(0, 2_000, 60_000, 62_000)), figures(10_000, 14_800, 29_600, 30_000))
    var big = _named(tables, "big", 80_000)
    var walked = walk(engine, jobs_of(big), names_of("a"), NOW_MS)
    assert_texts(walked.placed_text(), List[String]())
    assert_said(said(engine, "a"), Optional[Said](Said("big", 30_000, 80_000, LIMIT, 62_000, 0)))
    var fits = _named(tables, "fits", 58_000)
    walked = walk(engine, jobs_of(fits), names_of("a"), NOW_MS)
    assert_texts(walked.placed_text(), names_of("fits@a"))
    var over = _named(tables, "over", 58_001)
    var engine2 = _below_its_booking()
    walked = walk(engine2, jobs_of(over), names_of("a"), NOW_MS)
    assert_texts(walked.placed_text(), List[String]())


def main() raises:
    test_two_servers_placing_on_one_curve_host_at_once_never_book_it_past_its_cpu_room()
    test_a_job_placed_and_not_started_is_never_netted_away_by_the_reading()
    test_a_reading_below_a_started_job_lowers_the_sum_now_and_it_rises_back_as_the_reading_fades()
    print("test_curve_two_servers: PASS")
