# =============================================================================
# test_sizes_profile_demand.mojo: how far over its cores a host's readings
# showed it, and the series a class learns of a run its host squeezed. Hosts of
# 88 cores; every clock is the test's.
#
# Ported from crates/js-sched-placer/src/sizes_profile_demand_tests.rs
# All eleven tests of that file are here.
#
# Differences from the Rust code:
#   - `Read`, `Window` and `Squeeze` are built by keyword (`Read(granularity_secs=
#     ..., points=..., run_usec=..., partial=False)`) and `Read` is compared
#     with `==`.
#   - `Option<(u64, u64)>` of `check_line` is the three arguments `heard`,
#     `busy` and `waited`.
#   - The check line is read from the `PlaceLog` of the history
#     (`checked(log)`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.sizes_base import millis
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import freed_run
from js_placer.sizes_profile_demand import (
    MOST_PERMILLE,
    MOST_WINDOWS,
    ONE,
    Squeeze,
    Squeezes,
    Window,
    permille,
    squeeze,
)
from js_placer.sizes_profile_demand_on import host_read
from js_placer.sizes_profile_read import Read
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import series_run
from js_placer.testing_profile import bk, checked, sizes_with
from js_sizing import CPU_UNIT, Profile, RunSeries
from js_types.sched.usage import NodeLoad

# The cores of a host of the tests, in millicores.
comptime CORES: UInt64 = 88_000
# 88 cores, in sixteenths of a core: every core of a host of the tests.
comptime ALL: UInt32 = 1_408


def _u16s(value: UInt16, count: Int) -> List[UInt16]:
    var out = List[UInt16]()
    for _ in range(count):
        out.append(value)
    return out^


