# =============================================================================
# test_curve_peak.mojo: jobs of a class whose runs burst briefly, placed together
# on hosts of 88 cores with no reading: the class's CPU curve holds each burst
# where its runs recorded it, the host's sum adds the jobs' curves at their own
# ages, and so the jobs placed together on a host stop where their summed burst
# would pass its cores; the rest go to another host or wait. The class's runs are
# those of `teach_brief_burst`: a run of 4 s points makes the class's period 4 s,
# and the runs of 2 s points burst in one 2 s point of each 4 s point from 20 s to
# 28 s. Walked at `NOW_MS`, each host heard with no reading.
#
# The port of crates/js-sched-placer/src/curve_peak_tests.rs: the three tests
# jobs_placed_in_one_walk_on_one_host_stop_where_their_summed_burst_passes_the_cores,
# jobs_placed_in_one_walk_over_two_hosts_are_spread_by_their_bursts_and_the_rest_wait and
# the_jobs_a_host_holds_are_summed_at_their_ages_with_the_bursts_of_the_jobs_placed_now.
#
# Differences from the Rust tests: a placement is the text `job@host`; the
# refusals are `Said` figures.
# =============================================================================

from js_jobs import JobRecord
from js_placer.curves import CurveSettings
from js_placer.engine import Engine
from js_placer.engine_predict import take_refused
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, host
from js_placer.testing_curve_room import (
    LIMIT,
    NOW_MS,
    Said,
    assert_said,
    assert_texts,
    engine_in,
    figures,
    live,
    mode,
    ms_list,
    names_of,
    of,
    refusal,
    teach_brief_burst,
    totals,
    walk,
)
from js_placer.testing_curves import queued_of
from js_sched.refusal import RefusalKind
from std.testing import assert_equal

comptime BURST_MILLIS: UInt64 = 40_000
"""The burst of a job of the class, in millicores: 40 cores."""
comptime IDLE_MILLIS: UInt64 = 250
"""What a job of the class uses outside its burst, in millicores: a quarter core."""


def _compiles(mut tables: Tables, names: List[String], jobs: Int) raises -> Tuple[Engine, List[JobRecord]]:
    # An engine under `--placement-curves on` over the hosts `names`, with the class `compile` taught the runs of `teach_brief_burst`, and
    # `jobs` queued jobs of it, `compile-job-<n>`.
    var engine = engine_in(mode(Curves.On), CurveSettings(), names)
    teach_brief_burst(engine.sizes, tables, "compile")
    var queued = List[JobRecord]()
    for n in range(jobs):
        queued.append(queued_of(tables, "compile-job-" + String(n), "compile"))
    return (engine^, queued^)


def _on_host(placed: List[String], on: String) -> List[String]:
    # The jobs a walk placed on `on`, by name.
    var out = List[String]()
    for entry in placed:
        var parts = entry.split("@")
        if String(parts[1]) == on:
            out.append(String(parts[0]))
    return out^


# Behaviour: jobs of the class placed in one walk on one host stop where their summed burst passes the host's cores: three queued jobs,
# each predicted at 40 000 m from 20 s to 28 s and 250 m around it. The first two are placed (80 000 m from 20 s to 28 s, within the 88 000
# m), the third waits, refused as `cpu-curve` with 80 000 m counted at its first point over, its own 40 000 m and the limit, and the host's
# sum then holds the two bursts at 20 s and the two idle figures before and after. Catches a class curve that averages each run's burst
# with the idle second beside it to about 20 000 m a job, which takes all three together.
def test_jobs_placed_in_one_walk_on_one_host_stop_where_their_summed_burst_passes_the_cores() raises:
    var tables = Tables()
    var made = _compiles(tables, names_of("a"), 3)
    var done = walk(made[0], made[1].copy(), names_of("a"), NOW_MS)
    assert_texts(_on_host(done.placed_text(), "a"), names_of("compile-job-0", "compile-job-1"))
    assert_texts(done.waiting_text(), names_of("compile-job-2:true"))
    var refused = refusal(made[0], "a", RefusalKind.CpuCurve)
    var counted = 2 * BURST_MILLIS
    assert_said(refused, Optional[Said](Said("compile-job-2", counted, BURST_MILLIS, LIMIT, 0, 0)))
    var table = made[0].book.tables.get(host("a")).value().copy()
    var offsets = ms_list(0, 19_999, 20_000, 27_999, 28_000)
    var idle = Int(2 * IDLE_MILLIS)
    assert_texts(totals(table, offsets), figures(idle, idle, Int(counted), Int(counted), idle))


