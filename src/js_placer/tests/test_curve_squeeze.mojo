# =============================================================================
# test_curve_squeeze.mojo: a class whose runs were recorded on a host over its
# cores: what it books once the engine has heard the host's readings over those
# runs, and a burst of its jobs placed over five hosts. Hosts of 88 cores,
# walked at farm times the test sets.
#
# The port of crates/js-sched-placer/src/curve_squeeze_tests.rs: the tests
# a_class_whose_runs_ran_on_a_host_over_its_cores_books_what_they_asked,
# a_run_at_all_of_its_hosts_cores_on_a_host_twice_over_is_learned_at_them_and_leaves_room,
# a_burst_of_a_class_learned_on_a_host_over_its_cores_keeps_every_host_within_its_cores and
# a_burst_of_a_class_learned_without_a_reading_overbooks_a_host_until_a_reading_shows_it.
#
# Differences from the Rust tests: `Heard` is three `UInt8` constants; the
# figures of a burst are lists indexed by host (`a` to `e`); the curves a test
# compares are lists of figures compared as text.
#
# Catches a class taught the share its host gave its runs, a squeeze read from a
# host the engine no longer knows, a memory profile changed by the CPU's squeeze,
# a run learned above its host's cores, and a class taught what a full host gave
# its runs.
# =============================================================================

from js_jobs import JobId, JobRecord
from js_placer.curves import CurveSettings
from js_placer.engine import Engine
from js_placer.engine_hosts import heard, host_gone
from js_placer.engine_jobs import job_failed
from js_placer.engine_walk import walk_jobs
from js_placer.sizes_base import bounds_of, key_of
from js_placer.sizes_mean import mean_keys_of
from js_placer.sizes_mean_on import set_bounds
from js_placer.sizes_observe_on import observe
from js_placer.sizes_profile_ahead import CurveCache, Resource
from js_placer.sizes_profile_ahead_on import ahead_of
from js_placer.sizes_profile_on import memory_charge_of
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_burst import slack, text_of
from js_placer.testing_curve_room import (
    GIB,
    NOW_MS,
    assert_texts,
    busy_until,
    engine_in,
    figures,
    names_of,
    plain_open,
    spec_of_class,
)
from js_placer.testing_curve_scene import Running, started
from js_placer.testing_curves import queued_of, queued_spec, run_booking, series_run
from js_placer.testing_sizes import capacity
from js_sched.ordered import OrderedMap
from js_sizing import Key
from js_types import HostId, MemorySeries
from js_types.sched import Resources as SchedResources
from js_types.sched.usage import NodeLoad
from std.testing import assert_equal, assert_true

comptime CORES: UInt64 = 88_000
"""The cores of a host of the tests, in millicores."""
comptime LIMIT: UInt64 = CORES
"""The limit of a curve host of the tests: its cores."""
comptime ASKS_MILLIS: UInt64 = 8_000
"""What a job of the class asks while it runs, with room for it, in millicores: 8 cores for `RUN_S` seconds."""
comptime RUN_S: UInt64 = 30
"""How long a job of the class runs with room for it, in seconds."""
comptime GOT: UInt16 = 80
"""What a job of the class got on a host whose readings showed 140.8 cores demanded of its 88 (88 busy, some task waiting for a CPU 60% of the time, a squeeze of 1.6): 5 cores (80 sixteenths), for 48 s, the same work."""
comptime SQUEEZED_S: Int = 48
"""How long a job of the class ran on that host, in seconds."""
comptime TAUGHT: Int = 24
"""The runs the class is taught."""
comptime OVER: UInt8 = 0
"""`Heard`: a reading at the start and the end of each run, the host over its cores by 1.6."""
comptime NOT: UInt8 = 1
"""`Heard`: no reading, the engine does not know how full the host was."""
comptime GONE: UInt8 = 2
"""`Heard`: the readings, then the host forgotten before the runs are learned."""


