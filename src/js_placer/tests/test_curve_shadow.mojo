# =============================================================================
# test_curve_shadow.mojo: the decide-in-shadow line (`judge_in_shadow`) on hosts
# of 88 cores (88 000 m, the limit of a curve host), with the classes and live
# jobs of the curve room's tests: `early` bursts to 22 cores from its 20th
# second, `late` from its 60th, and `steady` uses 4 cores for its first 100 s and
# a quarter core after; each flat number is what its class's history books (1000
# m for `early` and `late`, 3000 m for `steady`).
#
# The port of crates/js-sched-placer/src/curve_shadow_tests.rs: the five tests
# shadow_places_as_off_and_logs_each_job_the_curve_would_place_on_another_host,
# a_job_the_flat_rule_leaves_waiting_is_logged_once_while_it_waits,
# a_job_both_rules_leave_waiting_or_place_alike_is_not_logged,
# on_a_canary_the_curve_moves_a_job_to_a_host_it_does_not_judge and
# a_curve_host_the_scheduler_refused_for_another_kind_than_cpu_is_not_the_curves_host.
#
# Differences from the Rust tests: the lines are those the engine's own log kept
# (`capture` makes it keep them with their targets) and the placements, waits and
# refusals of a walk are compared as text and counts; the line says the Rust
# target `js_sched_placer::sizes::profile`, as the port keeps it.
# =============================================================================

from js_jobs import JobRecord
from js_placer.curves import CurveHosts, CurveSettings
from js_placer.engine import Engine
from js_placer.engine_curve import ShadowRound, judge_in_shadow, shaped
from js_placer.engine_predict import take_refused
from js_placer.log import PlaceLog
from js_placer.map import worker
from js_placer.sizes_base import day_of
from js_placer.sizes_class import Curves
from js_placer.sizes_on import sized
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import (
    NOW_MS,
    aged,
    assert_texts,
    capture,
    engine_in,
    jobs_of,
    live,
    mode,
    names_of,
    no_class,
    no_jobs,
    of,
    old_steady,
    steady,
    teach_bursts,
    unstarted,
    walk,
)
from js_placer.testing_curves import queued_of
from js_placer.walker import Walker, walker as walker_of
from js_sched.refusal import RefusalKind
from js_types import HostId
from js_types.sched import WorkerId
from std.testing import assert_equal, assert_true

comptime SAID = " INFO js_sched_placer::sizes::profile: a job's curve booking would place it differently"
"""What a line of the shadow says before its fields."""


def _line(fields: String) -> String:
    # The line of the shadow for `fields`.
    return String(SAID) + " " + fields


def _shadow_lines(lines: List[String]) -> List[String]:
    # The lines of the shadow in `lines`, the other lines left out.
    var out = names_of()
    for line in lines:
        if line.startswith(SAID):
            out.append(line.copy())
    return out^


def _crowd_with_early(mut engine: Engine, mut tables: Tables, on: String) raises:
    # On `on`, three jobs of 20 000 m with no class (60 000 m) and a job of `early` a second old.
    var early = queued_of(tables, "model-" + on, "early")
    for n in range(3):
        live(engine, on, on + "-fill-" + String(n), 20_000, no_class(), unstarted())
    live(engine, on, on + "-running", 1_000, of(early), aged(1_000))


struct _Decided(Movable):
    # What a walk decided: the placements, the jobs that wait, the refusals booked of each kind and host, and the shadow's lines.
    var placed: List[String]
    var waiting: List[String]
    var refused: List[String]
    var lines: List[String]

    def __init__(out self, var placed: List[String], var waiting: List[String], var refused: List[String], var lines: List[String]):
        self.placed = placed^
        self.waiting = waiting^
        self.refused = refused^
        self.lines = lines^


def _two_hosts(curves: Curves) raises -> _Decided:
    # What a walk decided in mode `curves` over two hosts, `a` holding 60 000 m of jobs with no class and a job of `early` a second old,
    # `b` holding 32 jobs of `steady` of 3000 m that are 110 s old (96 000 m flat, a quarter core each by their curve), of a queue of a
    # job of `early` and one of `steady`.
    var tables = Tables()
    var engine = engine_in(mode(curves), CurveSettings(), names_of("a", "b"))
    teach_bursts(engine, tables)
    _crowd_with_early(engine, tables, "a")
    var model = steady(engine, tables)
    old_steady(engine, names_of("b"), model)
    var queued = List[JobRecord]()
    queued.append(queued_of(tables, "new-early", "early"))
    queued.append(queued_of(tables, "next", "steady"))
    var log = capture(engine)
    var done = walk(engine, queued, names_of("a", "b"), NOW_MS)
    var refused = take_refused(engine)
    var counts = names_of()
    for on in names_of("a", "b"):
        counts.append(on + " cpu " + String(refused.count(host(on), RefusalKind.Cpu)))
        counts.append(on + " cpu-curve " + String(refused.count(host(on), RefusalKind.CpuCurve)))
        counts.append(on + " predicted-memory " + String(refused.count(host(on), RefusalKind.PredictedMemory)))
        counts.append(on + " booked-memory " + String(refused.count(host(on), RefusalKind.BookedMemory)))
    return _Decided(done.placed_text(), done.waiting_text(), counts^, _shadow_lines(log.taken()))


