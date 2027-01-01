# =============================================================================
# test_curve_wave.mojo: a wave of compiles that run a thread on every core,
# placed over five hosts of 88 cores pass after pass while each host reads its
# load every 5 s: the CPU curve refuses a host where a compile's burst would meet
# another's, at any offset of its sum, and a small job still places where the
# bursts leave room.
#
# Two classes are taught 24 runs of 60 s that each use all 88 cores for 20 s:
#   - `compile-early` uses one core for 10 s, then 88 cores for 20 s, then a
#     quarter core;
#   - `compile-late` uses one core for 30 s, then 88 cores for 20 s, then a
#     quarter core.
#
# The port of crates/js-sched-placer/src/curve_wave_tests.rs: the tests
# a_wave_of_compiles_on_every_core_is_placed_with_no_host_over_its_cores_by_more_than_a_core_and_a_quarter and
# a_tenth_of_a_core_is_not_placed_beside_a_compiles_burst_that_fills_every_core.
#
# Differences from the Rust tests: a class of the wave is an index (0
# `compile-early`, 1 `compile-late`); what the wave showed of the hosts is lists
# indexed by host (`a` to `e`); the refusal is a `Said`; the placements of a walk
# are compared as the text `job@host`.
#
# Catches a curve held below what its class's runs use (held to a quarter of the
# host, each compile books 22 000 m at its burst, a host takes compiles whose
# bursts meet, and it is asked for 176 000 m or more), a correction that lets a
# host take bursts that meet, a limit above the cores, and a job past the cores at
# a slack of 1.1.
# =============================================================================

from js_jobs import Booked, JobId, JobRecord
from js_placer.engine import Engine
from js_placer.engine_hosts import heard, host_up
from js_placer.engine_jobs import job_failed
from js_placer.engine_predict import take_refused
from js_placer.engine_walk import walk_jobs
from js_placer.curves import CurveSettings
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_burst import slack, text_of, text_of_ints
from js_placer.testing_curve_room import (
    MIB,
    NOW_MS,
    Said,
    aged,
    assert_said,
    assert_texts,
    engine_in,
    job_of,
    jobs_of,
    live,
    names_of,
    of,
    plain_open,
    reading,
    refusal,
    shape,
    walk,
)
from js_placer.testing_curve_scene import started
from js_placer.testing_curves import GRANULARITY, IDLE, queued_of, teach
from js_sched.ordered import OrderedMap
from js_sched.refusal import RefusalKind
from js_types import HostId
from js_types.sched.usage import NodeLoad
from std.testing import assert_equal, assert_true

comptime CORES: UInt64 = 88_000
"""The cores of a host of the tests, in millicores."""
comptime WAVE: Int = 30
"""The compiles of the wave, half of each class."""
comptime RUN_S: UInt64 = 60
"""How long a compile runs, in seconds."""
comptime ONE_CORE: UInt16 = 16
"""One core, in sixteenths of a core (a series' unit)."""
comptime ALL_CORES: UInt16 = 88 * 16
"""Every core of a host, in sixteenths of a core."""
comptime PASS_EVERY_S: UInt64 = 2
"""Seconds between two passes."""
comptime READ_EVERY_S: UInt64 = 5
"""Seconds between two readings of a host."""
comptime HORIZON_S: UInt64 = 1_800
"""The most seconds the wave is given to place and run every compile."""


def _class_name(class_: Int) -> String:
    return String("compile-early") if class_ == 0 else String("compile-late")


