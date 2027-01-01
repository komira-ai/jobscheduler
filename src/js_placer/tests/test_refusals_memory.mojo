# =============================================================================
# test_refusals_memory.mojo: the info line a pass says for a host refused as
# `memory-curve` or as `cpu-curve`: the latest refusal's figures and the offset of
# the sum that failed and the host term there, said for a host and kind at most
# once a minute of farm time.
#
# Covers js_placer/engine_predict.mojo (`book_refusal`, `take_refused`) and
# js_placer/refusal_book.mojo; the port of
# crates/js-sched-placer/src/refusals_memory_tests.rs. The refusals are booked as
# the walk books them, and the engine's time is moved by walks that offer nothing.
#
# Needs `walk_jobs` (engine_walk) for `_tick`.
#
# Differences from the Rust tests:
#
#   - The lines are read back from a capturing `PlaceLog`: a line is
#     `<LEVEL> <target>: <message> <fields>`, and the target is `js_placer::refusals`.
#   - The engine's lines go to the log of its history (`engine.sizes.log`), which the
#     pass's `announce` is given here.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_placer.engine import Engine, Settings
from js_placer.engine_hosts import host_gone, host_up
from js_placer.engine_predict import book_refusal, take_refused
from js_placer.engine_walk import walk_jobs
from js_placer.log import PlaceLog
from js_placer.map import worker
from js_placer.pass_sinks import PassMetrics
from js_placer.room import OpenHost
from js_placer.testing import at, host
from js_placer.testing_engine import candidate, engine_with, every
from js_jobs import JobRecord
from js_sched import CurveTerms, Refusal, RefusalKind
from js_sched.ordered import OrderedMap
from js_types import HostId, JobId

comptime GIB: UInt64 = 1 << 30

# What the info line says before its fields.
comptime SAID: String = "INFO js_placer::refusals: a host refused queued jobs as memory-curve; what filled its memory sum"

# What the info line of a `cpu-curve` refusal says before its fields.
comptime SAID_CPU: String = "INFO js_placer::refusals: a host refused queued jobs as cpu-curve; what filled its CPU sum"


# Metrics that keep nothing.
struct _Quiet(PassMetrics, Copyable, Movable):
    def __init__(out self):
        pass

    def job_placed(self, waited_ns: UInt64):
        pass

    def store_write_failed(self):
        pass


# An engine over hosts `a` and `b`, at farm time 0.
def _engine() raises -> Engine:
    var spec = List[Tuple[String, List[UInt64]]]()
    spec.append(("a", List[UInt64]()))
    spec.append(("b", List[UInt64]()))
    return engine_with(Settings(), every(spec))


# Moves `engine`'s time to `ms` by a walk over `a` and `b` that offers no job.
def _tick(mut engine: Engine, ms: UInt64) raises:
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), OpenHost())
    open.insert(host("b"), OpenHost())
    var result = walk_jobs(engine, List[JobRecord](), open, at(ms))
    assert_equal(len(result[0]), 0)


# Books that host `on` refused `job` as `memory-curve`: 30 GiB counted at 12.5 s, 4 GiB new, a
# limit of 32 GiB, the host term there -2 GiB.
def _refuse(mut engine: Engine, on: String, job: String) raises:
    var refusal = Refusal.of(RefusalKind.MemoryCurve, 30 * GIB, 4 * GIB, 32 * GIB)
    refusal.terms = Optional[CurveTerms](CurveTerms(12_500, -2 * Int128(GIB)))
    book_refusal(engine, JobId.parse(job), worker(host(on)), refusal)


# Books that host `on` refused `job` as `cpu-curve`: 84 000 m counted at 40.25 s, 12 000 m new, a
# limit of 88 000 m, the readings' correction there -6 000 m.
def _refuse_cpu(mut engine: Engine, on: String, job: String) raises:
    var refusal = Refusal.of(RefusalKind.CpuCurve, 84_000, 12_000, 88_000)
    refusal.terms = Optional[CurveTerms](CurveTerms(40_250, -6_000))
    book_refusal(engine, JobId.parse(job), worker(host(on)), refusal)


def _trim_start(line: String) -> String:
    var at = 0
    var bytes = line.as_bytes()
    while at < len(bytes) and bytes[at] == 32:
        at += 1
    return String(line[byte = at :])


# The pass's info lines of memory-curve terms and of cpu-curve figures, each without its leading
# padding, from one take of the refusals.
def _said_pair(mut engine: Engine) -> Tuple[List[String], List[String]]:
    var log = PlaceLog.capturing_targets()
    take_refused(engine).announce(log, _Quiet())
    var memory = List[String]()
    var cpu = List[String]()
    for line in log.taken():
        var trimmed = _trim_start(line)
        if trimmed.startswith(SAID):
            memory.append(trimmed)
        elif trimmed.startswith(SAID_CPU):
            cpu.append(trimmed)
    return (memory^, cpu^)