# Behaviour: shadow places as off does and logs each job the curve rule would place on another host: both jobs go to `a` in both
# modes, with the same jobs waiting and the same refusals; in shadow the job of `early` is logged with `b` as its curve's host and
# offset 20 000 ms (its burst would meet the running job's on `a`: 82 000 m with 22 000 m more, over 88 000 m), and the job of `steady`
# with `b` and offset 20 000 ms as well (the job of `early` placed before it on `a` is there by its curve, 104 000 m at its burst); off
# logs no such line. Catches a shadow that acts on the curve (a placement, a refusal or a queue status that differs from off), a line
# that lacks one of its five fields or names the wrong offset, and a table that does not follow the flat placements.
def test_shadow_places_as_off_and_logs_each_job_the_curve_would_place_on_another_host() raises:
    var off = _two_hosts(Curves.Off)
    assert_texts(off.placed, names_of("new-early@a", "next@a"))
    assert_equal(len(off.waiting), 0)
    assert_true("b cpu 2" in off.refused, "off refuses twice by cpu on b")
    assert_equal(len(off.lines), 0)

    var shadow = _two_hosts(Curves.Shadow)
    assert_texts(shadow.placed, off.placed, "shadow places as off")
    assert_texts(shadow.waiting, off.waiting, "shadow waits as off")
    assert_texts(shadow.refused, off.refused, "shadow refuses as off")
    assert_texts(
        shadow.lines,
        names_of(
            _line("job=new-early class=early flat_host=a curve_host=b offset_ms=20000"),
            _line("job=next class=steady flat_host=a curve_host=b offset_ms=20000"),
        ),
    )


# Behaviour: the line of a job the flat placement leaves waiting: on `b` alone (96 000 m flat, 8000 m by curve) a job of `steady` waits
# in shadow as in off, and is logged once with `b` as its curve's host and neither a flat host nor an offset; a second walk logs nothing
# more; once the job has left the queue and comes back, it is logged again. Catches a job that waits logged at every pass, one never
# logged again once it left the queue, and a line with a flat host or an offset where the flat placement placed nothing.
def test_a_job_the_flat_rule_leaves_waiting_is_logged_once_while_it_waits() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.Shadow), CurveSettings(), names_of("b"))
    var model = steady(engine, tables)
    old_steady(engine, names_of("b"), model)
    var next = queued_of(tables, "next", "steady")
    var expected = names_of(_line("job=next class=steady curve_host=b"))
    var log = capture(engine)
    var first = walk(engine, jobs_of(next), names_of("b"), NOW_MS)
    assert_equal(len(first.placed), 0)
    assert_texts(first.waiting_text(), names_of("next:true"))
    assert_texts(_shadow_lines(log.taken()), expected)

    _ = walk(engine, jobs_of(next), names_of("b"), NOW_MS)
    assert_equal(len(_shadow_lines(log.taken())), 0)

    _ = walk(engine, no_jobs(), names_of("b"), NOW_MS)
    _ = walk(engine, jobs_of(next), names_of("b"), NOW_MS)
    assert_texts(_shadow_lines(log.taken()), expected)


# Behaviour: a job both rules place alike is not logged: a job of `late` on a host of four jobs with no class of 24 000 m (96 000 m)
# waits under both rules (its flat 1000 m is over the limit, and its burst at 60 s would be too), and one on a host of 60 000 m and a
# job of `early` a second old goes there under both (their bursts fall apart). Catches a line for a job the curve would leave waiting
# too, and one for a job whose flat host the curve keeps.
def test_a_job_both_rules_leave_waiting_or_place_alike_is_not_logged() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.Shadow), CurveSettings(), names_of("a", "c"))
    teach_bursts(engine, tables)
    for n in range(4):
        live(engine, "c", "c-fill-" + String(n), 24_000, no_class(), unstarted())
    var late = queued_of(tables, "new-late", "late")
    var log = capture(engine)
    var first = walk(engine, jobs_of(late), names_of("c"), NOW_MS)
    assert_equal(len(first.placed), 0)
    assert_texts(first.waiting_text(), names_of("new-late:true"))
    assert_equal(len(_shadow_lines(log.taken())), 0)

    _crowd_with_early(engine, tables, "a")
    var second = walk(engine, jobs_of(late), names_of("a"), NOW_MS)
    assert_texts(second.placed_text(), names_of("new-late@a"))
    assert_equal(len(_shadow_lines(log.taken())), 0)