def _u32s(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


# A host's agent: its counters, which each reading carries forward.
struct _Agent(Movable):
    var seq: UInt64
    var mono_usec: UInt64
    var cpu_usec: UInt64
    var waited_usec: UInt64

    # An agent whose pressure counter has started (a counter at 0 reads as none).
    def __init__(out self):
        self.seq = 1
        self.mono_usec = 1_000_000
        self.cpu_usec = 0
        self.waited_usec = 1_000

    # The reading its counters make now.
    def load(self) -> NodeLoad:
        var load = NodeLoad.default()
        load.seq = self.seq
        load.mono_usec = self.mono_usec
        load.cpu_usage_usec = self.cpu_usec
        load.cpu_pressure_some_total_usec = self.waited_usec
        return load^

    # The reading after `ms` more milliseconds in which the host was `busy` millicores busy and
    # some task waited for a CPU `waited` thousandths of the time.
    def after(mut self, ms: UInt64, busy: UInt64, waited: UInt64) -> NodeLoad:
        self.seq += 1
        self.mono_usec += ms * 1_000
        self.cpu_usec += busy * ms
        self.waited_usec += ms * waited
        return self.load()


# A series of `points` at `granularity_secs` seconds a point over `run_usec` microseconds.
def _read(points: List[UInt32], granularity_secs: UInt32, run_usec: UInt64) -> Read:
    return Read(
        granularity_secs=granularity_secs,
        points=points.copy(),
        run_usec=run_usec,
        partial=False,
    )


# `n` points of `value`, then `m` of `then`.
def _steps(n: Int, value: UInt32, m: Int, then: UInt32) -> List[UInt32]:
    var points = _u32s(value, n)
    points.extend(_u32s(then, m))
    return points^


# The CPU a series holds, in sixteenths of a core-millisecond: each point over the
# milliseconds it covers, the last over what is left of the run.
def _work(read: Read) -> UInt64:
    var g = UInt64(read.granularity_secs) * 1_000
    var run_ms = read.run_usec // 1_000
    var total: UInt64 = 0
    for i in range(len(read.points)):
        var from_ms = UInt64(i) * g
        var to_ms = from_ms + g
        if run_ms < to_ms:
            to_ms = run_ms
        total += UInt64(read.points[i]) * (to_ms - from_ms)
    return total


# The windows `squeezes` keeps of `on`.
def _windows(squeezes: Squeezes, on: String) raises -> List[Window]:
    var kept = squeezes.hosts.get(host(on))
    var out = List[Window]()
    if kept:
        var windows = kept.value().windows.copy()
        for i in range(len(windows)):
            out.append(windows[i])
    return out^


def _assert_window(window: Window, from_ms: UInt64, to_ms: UInt64, permille: UInt64) raises:
    assert_equal(window.from_ms, from_ms)
    assert_equal(window.to_ms, to_ms)
    assert_equal(window.permille, permille)


def _abs_diff(a: UInt64, b: UInt64) -> UInt64:
    if a > b:
        return a - b
    return b - a


# Asserts the series a run its host squeezed throughout by 1.6 is learned as: a job that asks
# 32 cores for 10 s and then 2 cores for 30 s, on a host whose readings show 140.8 cores
# demanded of its 88 (88 busy, and some task waiting for a CPU 60% of the time), got 20 cores
# for 16 s and 1.25 cores for 48 s; read back, it is its 32 cores for 10 s and 2 cores for 30 s
# again, a run of 40 s, its CPU the same. Catches a run learned as its host gave it (the
# squeezed burst and the longer run), one scaled up and not shortened (it books 32 cores for
# 16 s, more CPU than the run did), and one shortened and not scaled.
def test_a_run_its_host_squeezed_is_learned_as_it_would_have_run_with_room() raises:
    var squeezes = Squeezes()
    var agent = _Agent()
    squeezes.heard(host("a"), agent.load(), CORES, at(10_000))
    squeezes.heard(host("a"), agent.after(64_000, CORES, 600), CORES, at(74_000))
    var kept = _windows(squeezes, "a")
    assert_equal(len(kept), 1)
    _assert_window(kept[0], 10_000, 74_000, 1_600)
    var sq = Squeeze(start_ms=10_000, cores=CORES, windows=_windows(squeezes, "a"))
    var got = _read(_steps(16, 320, 48, 20), 1, 64_000_000)
    var asked = sq.demand(got)
    assert_true(Bool(asked), "its host squeezed it")
    assert_true(asked.value() == _read(_steps(10, 512, 30, 32), 1, 40_000_000))
    assert_equal(_work(asked.value()), _work(got))


# Asserts that a run is learned as recorded when its host's readings show it at or under its
# cores: 80 cores busy with none waiting, 88 busy with none waiting (the boundary), and 80 busy
# with some task waiting 10% of the time (88 demanded) each keep a window of 1, and a run in
# them is not changed. Catches a squeeze read from busy cores alone above 1 or below it, and a
# run on a host with room learned as other than recorded.
def test_a_host_at_or_under_its_cores_squeezes_no_run() raises:
    var squeezes = Squeezes()
    var agent = _Agent()
    squeezes.heard(host("a"), agent.load(), CORES, at(0))
    var busy = List[UInt64]()
    busy.append(80_000)
    busy.append(CORES)
    busy.append(80_000)
    var waited = List[UInt64]()
    waited.append(0)
    waited.append(0)
    waited.append(100)
    for n in range(3):
        var to = UInt64(n + 1) * 5_000
        squeezes.heard(host("a"), agent.after(5_000, busy[n], waited[n]), CORES, at(to))
    var kept = _windows(squeezes, "a")
    assert_equal(len(kept), 3)
    for n in range(3):
        assert_equal(kept[n].permille, UInt64(ONE))
    var sq = Squeeze(start_ms=0, cores=CORES, windows=kept^)
    var got = _read(_steps(5, 320, 10, 20), 1, 15_000_000)
    assert_false(Bool(sq.demand(got)))


# Asserts the bounds of a squeeze: 88 cores busy and some task waiting all the time is 2 (the
# most the demand counts of busy cores), demand of three times the cores is held at 2, a host of
# no cores reads 1, and a demand under the cores reads 1. Catches a squeeze that is not held,
# and one that divides by no cores.
def test_a_squeeze_is_held_between_one_and_two() raises:
    assert_equal(squeeze(176_000, CORES), UInt64(MOST_PERMILLE))
    assert_equal(squeeze(264_000, CORES), UInt64(MOST_PERMILLE))
    assert_equal(squeeze(132_000, CORES), 1_500)
    assert_equal(squeeze(132_000, 0), UInt64(ONE))
    assert_equal(squeeze(44_000, CORES), UInt64(ONE))


# Asserts that only the seconds a window over the cores covers are changed: a run of 64 s
# whose first 16 s were squeezed by 1.6 and whose last 48 s no window covers (the host was not
# heard then) is learned as 32 cores for 10 s, then its 48 s at 1.25 cores as recorded, a run
# of 58 s; and a point half in a window of 2 and half in none is read at 1.5, the mean of its
# seconds. Catches a squeeze spread over the whole run, and a second no window covers read at
# the squeeze of its neighbours.
def test_seconds_no_window_covers_are_learned_as_recorded() raises:
    var first = List[Window]()
    first.append(Window(from_ms=0, to_ms=16_000, permille=1_600))
    var sq = Squeeze(start_ms=0, cores=CORES, windows=first^)
    var got = _read(_steps(16, 320, 48, 20), 1, 64_000_000)
    var asked = sq.demand(got)
    assert_true(Bool(asked), "squeezed at its start")
    assert_true(asked.value() == _read(_steps(10, 512, 48, 20), 1, 58_000_000))
    assert_equal(_work(asked.value()), _work(got))

    var half = List[Window]()
    half.append(Window(from_ms=1_000, to_ms=3_000, permille=UInt64(MOST_PERMILLE)))
    var halved = Squeeze(start_ms=0, cores=CORES, windows=half^)
    assert_equal(halved.over(0, 2), 1_500)
    assert_equal(halved.over(2, 2), 1_500)
    assert_equal(halved.over(4, 2), UInt64(ONE))


# Asserts a coarse series is put back on its own granularity: eight points of 2 s at 10 cores
# over a run of 15 s (its last point covers 1 s), squeezed by 2 throughout, is learned as four
# points of 2 s at 20 cores over 7.5 s (its last point covering 1.5 s), its CPU the same.
# Catches points put back on seconds, and a last point read over a whole point.
def test_a_coarse_series_is_put_back_on_its_own_granularity() raises:
    var windows = List[Window]()
    windows.append(Window(from_ms=0, to_ms=15_000, permille=UInt64(MOST_PERMILLE)))
    var sq = Squeeze(start_ms=0, cores=CORES, windows=windows^)
    var got = _read(_u32s(160, 8), 2, 15_000_000)
    var asked = sq.demand(got)
    assert_true(Bool(asked), "squeezed")
    assert_true(asked.value() == _read(_u32s(320, 4), 2, 7_500_000))
    assert_equal(_work(asked.value()), _work(got))


# Asserts which readings make a window and how long a host keeps them: a host's first reading
# makes none; a reading whose sequence does not move on (its agent restarted) makes none and is
# the base of the next; windows ending an hour before the newest go; at most `MOST_WINDOWS`
# are kept, the oldest going first; another host's readings make windows of its own; and a host
# forgotten keeps none. Catches a window across an agent's restart, a history that grows without
# end, and one host's readings read as another's.
def test_a_host_keeps_its_windows_for_an_hour_and_no_more_than_the_most() raises:
    var squeezes = Squeezes()
    var agent = _Agent()
    squeezes.heard(host("a"), agent.load(), CORES, at(0))
    assert_equal(len(_windows(squeezes, "a")), 0)
    var restarted = agent.load()
    restarted.seq = 1
    squeezes.heard(host("a"), restarted, CORES, at(5_000))
    assert_equal(len(_windows(squeezes, "a")), 0, "no window across a restart")
    agent = _Agent()
    squeezes.heard(host("a"), agent.after(5_000, CORES, 500), CORES, at(10_000))
    var kept_a = _windows(squeezes, "a")
    assert_equal(len(kept_a), 1)
    _assert_window(kept_a[0], 5_000, 10_000, 1_500)
    var b = _Agent()
    squeezes.heard(host("b"), b.load(), CORES, at(0))
    squeezes.heard(host("b"), b.after(10_000, 44_000, 0), CORES, at(10_000))
    assert_equal(len(_windows(squeezes, "b")), 1)
    assert_equal(len(_windows(squeezes, "a")), 1)

    # An hour and a millisecond after the first window ended, it goes.
    var later: UInt64 = 10_000 + 3_600_001
    squeezes.heard(host("a"), agent.after(5_000, CORES, 0), CORES, at(later))
    var after_hour = _windows(squeezes, "a")
    assert_equal(len(after_hour), 1)
    _assert_window(after_hour[0], 10_000, later, UInt64(ONE))

    var now = later
    for _ in range(Int(MOST_WINDOWS) + 3):
        now += 100
        squeezes.heard(host("a"), agent.after(100, CORES, 0), CORES, at(now))
    var kept = _windows(squeezes, "a")
    assert_equal(len(kept), Int(MOST_WINDOWS))
    assert_equal(kept[0].from_ms, later + 300)
    assert_equal(kept[Int(MOST_WINDOWS) - 1].to_ms, now)

    squeezes.forget(host("a"))
    assert_equal(len(_windows(squeezes, "a")), 0)
    assert_equal(len(_windows(squeezes, "b")), 1)


# A window from 0 to `to_ms` at a squeeze of 2.
def _doubled(to_ms: UInt64) -> List[Window]:
    var out = List[Window]()
    out.append(Window(from_ms=0, to_ms=to_ms, permille=UInt64(MOST_PERMILLE)))
    return out^


# Asserts that no point is learned above its host's cores: a run recorded at all 88 cores for
# 40 s on a host twice over its cores got every core it could use, and is learned as recorded;
# a run at 60 cores for 30 s is read at the squeeze that brings it to the 88 cores, not at 120,
# over the seconds that hold its work (30 s x 60 cores over 88, 20.46 s, every point at the 88
# cores); and a run at 88 cores for 10 s then 2 cores for 30 s keeps its burst and has its tail
# read at 4 cores over 15 s.
# Catches a point times the squeeze with no ceiling (176 cores, twice any host), a ceiling that
# drops the CPU the run did, and a ceiling applied to the whole run where one point reached it.
def test_a_point_is_never_learned_above_its_hosts_cores() raises:
    var sq = Squeeze(start_ms=0, cores=CORES, windows=_doubled(64_000))
    var full = _read(_u32s(ALL, 40), 1, 40_000_000)
    assert_equal(sq.held(UInt64(ALL), UInt64(MOST_PERMILLE)), UInt64(ONE))
    assert_false(Bool(sq.demand(full)), "all of the host is all it asked")

    var sixty = _read(_u32s(960, 30), 1, 30_000_000)
    var asked = sq.demand(sixty)
    assert_true(Bool(asked), "squeezed below its cores")
    var squeezed = asked.value().copy()
    assert_equal(sq.held(960, UInt64(MOST_PERMILLE)), 1_466)
    for i in range(len(squeezed.points)):
        assert_true(squeezed.points[i] <= ALL)
    assert_equal(len(squeezed.points), 21)
    assert_equal(squeezed.run_usec, 20_460_000)
    assert_true(squeezed.points == _u32s(ALL, 21))
    var before = _work(sixty)
    var after = _work(squeezed)
    assert_true(_abs_diff(before, after) * 1_000 <= before, String(before) + " " + String(after))

    var burst = _read(_steps(10, ALL, 30, 32), 1, 40_000_000)
    var tail = sq.demand(burst)
    assert_true(Bool(tail), "its tail was squeezed")
    assert_true(tail.value() == _read(_steps(10, ALL, 15, 64), 1, 25_000_000))
    assert_equal(_work(tail.value()), _work(burst))


# Asserts the ceiling's boundaries: a point at half the cores under a squeeze of 2 reaches the
# cores exactly and is read at the whole squeeze; a point above the cores (a reading the host's
# cores do not explain) is learned as recorded, never lowered; a point of 0 keeps the squeeze;
# and on a host of unknown cores (0) no point is raised. Catches a ceiling one unit off, a
# squeeze below 1, and a division by a point of 0.
def test_the_ceiling_holds_at_the_cores_and_never_lowers_a_point() raises:
    var sq = Squeeze(start_ms=0, cores=CORES, windows=_doubled(64_000))
    assert_equal(sq.held(UInt64(ALL // 2), UInt64(MOST_PERMILLE)), UInt64(MOST_PERMILLE))
    assert_equal(sq.held(UInt64(ALL // 2) + 1, UInt64(MOST_PERMILLE)), 1_997)
    assert_equal(sq.held(UInt64(ALL) * 2, UInt64(MOST_PERMILLE)), UInt64(ONE))
    assert_equal(sq.held(0, UInt64(MOST_PERMILLE)), UInt64(MOST_PERMILLE))
    var half = _read(_u32s(ALL // 2, 8), 1, 8_000_000)
    var asked = sq.demand(half)
    assert_true(Bool(asked), "squeezed")
    assert_true(asked.value() == _read(_u32s(ALL, 4), 1, 4_000_000))

    var unknown = Squeeze(start_ms=0, cores=0, windows=_doubled(64_000))
    assert_equal(unknown.held(320, UInt64(MOST_PERMILLE)), UInt64(ONE))
    assert_false(Bool(unknown.demand(half)))


# The check line a run of 600 s at 8 cores (128 sixteenths, a point every 8 s: 75 points; a
# CPU series holds at most 128, at a granularity that is a power of two) on host `a`
# logs when it is freed while serving, the host heard over the run when `heard` says so: a
# reading at its start and one at its end (both heard once it ended, at the farm times they were
# taken), `busy` millicores busy and some task waiting for a CPU `waited` thousandths of the
# time; not heard: the host never heard.
def _check_line(heard: Bool, busy: UInt64, waited: UInt64) raises -> String:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    var log = sizes.log.copy()
    var agent = _Agent()
    var job = series_run(tables, "r", "c", _u16s(128, 75), 8)
    # The run lasted its series' 600 s up to the end its result records: the readings bound
    # exactly that span, as the squeeze reads it.
    var end = millis(job.result.value().timing.ended_at.ns)
    var start = end - 600_000
    if heard:
        host_read(sizes, host("a"), agent.load(), CORES, at(start))
        var load = agent.after(end - start, busy, waited)
        host_read(sizes, host("a"), load, CORES, at(end))
    freed_run(sizes, job^, bk())
    var lines = checked(log)
    assert_equal(len(lines), 1, String(len(lines)))
    return lines[0]


# Asserts that the check line logs the run's recorded mean and its host's squeeze beside the
# mean its class learned, after the line's other fields. A run of 600 s at 8 cores on a host
# whose windows read a squeeze of 1.25 (88 cores busy, some task waiting a quarter of the time:
# 110 cores demanded) is learned as 10 cores for 480 s, and its line carries
# `cpu_mean_millicores=10000`, `cpu_recorded_mean_millicores=8000` and
# `cpu_squeeze_permille=1250`. The same run on a host at 80 of its 88 cores with nothing waiting,
# and on a host the server never heard, is learned as recorded and carries 8000, 8000 and 1000.
# Catches a line that does not say what the run recorded or how far its host was squeezed, a
# recorded mean taken from the learned series, and new fields put among the old ones (a reader
# that matches the old fields in order would miss them).
def test_check_line_logs_recorded_mean_beside_learned() raises:
    var squeezed = _check_line(True, CORES, 250)
    assert_true(" cpu_mean_millicores=10000 " in squeezed, squeezed)
    assert_true(
        squeezed.endswith(" cpu_recorded_mean_millicores=8000 cpu_squeeze_permille=1250"),
        squeezed,
    )
    var lines = List[String]()
    lines.append(_check_line(True, 80_000, 0))
    lines.append(_check_line(False, 0, 0))
    for i in range(len(lines)):
        assert_true(" cpu_mean_millicores=8000 " in lines[i], lines[i])
        assert_true(
            lines[i].endswith(" cpu_recorded_mean_millicores=8000 cpu_squeeze_permille=1000"),
            String(i) + ": " + lines[i],
        )


# Asserts that the recorded mean the check line logs is the mean the learner reads of the same
# series (`Checked.actual_mean` of js_sizing): for a series of whole points, one whose last
# point the run ends inside (2 s points, a run of 3 s: 16 for 2 s and 32 for 1 s, 21 rounded),
# one whose run ends past its last point (held to it: 24), one whose run ends before its last
# point starts (held to a second of it: 21), one whose mean rounds half up (5 and 6 over 2 s: 5.5, 6), and
# a granularity of 0 (read as 1). A series with no point has no seconds and no mean. Catches a
# mean over the points' count rather than the run's seconds, a last point read whole, and a mean
# rounded another way than the learner's, any of which would log a recorded mean other than the
# learned one on a host that was not squeezed.
def test_the_recorded_mean_is_the_mean_the_learner_reads() raises:
    var series = List[Read]()
    series.append(_read(_u32s(16, 10), 1, 10_000_000))
    var two = List[UInt32]()
    two.append(16)
    two.append(32)
    series.append(_read(two, 2, 3_000_000))
    series.append(_read(two, 2, 9_000_000))
    series.append(_read(two, 2, 500_000))
    var five_six = List[UInt32]()
    five_six.append(5)
    five_six.append(6)
    series.append(_read(five_six, 1, 2_000_000))
    var three = List[UInt32]()
    three.append(8)
    three.append(24)
    three.append(40)
    series.append(_read(three, 0, 3_000_000))
    var want = List[UInt32]()
    want.append(16)
    want.append(21)
    want.append(24)
    want.append(21)
    want.append(6)
    want.append(24)
    for i in range(len(series)):
        var mean = series[i].mean()
        assert_true(Bool(mean), "a mean")
        assert_equal(mean.value(), want[i])
    for i in range(len(series)):
        var profile = Profile(CPU_UNIT)
        var run = RunSeries(series[i].granularity_secs, series[i].points.copy(), series[i].run_usec)
        var learned = profile.check_and_learn(run, 0, True).actual_mean
        var mean = series[i].mean()
        assert_true(Bool(mean))
        assert_equal(mean.value(), learned, String(i))
    var empty = _read(List[UInt32](), 2, 4_000_000)
    assert_equal(empty.secs(), 0)
    assert_false(Bool(empty.mean()))


# Asserts the squeeze the check line logs for a run: its host's windows weighted by how much of
# the run's seconds each covers, 1 where none does. A run of 600 s whose first 300 s a window of
# 1.25 covers reads 1.125; whose whole run it covers, 1.25; a run on a host never heard reads 1;
# and a series with no point reads its host over its first second. Catches a squeeze taken from
# the first or the last window alone, one not weighted by time, and a division by a run of no
# seconds.
def test_a_runs_squeeze_is_its_hosts_windows_over_its_seconds() raises:
    var run = _read(_u32s(128, 300), 2, 600_000_000)
    assert_equal(permille(Optional[Squeeze](_squeeze_to(300_000)), run), 1_125)
    assert_equal(permille(Optional[Squeeze](_squeeze_to(600_000)), run), 1_250)
    assert_equal(permille(Optional[Squeeze](), run), UInt64(ONE))
    var empty = _read(List[UInt32](), 2, 0)
    assert_equal(permille(Optional[Squeeze](_squeeze_to(600_000)), empty), 1_250)


# A squeeze from 0 whose one window of 1.25 ends at `to_ms`.
def _squeeze_to(to_ms: UInt64) -> Squeeze:
    var windows = List[Window]()
    windows.append(Window(from_ms=0, to_ms=to_ms, permille=1_250))
    return Squeeze(start_ms=0, cores=CORES, windows=windows^)


def main() raises:
    test_a_run_its_host_squeezed_is_learned_as_it_would_have_run_with_room()
    test_a_host_at_or_under_its_cores_squeezes_no_run()
    test_a_squeeze_is_held_between_one_and_two()
    test_seconds_no_window_covers_are_learned_as_recorded()
    test_a_coarse_series_is_put_back_on_its_own_granularity()
    test_a_host_keeps_its_windows_for_an_hour_and_no_more_than_the_most()
    test_a_point_is_never_learned_above_its_hosts_cores()
    test_the_ceiling_holds_at_the_cores_and_never_lowers_a_point()
    test_check_line_logs_recorded_mean_beside_learned()
    test_the_recorded_mean_is_the_mean_the_learner_reads()
    test_a_runs_squeeze_is_its_hosts_windows_over_its_seconds()
    print("test_sizes_profile_demand: PASS")