# Behaviour: jobs of the class placed in one walk over two hosts are spread by their bursts and the one whose burst fits neither host
# waits: five queued jobs over `a` and `b`. Each host takes two (80 000 m at 20 s on each), and the fifth is refused as `cpu-curve` on both,
# each with 80 000 m counted and its 40 000 m. Catches a class curve that averages the bursts away, under which one walk places all five,
# three on one host, whose bursts then ask 120 000 m of its 88 000 m at once.
def test_jobs_placed_in_one_walk_over_two_hosts_are_spread_by_their_bursts_and_the_rest_wait() raises:
    var tables = Tables()
    var made = _compiles(tables, names_of("a", "b"), 5)
    var done = walk(made[0], made[1].copy(), names_of("a", "b"), NOW_MS)
    assert_equal(len(_on_host(done.placed_text(), "a")), 2, String(" ").join(done.placed_text()))
    assert_equal(len(_on_host(done.placed_text(), "b")), 2, String(" ").join(done.placed_text()))
    assert_texts(done.waiting_text(), names_of("compile-job-4:true"))
    var refused = take_refused(made[0])
    for on in names_of("a", "b"):
        var latest = refused.latest(host(on), RefusalKind.CpuCurve)
        assert_equal(Bool(latest), True, on)
        assert_equal(String(latest.value().job.as_str()), "compile-job-4", on)
        assert_equal(latest.value().refusal.counted, 2 * BURST_MILLIS, on)
        assert_equal(latest.value().refusal.new, BURST_MILLIS, on)
        assert_equal(latest.value().refusal.limit, LIMIT, on)


# Behaviour: the jobs a host already holds are summed at their own ages: two live jobs of the class on `a`. Placed by an earlier walk and
# not started (their agent is starting after a restart), each is a term at age 0, its burst at 20 s as a new job's is: 80 000 m there, so a
# queued job is refused as `cpu-curve` with 80 000 m counted and none is placed. Started 10 s before the walk, their bursts are 10 s to 18
# s ahead and a new job's at 20 s to 28 s: two of three queued jobs are placed (80 000 m of bursts and 500 m of the two older jobs' idle),
# and the third is refused with 80 500 m counted. Catches a live job charged a curve that averages its burst away, under which a host
# holding two compiles starting together takes another whose burst lands with theirs, and a sum that does not move a job's burst by its age.
def test_the_jobs_a_host_holds_are_summed_at_their_ages_with_the_bursts_of_the_jobs_placed_now() raises:
    _held_at(Optional[UInt64](), 1, List[String](), 2 * BURST_MILLIS)
    _held_at(Optional[UInt64](10_000), 3, names_of("compile-job-0", "compile-job-1"), 2 * BURST_MILLIS + 2 * IDLE_MILLIS)


def _held_at(age_ms: Optional[UInt64], queued: Int, placed: List[String], counted: UInt64) raises:
    var label = String(age_ms.value()) if age_ms else String("not started")
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    teach_brief_burst(engine.sizes, tables, "compile")
    for n in range(2):
        var name = "held-" + String(n)
        var record = queued_of(tables, name, "compile")
        live(engine, "a", name, 2_000, of(record), age_ms)
    var jobs = List[JobRecord]()
    for n in range(queued):
        jobs.append(queued_of(tables, "compile-job-" + String(n), "compile"))
    var done = walk(engine, jobs, names_of("a"), NOW_MS)
    assert_texts(_on_host(done.placed_text(), "a"), placed, label)
    var last = "compile-job-" + String(queued - 1)
    assert_texts(done.waiting_text(), names_of(last + ":true"), label)
    var refused = refusal(engine, "a", RefusalKind.CpuCurve)
    assert_said(refused, Optional[Said](Said(last, counted, BURST_MILLIS, LIMIT, 0, 0)), label)


def main() raises:
    test_jobs_placed_in_one_walk_on_one_host_stop_where_their_summed_burst_passes_the_cores()
    test_jobs_placed_in_one_walk_over_two_hosts_are_spread_by_their_bursts_and_the_rest_wait()
    test_the_jobs_a_host_holds_are_summed_at_their_ages_with_the_bursts_of_the_jobs_placed_now()
    print("test_curve_peak: PASS")