# Behaviour: the shadow of a canary: with the curve hosts naming `a` alone, a job of `early` the flat rule places on `a` (the less full
# of two hosts alike but for 1000 m more on `b`) is logged with `b`, which the curve rule does not judge and the round offered, as its
# curve's host; with the curve hosts naming `b` alone, the same placement on `a` is not logged, `a` being judged as today. Catches a
# canary whose other hosts are never the curve's host, and a line for a flat host the settings leave out.
def test_on_a_canary_the_curve_moves_a_job_to_a_host_it_does_not_judge() raises:
    _canary("a", True)
    _canary("b", False)


def _canary(named: String, logged: Bool) raises:
    var tables = Tables()
    var hosts = List[HostId]()
    hosts.append(host(named))
    var curve = CurveSettings()
    curve.hosts = CurveHosts(hosts^)
    var engine = engine_in(mode(Curves.Shadow), curve^, names_of("a", "b"))
    teach_bursts(engine, tables)
    _crowd_with_early(engine, tables, "a")
    _crowd_with_early(engine, tables, "b")
    live(engine, "b", "b-more", 1_000, no_class(), unstarted())
    var early = queued_of(tables, "new-early", "early")
    var log = capture(engine)
    var done = walk(engine, jobs_of(early), names_of("a", "b"), NOW_MS)
    assert_texts(done.placed_text(), names_of("new-early@a"), named)
    var expected = names_of()
    if logged:
        expected.append(_line("job=new-early class=early flat_host=a curve_host=b offset_ms=20000"))
    assert_texts(_shadow_lines(log.taken()), expected, named)


# Behaviour: which refusals of the scheduler keep a curve host from being the curve's host: a job of `steady` whose curve fits `b`
# (8000 m by curve) is logged with `b` when the round's only refusal of `b` is `cpu`, the test the curve replaces, and not logged when
# it is `predicted-memory`, which the curve rule keeps. Catches a curve's host that the scheduler refuses by memory, and one refused for
# its CPU test alone left out.
def test_a_curve_host_the_scheduler_refused_for_another_kind_than_cpu_is_not_the_curves_host() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.Shadow), CurveSettings(), names_of("b"))
    var model = steady(engine, tables)
    old_steady(engine, names_of("b"), model)
    _ = walk(engine, no_jobs(), names_of("b"), NOW_MS)
    var next = queued_of(tables, "next", "steady")
    var now = at(NOW_MS)
    var sized_next = sized(engine.sizes, next, day_of(now))
    var held = shaped(engine, walker_of(sized_next, now, engine.sizes.log).value(), next, now)
    _shadow_of_refusal(engine, held, RefusalKind.PredictedMemory, False)
    _shadow_of_refusal(engine, held, RefusalKind.Cpu, True)


def _shadow_of_refusal(mut engine: Engine, held: Walker, kind: RefusalKind, logged: Bool) raises:
    var b = host("b")
    var open = List[HostId]()
    open.append(b.copy())
    var offered = List[WorkerId]()
    offered.append(worker(b))
    var refused = List[Tuple[WorkerId, RefusalKind]]()
    refused.append((worker(b), kind))
    var log = capture(engine)
    judge_in_shadow(engine, held, ShadowRound(open^, offered^, Optional[HostId](), refused^))
    var expected = names_of()
    if logged:
        expected.append(_line("job=next class=steady curve_host=b"))
    assert_texts(_shadow_lines(log.taken()), expected, String(kind))


def main() raises:
    test_shadow_places_as_off_and_logs_each_job_the_curve_would_place_on_another_host()
    test_a_job_the_flat_rule_leaves_waiting_is_logged_once_while_it_waits()
    test_a_job_both_rules_leave_waiting_or_place_alike_is_not_logged()
    test_on_a_canary_the_curve_moves_a_job_to_a_host_it_does_not_judge()
    test_a_curve_host_the_scheduler_refused_for_another_kind_than_cpu_is_not_the_curves_host()
    print("test_curve_shadow: PASS")