# The pass's info lines of memory-curve terms.
def _said(mut engine: Engine) -> List[String]:
    return _said_pair(engine)[0].copy()


# The pass's info lines of cpu-curve figures.
def _said_cpu(mut engine: Engine) -> List[String]:
    return _said_pair(engine)[1].copy()


# The info line of host `on` that refused `count` jobs as `cpu-curve`, the latest `job`, by `_refuse_cpu`.
def _line_cpu(on: String, count: Int, job: String) -> String:
    return (
        SAID_CPU
        + " host="
        + on
        + " refused="
        + String(count)
        + " job="
        + job
        + " detail=counted 84000m + new 12000m > limit 88000m s=40.250s correction=-6000m"
    )


# The info line of host `on` that refused `count` jobs, the latest `job`, by `_refuse`.
def _line(on: String, count: Int, job: String) -> String:
    return (
        SAID
        + " host="
        + on
        + " refused="
        + String(count)
        + " job="
        + job
        + " detail=counted 30720MiB + new 4096MiB > limit 32768MiB s=12.500s correction=-2048MiB"
    )


def _only(line: String) -> List[String]:
    var out = List[String]()
    out.append(line)
    return out^


def _none() -> List[String]:
    return List[String]()


def _assert_lines(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


# Behaviour: a pass in which host `a` refused two jobs as `memory-curve` says at info, in full, the
# count, the latest job, its figures, the offset of the sum that failed and the host term there, in
# one line for the host. Catches the figures left at debug, which the server does not log, so a
# stretch of refusals shows none.
def test_a_memory_curve_refusal_says_its_figures_offset_and_correction_at_info() raises:
    var e = _engine()
    _tick(e, 1_000)
    _refuse(e, "a", "j1")
    _refuse(e, "a", "j2")
    _assert_lines(_said(e), _only(_line("a", 2, "j2")))


# Behaviour: a host's terms are said again only once a minute of farm time has passed since they
# were last said: said at 1 s, not at 60.999 s (refused again), said at 61 s exactly, with the
# count and latest job of that pass alone. Catches a line at every pass (hundreds a minute in a
# stretch) and a host never said again once said.
def test_a_hosts_terms_are_said_again_only_a_minute_later() raises:
    var e = _engine()
    _tick(e, 1_000)
    _refuse(e, "a", "j1")
    _assert_lines(_said(e), _only(_line("a", 1, "j1")))
    _tick(e, 60_999)
    _refuse(e, "a", "j2")
    _assert_lines(_said(e), _none())
    _tick(e, 61_000)
    _refuse(e, "a", "j3")
    _assert_lines(_said(e), _only(_line("a", 1, "j3")))


# Behaviour: each host keeps its own minute: `a` said at 1 s, `b` first refused at 30 s is said then
# while `a`, refused again, is not; at 61 s `a` is said and `b` is not. A pass that refused `a` on
# another kind alone says nothing and does not restart its minute. Catches one minute shared by
# every host (so a second host's terms wait, or are lost) and a minute restarted by a pass that
# said nothing.
def test_each_host_keeps_its_own_minute() raises:
    var e = _engine()
    _tick(e, 1_000)
    _refuse(e, "a", "j1")
    _assert_lines(_said(e), _only(_line("a", 1, "j1")))
    _tick(e, 30_000)
    _refuse(e, "a", "j2")
    _refuse(e, "b", "j3")
    _assert_lines(_said(e), _only(_line("b", 1, "j3")))
    _tick(e, 45_000)
    var cpu = Refusal.of(RefusalKind.Cpu, 8_000, 2_000, 8_800)
    book_refusal(e, JobId.parse("j4"), worker(host("a")), cpu)
    _assert_lines(_said(e), _none())
    _tick(e, 61_000)
    _refuse(e, "a", "j5")
    _refuse(e, "b", "j6")
    _assert_lines(_said(e), _only(_line("a", 1, "j5")))


# Behaviour: a host that is gone and comes back under its name has its terms said at its first
# refusal: `a` said at 1 s, gone at 10 s, up again and refused at 20 s, said then. Catches a gone
# host's minute kept, so the host's first stretch after it is back shows no terms.
def test_a_host_that_is_gone_and_back_is_said_at_its_first_refusal() raises:
    var e = _engine()
    _tick(e, 1_000)
    _refuse(e, "a", "j1")
    _assert_lines(_said(e), _only(_line("a", 1, "j1")))
    host_gone(e, host("a"))
    var back = candidate("a", List[UInt64]())
    host_up(e, back.host, back.shape, at(20_000))
    _tick(e, 20_000)
    _refuse(e, "a", "j2")
    _assert_lines(_said(e), _only(_line("a", 1, "j2")))


# Behaviour: a pass in which host `a` refused two jobs as `cpu-curve` says at info, in full, the
# count, the latest job and its figures with the offset of the sum that failed and the readings'
# correction there, in one line for the host, and no memory line. Catches the CPU figures left at
# debug, which the server does not log, so a stretch of refusals for the cores shows no figures.
def test_a_cpu_curve_refusal_says_its_figures_offset_and_correction_at_info() raises:
    var e = _engine()
    _tick(e, 1_000)
    _refuse_cpu(e, "a", "j1")
    _refuse_cpu(e, "a", "j2")
    _refuse(e, "a", "j3")
    var said = _said_pair(e)
    _assert_lines(said[1], _only(_line_cpu("a", 2, "j2")))
    _assert_lines(said[0], _only(_line("a", 1, "j3")))


# Behaviour: a host's `cpu-curve` line is said again only once a minute of farm time has passed
# since it was last said: said at 1 s, not at 60.999 s, said at 61 s exactly, with the count and
# latest job of that pass alone. Catches a line at every pass and a host never said again.
def test_a_hosts_cpu_curve_figures_are_said_again_only_a_minute_later() raises:
    var e = _engine()
    _tick(e, 1_000)
    _refuse_cpu(e, "a", "j1")
    _assert_lines(_said_cpu(e), _only(_line_cpu("a", 1, "j1")))
    _tick(e, 60_999)
    _refuse_cpu(e, "a", "j2")
    _assert_lines(_said_cpu(e), _none())
    _tick(e, 61_000)
    _refuse_cpu(e, "a", "j3")
    _assert_lines(_said_cpu(e), _only(_line_cpu("a", 1, "j3")))


# Behaviour: a host keeps a minute for each kind: its `memory-curve` line said at 1 s does not hold
# back its `cpu-curve` line at 30 s, and the `cpu-curve` line said at 30 s does not restart the
# memory kind's minute, which is said again at 61 s while the CPU kind's is not. Catches one minute
# shared by both kinds of a host, so one kind's line hides the other's.
def test_a_host_keeps_its_own_minute_for_each_of_cpu_curve_and_memory_curve() raises:
    var e = _engine()
    _tick(e, 1_000)
    _refuse(e, "a", "j1")
    var first = _said_pair(e)
    _assert_lines(first[0], _only(_line("a", 1, "j1")))
    _assert_lines(first[1], _none())
    _tick(e, 30_000)
    _refuse(e, "a", "j2")
    _refuse_cpu(e, "a", "j3")
    var second = _said_pair(e)
    _assert_lines(second[0], _none())
    _assert_lines(second[1], _only(_line_cpu("a", 1, "j3")))
    _tick(e, 61_000)
    _refuse(e, "a", "j4")
    _refuse_cpu(e, "a", "j5")
    var third = _said_pair(e)
    _assert_lines(third[0], _only(_line("a", 1, "j4")))
    _assert_lines(third[1], _none())


# Behaviour: a host that is gone and comes back under its name has its `cpu-curve` line said at its
# first refusal: `a` said at 1 s, gone, up again and refused at 20 s, said then. Catches a gone
# host's minute kept for the CPU kind.
def test_a_host_that_is_gone_and_back_is_said_for_cpu_curve_at_its_first_refusal() raises:
    var e = _engine()
    _tick(e, 1_000)
    _refuse_cpu(e, "a", "j1")
    _assert_lines(_said_cpu(e), _only(_line_cpu("a", 1, "j1")))
    host_gone(e, host("a"))
    var back = candidate("a", List[UInt64]())
    host_up(e, back.host, back.shape, at(20_000))
    _tick(e, 20_000)
    _refuse_cpu(e, "a", "j2")
    _assert_lines(_said_cpu(e), _only(_line_cpu("a", 1, "j2")))


def main() raises:
    test_a_memory_curve_refusal_says_its_figures_offset_and_correction_at_info()
    test_a_hosts_terms_are_said_again_only_a_minute_later()
    test_each_host_keeps_its_own_minute()
    test_a_host_that_is_gone_and_back_is_said_at_its_first_refusal()
    test_a_cpu_curve_refusal_says_its_figures_offset_and_correction_at_info()
    test_a_hosts_cpu_curve_figures_are_said_again_only_a_minute_later()
    test_a_host_keeps_its_own_minute_for_each_of_cpu_curve_and_memory_curve()
    test_a_host_that_is_gone_and_back_is_said_for_cpu_curve_at_its_first_refusal()
    print("test_refusals_memory: PASS")