def _series(class_: Int) -> List[UInt16]:
    # The series of a run of `class_`: one core until its burst, 20 s at every core, then a quarter core, a point every
    # `GRANULARITY` seconds.
    var burst_s = 10 if class_ == 0 else 30
    var out = List[UInt16]()
    for at in range(Int(RUN_S) // GRANULARITY):
        var second = at * GRANULARITY
        if second < burst_s:
            out.append(ONE_CORE)
        elif second < burst_s + 20:
            out.append(ALL_CORES)
        else:
            out.append(IDLE)
    return out^


def _uses(series: List[List[UInt16]], class_: Int, age_s: UInt64) -> UInt64:
    # What a run of `class_` uses `age_s` seconds into its run, in millicores: its series there, and nothing once it ended.
    var at = Int(age_s) // GRANULARITY
    if at >= len(series[class_]):
        return 0
    return UInt64(series[class_][at]) * 1000 // 16


struct _Job(Copyable, Movable):
    # A running compile: its class, its host and the second it started.
    var class_: Int
    var on: HostId
    var start_s: UInt64

    def __init__(out self, class_: Int, var on: HostId, start_s: UInt64):
        self.class_ = class_
        self.on = on^
        self.start_s = start_s


struct _Wave(Movable):
    # What the wave showed: per host (`a` to `e`), the most its compiles' own series (the curves their classes learned) add up to
    # at any second of the next 128 s after any pass (the predicted load), the most they used in any second (the simulated
    # load), and the compiles placed on it; whether any placement was refused for its memory, the bookings the placements were
    # stored with, and the second the last compile ended, when all ended.
    var predicted: List[UInt64]
    var simulated: List[UInt64]
    var placed: List[Int]
    var together: List[Int]
    var memory_refused: UInt64
    var booked: List[Booked]
    var done_s: Optional[UInt64]
    # For each host, the second of the pass after which its predicted load was largest and the class and age in seconds of each
    # compile it ran then.
    var worst: List[String]

    def __init__(out self, hosts: Int):
        self.predicted = List[UInt64]()
        self.simulated = List[UInt64]()
        self.placed = List[Int]()
        self.together = List[Int]()
        self.worst = List[String]()
        for _ in range(hosts):
            self.predicted.append(0)
            self.simulated.append(0)
            self.placed.append(0)
            self.together.append(0)
            self.worst.append(String(""))
        self.memory_refused = 0
        self.booked = List[Booked]()
        self.done_s = Optional[UInt64]()

    def text(self) -> String:
        return String(
            "done_s=", self.done_s.or_else(0), " placed=", text_of_ints(self.placed), " together=", text_of_ints(self.together),
            " predicted=", text_of(self.predicted), " simulated=", text_of(self.simulated),
        )


def _load_at(series: List[List[UInt16]], running: OrderedMap[JobId, _Job], on: HostId, now_s: UInt64) -> UInt64:
    # The CPU `running` adds up to on `on` at `now_s`: each compile's series at its age then.
    var total = UInt64(0)
    for i in range(len(running)):
        if running.value_ref(i).on == on:
            total += _uses(series, running.value_ref(i).class_, now_s - running.value_ref(i).start_s)
    return total


def _index_of(hosts: List[HostId], on: HostId) -> Int:
    for i in range(len(hosts)):
        if hosts[i] == on:
            return i
    return -1


def _two_digits(n: Int) -> String:
    return ("0" if n < 10 else "") + String(n)


# Places a wave of `WAVE` compiles, the two classes in turn, over the hosts at a CPU slack of `slack_permille` above 1.0, from
# `NOW_MS`: each second the compiles that ran their `RUN_S` end, every `READ_EVERY_S` seconds each host reads what its compiles
# used over the window before, and every `PASS_EVERY_S` seconds one pass walks the queue and each compile it places starts at once.
def _wave(slack_permille: UInt32) raises -> _Wave:
    var names = names_of("a", "b", "c", "d", "e")
    var tables = Tables()
    var engine = engine_in(slack(slack_permille), CurveSettings(), names)
    var series = List[List[UInt16]]()
    for class_ in range(2):
        series.append(_series(class_))
        teach(engine.sizes, tables, _class_name(class_), 24, series[class_])
    var queue = List[JobRecord]()
    var records = OrderedMap[JobId, JobRecord]()
    var classes = OrderedMap[JobId, Int]()
    for n in range(WAVE):
        var record = queued_of(tables, "wave-" + _two_digits(n), _class_name(n % 2))
        records.insert(record.id.copy(), record.copy())
        classes.insert(record.id.copy(), n % 2)
        queue.append(record^)
    var hosts = List[HostId]()
    for name in names:
        hosts.append(host(name))
    var open = plain_open(names)
    var running = OrderedMap[JobId, _Job]()
    var used = List[UInt64]()
    var window = List[UInt64]()
    for _ in range(len(hosts)):
        used.append(0)
        window.append(0)
    var shown = _Wave(len(hosts))
    var first_s = NOW_MS // 1000
    var seq = UInt64(1)
    for on in hosts:
        heard(engine, on, Optional[NodeLoad](reading(seq, 0)), at(NOW_MS - READ_EVERY_S * 1000))
    for now_s in range(first_s, first_s + HORIZON_S):
        var now_ms = now_s * 1000
        var ended = List[JobId]()
        for i in range(len(running)):
            if now_s - running.value_ref(i).start_s >= RUN_S:
                ended.append(running.key_at(i))
        for id in ended:
            _ = running.remove(id)
            _ = engine.book.live.remove(id)
            job_failed(engine, id)
        if len(queue) == 0 and len(running) == 0:
            shown.done_s = Optional[UInt64](now_s - first_s)
            break
        if (now_s - first_s) % READ_EVERY_S == 0:
            seq += 1
            for i in range(len(hosts)):
                used[i] += window[i] // READ_EVERY_S
                window[i] = 0
                heard(engine, hosts[i], Optional[NodeLoad](reading(seq, used[i])), at(now_ms))
        if (now_s - first_s) % PASS_EVERY_S == 0:
            for on in hosts:
                heard(engine, on, Optional[NodeLoad](), at(now_ms))
            var walked = walk_jobs(engine, queue, open, at(now_ms))
            var refused = take_refused(engine)
            for on in hosts:
                shown.memory_refused += refused.count(on, RefusalKind.MemoryCurve)
            for decided in walked[0]:
                var record = records.get(decided.job).value().copy()
                var class_ = classes.get(decided.job).value()
                started(
                    engine,
                    decided.job,
                    record,
                    decided.host,
                    decided.booked.cpu_millis,
                    decided.booked.memory_bytes,
                    now_ms,
                )
                shown.booked.append(decided.booked.copy())
                shown.placed[_index_of(hosts, decided.host)] += 1
                running.insert(decided.job.copy(), _Job(class_, decided.host.copy(), now_s))
            var rest = List[JobRecord]()
            for job in queue:
                if not running.contains(job.id):
                    rest.append(job.copy())
            queue = rest^
            for i in range(len(hosts)):
                var count = 0
                for j in range(len(running)):
                    if running.value_ref(j).on == hosts[i]:
                        count += 1
                if count > shown.together[i]:
                    shown.together[i] = count
                var fullest = UInt64(0)
                for s in range(128):
                    var load = _load_at(series, running, hosts[i], now_s + UInt64(s))
                    if load > fullest:
                        fullest = load
                if fullest > shown.predicted[i]:
                    var said = String("second ", now_s - first_s, " with")
                    for j in range(len(running)):
                        if running.value_ref(j).on == hosts[i]:
                            said += " (" + _class_name(running.value_ref(j).class_) + ", " + String(now_s - running.value_ref(j).start_s) + ")"
                    shown.worst[i] = said^
                    shown.predicted[i] = fullest
        for i in range(len(hosts)):
            var load = _load_at(series, running, hosts[i], now_s)
            if load > shown.simulated[i]:
                shown.simulated[i] = load
            window[i] += load
    return shown^


def _per_host(a: Int, b: Int, c: Int, d: Int, e: Int) -> List[Int]:
    var out = List[Int]()
    out.append(a)
    out.append(b)
    out.append(c)
    out.append(d)
    out.append(e)
    return out^


def _texts(figures: List[UInt64]) -> List[String]:
    var out = List[String]()
    for figure in figures:
        out.append(String(figure))
    return out^


def _int_texts(figures: List[Int]) -> List[String]:
    var out = List[String]()
    for figure in figures:
        out.append(String(figure))
    return out^


def _loads(a: Int, b: Int, c: Int, d: Int, e: Int) -> List[String]:
    return _int_texts(_per_host(a, b, c, d, e))


# Asserts the wave: 30 compiles of a thread on every core, queued at once over five hosts of 88 cores, placed a pass every 2 s
# while each host reads its load every 5 s. Every compile is placed and has ended (within 276 s), 6, 5, 6, 6 and 7 of them on the
# five hosts, and some host ran three compiles at once (`a` and `e`), the others two: the curve packs. The most a host's compiles
# add up to at any offset after any pass (the predicted load, by the series their classes learned) is the most they used in any
# second (the simulated load), and it is never more than a core and a quarter over the host's 88 000 m (a curve host's limit, the
# CPU slack does not apply to it): 88 000 m on `b`, 89 000 m on `c` and `d` (a compile at its 88 cores and one at its first core)
# and 89 250 m on `a` and `e` (a compile at its 88 cores, one at its first core and one at a quarter core, 88 000 m + 1000 m + 250
# m). The excess is the reading's lag, which the signed correction of the sum (a reading below the jobs lowers it, fading over 62
# s) lets through: a reading is the mean of the 5 s before it, so a compile that enters its burst between two readings is read at
# one core, the correction lowers the sum by the 87 cores it is short of, and a compile that uses a core at first is placed beside
# the burst. No two bursts meet on a host. Every placement is stored with its class's flat number (a quarter of the host, 22 000
# m) and its memory booking, and none is refused for its memory: only the CPU curve changed.
def test_a_wave_of_compiles_on_every_core_is_placed_with_no_host_over_its_cores_by_more_than_a_core_and_a_quarter() raises:
    var shown = _wave(100)
    assert_true(Bool(shown.done_s), shown.text())
    assert_equal(shown.done_s.value(), UInt64(276))
    assert_texts(_int_texts(shown.placed), _int_texts(_per_host(6, 5, 6, 6, 7)))
    assert_texts(_int_texts(shown.together), _int_texts(_per_host(3, 2, 2, 2, 3)))
    var loads = _loads(89_250, 88_000, 89_000, 89_000, 89_250)
    assert_texts(_texts(shown.predicted), loads, String(" | ").join(shown.worst))
    assert_texts(_texts(shown.simulated), loads)
    assert_equal(shown.memory_refused, UInt64(0))
    var flat = True
    for booked in shown.booked:
        if not booked.is_shape() or booked.cpu_millis != 22_000:
            flat = False
    assert_true(flat, "every placement books its class's flat 22 000 m")


def _bursting(slack_permille: UInt32, names: List[String], mut tables: Tables) raises -> Engine:
    # Each of `names` running a compile of `compile-early` 10 s old (in its burst: the class's curve charges it 88 000 m for the
    # next 20 s), both classes taught.
    var engine = engine_in(slack(slack_permille), CurveSettings(), names)
    for class_ in range(2):
        teach(engine.sizes, tables, _class_name(class_), 24, _series(class_))
    var early = queued_of(tables, "model", "compile-early")
    for name in names:
        live(engine, name, name + "-running", 22_000, of(early), aged(10_000))
    return engine^


# Asserts that a job that names a tenth of a core is not placed beside a compile in its burst, at any CPU slack, and is placed
# where some host has room: host `a`, its compile charged 88 000 m, refuses the job as `cpu-curve` with 88 000 m counted, 100 m new
# and the 88 000 m limit (the compile's burst fills every core, and a curve host's limit is its cores, not its cores times the
# slack), at the default slack of 1.1 and at 1.0; with host `b`, which runs nothing, beside it, the job is placed on `b`.
def test_a_tenth_of_a_core_is_not_placed_beside_a_compiles_burst_that_fills_every_core() raises:
    var slacks = List[UInt32]()
    slacks.append(100)
    slacks.append(0)
    for permille in slacks:
        var label = "slack " + String(permille)
        var tables = Tables()
        var engine = _bursting(permille, names_of("a"), tables)
        var small = job_of(tables, "small", 100, MIB)
        var walked = walk(engine, jobs_of(small), names_of("a"), NOW_MS)
        assert_texts(walked.placed_text(), List[String](), label)
        assert_said(refusal(engine, "a", RefusalKind.CpuCurve), Optional[Said](Said("small", CORES, 100, CORES, 0, 0)), label)

    var tables = Tables()
    var engine = _bursting(100, names_of("a"), tables)
    host_up(engine, host("b"), shape(), at(0))
    var small = job_of(tables, "small", 100, MIB)
    var walked = walk(engine, jobs_of(small), names_of("a", "b"), NOW_MS)
    assert_texts(walked.placed_text(), names_of("small@b"))


def main() raises:
    test_a_wave_of_compiles_on_every_core_is_placed_with_no_host_over_its_cores_by_more_than_a_core_and_a_quarter()
    test_a_tenth_of_a_core_is_not_placed_beside_a_compiles_burst_that_fills_every_core()
    print("test_curve_wave: PASS")