def _heard_name(how: UInt8) -> String:
    if how == OVER:
        return "Over"
    if how == NOT:
        return "Not"
    return "Gone"


struct _Agent(Copyable, Movable):
    # A host's agent: its counters, which each reading carries forward.
    var seq: UInt64
    var mono_usec: UInt64
    var cpu_usec: UInt64
    var waited_usec: UInt64

    def __init__(out self):
        # An agent whose pressure counter has started (a counter at 0 reads as none).
        self.seq = 1
        self.mono_usec = 1_000_000
        self.cpu_usec = 0
        self.waited_usec = 1_000

    def load(self) -> NodeLoad:
        # The reading its counters make now.
        var out = NodeLoad.default()
        out.seq = self.seq
        out.mono_usec = self.mono_usec
        out.cpu_usage_usec = self.cpu_usec
        out.cpu_pressure_some_total_usec = self.waited_usec
        out.memory_working_set_bytes = GIB
        return out^

    def after(mut self, ms: UInt64, asked: UInt64) -> NodeLoad:
        # The reading after `ms` more milliseconds in which the host's jobs asked `asked` millicores: busy at most its cores, and
        # some task waiting for a CPU the share of the time that makes the demand the readings count what they asked.
        var busy = min(asked, CORES)
        var waited = (asked - busy) * 1_000 // max(busy, UInt64(1))
        self.seq += 1
        self.mono_usec += ms * 1_000
        self.cpu_usec += busy * ms
        self.waited_usec += ms * waited
        return self.load()


def _now_ms(tables: Tables) -> UInt64:
    # The store's clock, in milliseconds.
    return tables.clock.now_ns() // 1_000_000


struct _Taught(Movable):
    # The key of the class and the agent of host `a`, its counters as the last reading left them.
    var key: Key
    var agent: _Agent

    def __init__(out self, var key: Key, var agent: _Agent):
        self.key = key^
        self.agent = agent^


def _two_digits(n: Int) -> String:
    return ("0" if n < 10 else "") + String(n)


# Teaches the engine's history `TAUGHT` runs of the class `elastic` that ran on host `a` one after another, each `GOT` for
# `SQUEEZED_S` seconds, with a memory series of 1 GiB throughout, the host heard as `how` says; answers the key of the class and
# the agent of host `a`, its counters as the last reading left them.
def _teach_squeezed(mut engine: Engine, mut tables: Tables, how: UInt8) raises -> _Taught:
    var agent = _Agent()
    var points = busy_until(SQUEEZED_S, GOT, SQUEEZED_S)
    var from_ = _now_ms(tables)
    if how != NOT:
        heard(engine, host("a"), Optional[NodeLoad](agent.load()), at(from_))
    var jobs = List[JobRecord]()
    for n in range(TAUGHT):
        var job = series_run(tables, "elastic-" + _two_digits(n), "elastic", points, 2)
        var run_usec = job.result.value().cpu_series.value().run_usec
        var held = List[UInt32]()
        for _ in range(SQUEEZED_S // 2):
            held.append(1_024)
        var memory = MemorySeries.new(2, held^, run_usec, False)
        assert_true(Bool(memory), "a memory series that is well formed")
        job.result.value().memory_series = Optional[MemorySeries](memory.take())
        var to = _now_ms(tables)
        if how != NOT:
            var asked = CORES * 1_600 // 1_000
            heard(engine, host("a"), Optional[NodeLoad](agent.after(to - from_, asked)), at(to))
        jobs.append(job^)
        from_ = to
    if how == GONE:
        host_gone(engine, host("a"))
    for job in jobs:
        assert_true(observe(engine.sizes, job, run_booking()), String(job.id.as_str()))
    var key = key_of(queued_of(tables, "next", "elastic"))
    return _Taught(key^, agent^)


def _curve_at(
    mut engine: Engine, mut tables: Tables, class_: String, cores: UInt64, at_ms: List[UInt64]
) raises -> List[String]:
    # The CPU curve of the class `class_` that `engine` reads for a job of age 0 at `NOW_MS`, with a largest host of `cores`
    # millicores, at the offsets `at_ms` from its start.
    var keys = mean_keys_of(queued_of(tables, "probe", class_))
    var capacities = List[SchedResources]()
    capacities.append(capacity(cores, 256 * GIB))
    set_bounds(engine.sizes, bounds_of(capacities))
    var cache = CurveCache()
    var ahead = ahead_of(engine.sizes, keys, Resource.Cpu, 0, at(NOW_MS), cache)
    assert_true(Bool(ahead), "bounds are known")
    assert_true(Bool(ahead.value().curve), "a curve")
    var out = List[String]()
    for ms in at_ms:
        out.append(String(ahead.value().curve.value().value_at(ms)))
    return out^


def _ms(*values: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for value in values:
        out.append(UInt64(value))
    return out^


struct _Curves(Movable):
    var cpu: List[String]
    var charged: List[String]

    def __init__(out self, var cpu: List[String], var charged: List[String]):
        self.cpu = cpu^
        self.charged = charged^


def _curve_of(how: UInt8) raises -> _Curves:
    var tables = Tables()
    var engine = engine_in(slack(100), CurveSettings(), names_of("a"))
    var taught = _teach_squeezed(engine, tables, how)
    var cpu = _curve_at(engine, tables, "elastic", CORES, _ms(0, 29_999, 30_000, 47_999, 48_000))
    var memory = memory_charge_of(engine.sizes, taught.key, 2 * GIB, at(NOW_MS))
    assert_true(Bool(memory), "one")
    var charged = List[String]()
    var slots = List[Int]()
    slots.append(0)
    slots.append(14)
    slots.append(15)
    slots.append(23)
    slots.append(24)
    for slot in slots:
        charged.append(String(memory.value().charge(0, slot)))
    return _Curves(cpu^, charged^)


# Asserts what a class whose every run was recorded on a host over its cores by 1.6 books: heard over those runs, its CPU curve
# books what each run asked, 8 cores, for the 30 s the runs would have lasted with room (nothing after: a job older than that is
# carried flat by its class's mean, as any job past its runs is); not heard, or heard by a host forgotten before its runs were
# learned, it books what each run got, 5 cores, over 48 s. Its memory curve is the same either way: the 1 GiB of each run over its
# 48 s as recorded.
def test_a_class_whose_runs_ran_on_a_host_over_its_cores_books_what_they_asked() raises:
    var over = _curve_of(OVER)
    assert_texts(over.cpu, figures(Int(ASKS_MILLIS), Int(ASKS_MILLIS), 0, 0, 0))
    var hows = List[UInt8]()
    hows.append(NOT)
    hows.append(GONE)
    for how in hows:
        var got = _curve_of(how)
        assert_texts(got.cpu, figures(5_000, 5_000, 5_000, 5_000, 0), _heard_name(how))
        assert_texts(got.charged, over.charged, _heard_name(how))
    assert_equal(over.charged[0], over.charged[3], "1 GiB over the 48 s recorded")


comptime ALL: UInt16 = 1_408
"""All 88 cores of a host of the tests, in sixteenths of a core."""
comptime FULL_S: Int = 40
"""How long a run of the class `full` ran, at all of its host's cores, in seconds."""


def _teach_full(mut engine: Engine, mut tables: Tables) raises -> _Agent:
    # Teaches the engine's history `TAUGHT` runs of the class `full` that ran on host `a` one after another, each at all 88 cores
    # for `FULL_S` seconds, while the host's readings showed it twice over its cores (88 busy and some task waiting for a CPU all
    # the time, 176 cores demanded); answers the agent of host `a`.
    var agent = _Agent()
    var points = busy_until(FULL_S, ALL, FULL_S)
    var from_ = _now_ms(tables)
    heard(engine, host("a"), Optional[NodeLoad](agent.load()), at(from_))
    var jobs = List[JobRecord]()
    for n in range(TAUGHT):
        var job = series_run(tables, "full-" + _two_digits(n), "full", points, 2)
        var to = _now_ms(tables)
        heard(engine, host("a"), Optional[NodeLoad](agent.after(to - from_, 2 * CORES)), at(to))
        jobs.append(job^)
        from_ = to
    for job in jobs:
        assert_true(observe(engine.sizes, job, run_booking()), String(job.id.as_str()))
    return agent^


# Asserts what a class whose every run used all 88 cores of a host twice over its cores learns, and that its jobs leave room. The
# runs got every core they could use, so the class learns them as recorded: with a largest host of 704 cores (so that a point may
# book up to its 704 cores and the curve shows what was learned) its curve is the 88 cores for its 40 s and nothing after; read at
# the squeeze with no ceiling it peaked at 176 cores, more than the host the runs ran on has. Then, with the farm's hosts of 88
# cores, host `a` holds a job of the class that has just started and host `b` nothing, both read idle: a queued job of the class
# and, behind it, a job of 0.1 core are both placed (each slot booked is held to the host's cores, so this placement holds with or
# without the ceiling; it guards that a class learned at every core still places).
def test_a_run_at_all_of_its_hosts_cores_on_a_host_twice_over_is_learned_at_them_and_leaves_room() raises:
    var tables = Tables()
    var engine = engine_in(slack(100), CurveSettings(), names_of("a", "b"))
    var agent_a = _teach_full(engine, tables)
    var shape = _curve_at(engine, tables, "full", 8 * CORES, _ms(0, 39_999, 40_000))
    assert_texts(shape, figures(Int(CORES), Int(CORES), 0))

    var running = queued_of(tables, "running-full", "full")
    var start_ms = NOW_MS - 10_000
    var booking = run_booking()
    started(engine, running.id, running, host("a"), booking.cpu_millis, booking.memory_bytes, start_ms)
    var agent_b = _Agent()
    heard(engine, host("a"), Optional[NodeLoad](agent_a.after(5_000, 0)), at(NOW_MS - 5_000))
    heard(engine, host("a"), Optional[NodeLoad](agent_a.after(5_000, 0)), at(NOW_MS))
    heard(engine, host("b"), Optional[NodeLoad](agent_b.after(5_000, 0)), at(NOW_MS - 5_000))
    heard(engine, host("b"), Optional[NodeLoad](agent_b.after(5_000, 0)), at(NOW_MS))
    var next = queued_of(tables, "next-full", "full")
    var small = queued_spec(tables, "small", spec_of_class("small", 100, GIB))
    var queue = List[JobRecord]()
    queue.append(next^)
    queue.append(small^)
    var walked = walk_jobs(engine, queue, plain_open(names_of("a", "b")), at(NOW_MS))
    var placed = List[String]()
    for decided in walked[0]:
        placed.append(String(decided.job.as_str()))
    # Sorted: "next-full" before "small".
    if len(placed) == 2 and placed[0] > placed[1]:
        var swap = placed[0]
        placed[0] = placed[1]
        placed[1] = swap
    var waiting = List[String]()
    for w in walked[1]:
        waiting.append(String(w.job.as_str()))
    assert_texts(placed, names_of("next-full", "small"), "waiting: " + String(", ").join(waiting))


comptime BURST: Int = 200
"""The jobs of the burst."""
comptime READ_EVERY_S: UInt64 = 5
"""Seconds between two readings of a host."""
comptime HORIZON_S: UInt64 = 900
"""The most seconds the burst is given to place and run every job."""


struct _Burst(Movable):
    # What the burst showed: per host (`a` to `e`), the most its sum reached at any offset after any pass (the predicted load) and
    # the most its jobs asked in any second (the simulated load), the jobs placed in all, and the second the last job ended, when
    # all ended.
    var predicted: List[UInt64]
    var simulated: List[UInt64]
    var placed: Int
    var done_s: Optional[UInt64]

    def __init__(out self, hosts: Int):
        self.predicted = List[UInt64]()
        self.simulated = List[UInt64]()
        for _ in range(hosts):
            self.predicted.append(0)
            self.simulated.append(0)
        self.placed = 0
        self.done_s = Optional[UInt64]()

    def text(self) -> String:
        return String("done_s=", self.done_s.or_else(0), " placed=", self.placed, " predicted=", text_of(self.predicted), " simulated=", text_of(self.simulated))


def _index_of(hosts: List[HostId], on: HostId) -> Int:
    for i in range(len(hosts)):
        if hosts[i] == on:
            return i
    return -1


# Places a burst of `BURST` jobs of the class `_teach_squeezed` taught as `how` says over the hosts at the default CPU slack,
# second by second from `NOW_MS`: each second the jobs that ran `RUN_S` seconds end, every `READ_EVERY_S` seconds each host reads
# what its jobs asked over the window before (busy at most its cores, the rest waiting for a CPU), then one pass walks the queue
# and each job it places starts at once and asks `ASKS_MILLIS` while it runs.
def _burst(how: UInt8) raises -> _Burst:
    var names = names_of("a", "b", "c", "d", "e")
    var tables = Tables()
    var engine = engine_in(slack(100), CurveSettings(), names)
    var taught = _teach_squeezed(engine, tables, how)
    var queue = List[JobRecord]()
    var records = OrderedMap[JobId, JobRecord]()
    for n in range(BURST):
        var number = String(n)
        if n < 10:
            var joined = "00" + number
            number = joined^
        elif n < 100:
            var joined = "0" + number
            number = joined^
        var record = queued_of(tables, "burst-" + number, "elastic")
        records.insert(record.id.copy(), record.copy())
        queue.append(record^)
    var hosts = List[HostId]()
    for name in names:
        hosts.append(host(name))
    var open = plain_open(names)
    var agents = List[_Agent]()
    for _ in range(len(hosts)):
        agents.append(_Agent())
    agents[0] = taught.agent.copy()
    var running = OrderedMap[JobId, Running]()
    var window = List[UInt64]()
    for _ in range(len(hosts)):
        window.append(0)
    var shown = _Burst(len(hosts))
    var first_s = NOW_MS // 1000
    var before = NOW_MS - READ_EVERY_S * 1000
    for i in range(len(hosts)):
        heard(engine, hosts[i], Optional[NodeLoad](agents[i].after(1_000, 0)), at(before))
    for now_s in range(first_s, first_s + HORIZON_S):
        var now_ms = now_s * 1000
        var ended = List[JobId]()
        for i in range(len(running)):
            if now_s - running.value_ref(i).start_ms // 1000 >= RUN_S:
                ended.append(running.key_at(i))
        for job in ended:
            _ = running.remove(job)
            _ = engine.book.live.remove(job)
            job_failed(engine, job)
        if len(queue) == 0 and len(running) == 0:
            shown.done_s = Optional[UInt64](now_s - first_s)
            break
        if (now_s - first_s) % READ_EVERY_S == 0:
            for i in range(len(hosts)):
                var asked = window[i] // READ_EVERY_S
                window[i] = 0
                heard(engine, hosts[i], Optional[NodeLoad](agents[i].after(READ_EVERY_S * 1000, asked)), at(now_ms))
        for on in hosts:
            heard(engine, on, Optional[NodeLoad](), at(now_ms))
        var walked = walk_jobs(engine, queue, open, at(now_ms))
        for decided in walked[0]:
            var record = records.get(decided.job).value().copy()
            started(
                engine, decided.job, record, decided.host, decided.booked.cpu_millis, decided.booked.memory_bytes, now_ms
            )
            shown.placed += 1
            running.insert(decided.job.copy(), Running(decided.host.copy(), now_ms))
        var rest = List[JobRecord]()
        for job in queue:
            if not running.contains(job.id):
                rest.append(job.copy())
        queue = rest^
        for i in range(len(hosts)):
            var charges = UInt64(0)
            for k in range(len(engine.book.tables)):
                if engine.book.tables.key_at(k) == hosts[i]:
                    charges = engine.book.tables.value_ref(k).peak().total
            var jobs = UInt64(0)
            for j in range(len(running)):
                if running.value_ref(j).on == hosts[i]:
                    jobs += 1
            var asked = jobs * ASKS_MILLIS
            if charges > shown.predicted[i]:
                shown.predicted[i] = charges
            if asked > shown.simulated[i]:
                shown.simulated[i] = asked
            window[i] += asked
    return shown^


# Asserts the burst when the class was learned over a host that was heard: 200 jobs that each ask 8 cores for 30 s, of a class
# whose every run was recorded on a host over its cores (5 cores for 48 s), queued at once over five hosts of 88 cores. With the
# host's readings heard over those runs, the class books what its runs asked: no host's sum reaches more than its 88 000 m at any
# offset after any pass (the predicted load), no host's jobs ask more than that in any second (the simulated load), every job is
# placed and has ended, and on every host the prediction is what its jobs asked at its fullest: 11 jobs, 88 000 m.
def test_a_burst_of_a_class_learned_on_a_host_over_its_cores_keeps_every_host_within_its_cores() raises:
    var shown = _burst(OVER)
    assert_true(Bool(shown.done_s), shown.text())
    assert_equal(shown.placed, BURST)
    for i in range(len(shown.predicted)):
        var label = "host " + String(i) + ": " + shown.text()
        assert_true(shown.predicted[i] <= LIMIT, label)
        assert_true(shown.simulated[i] <= LIMIT, label)
        assert_equal(shown.predicted[i], UInt64(88_000), label)
        assert_equal(shown.simulated[i], UInt64(88_000), label)


# Asserts the burst when the class was learned over a host that was never heard (or was forgotten before its runs were learned):
# the same 200 jobs, the class learned as recorded, so each job is booked 5 cores. A host's sum holds what is booked until a
# reading shows more (the placed and not yet started jobs are terms at age 0, and no bound of its own holds back a pass that has
# no reading), so a pass places 17 of them (85 000 m of the 88 000 m) on each host, and its jobs then ask 136 000 m, 155 percent of
# its cores: the first reading after the placement shows it, 88 000 m busy and 545 thousandths of that waiting, so the host's sum
# is 135 960 m, and nothing more is placed on it until it falls. The predicted load is that figure and the simulated load the 17 x
# 8000 m, and every job is placed and has ended. This is the overbooking a class taught by the share its host gave its runs makes
# before any reading: the test records it, and what the readings do after it.
def test_a_burst_of_a_class_learned_without_a_reading_overbooks_a_host_until_a_reading_shows_it() raises:
    var shown = _burst(NOT)
    assert_true(Bool(shown.done_s), shown.text())
    assert_equal(shown.placed, BURST)
    for i in range(len(shown.predicted)):
        var label = "host " + String(i) + ": " + shown.text()
        assert_equal(shown.predicted[i], UInt64(135_960), label)
        assert_equal(shown.simulated[i], UInt64(136_000), label)


def main() raises:
    test_a_class_whose_runs_ran_on_a_host_over_its_cores_books_what_they_asked()
    test_a_run_at_all_of_its_hosts_cores_on_a_host_twice_over_is_learned_at_them_and_leaves_room()
    test_a_burst_of_a_class_learned_on_a_host_over_its_cores_keeps_every_host_within_its_cores()
    test_a_burst_of_a_class_learned_without_a_reading_overbooks_a_host_until_a_reading_shows_it()
    print("test_curve_squeeze: PASS")
