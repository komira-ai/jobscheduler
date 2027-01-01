# =============================================================================
# test_curve_burst.mojo: what the reading nets on a host whose jobs start
# between two readings, and a burst of short jobs placed over five hosts pass
# after pass while their readings come every 5 s. Hosts of 88 cores, walked at
# farm times the test sets.
#
# The port of crates/js-sched-placer/src/curve_burst_tests.rs: the tests
# jobs_that_started_after_the_newest_window_opened_are_subtracted_by_their_share and
# a_burst_of_short_jobs_over_five_hosts_keeps_every_host_within_its_cores.
#
# Differences from the Rust tests: the cases of a loop are labelled in the
# assertion text; what the burst showed is a `Burst` of lists indexed by host
# (`a` to `e`, in the order of their ids); the placements of a walk and the
# totals of a table are compared as text.
#
# Catches a reading netted against the jobs that started inside or after its
# window as if it held them whole; a pass that does not count the jobs it or the
# passes before it placed since the newest reading (each pass between two
# readings then places jobs into room the reading's excess over the older jobs
# holds, and a host takes jobs past its cores); and a rule that keeps hosts well
# short of full.
# =============================================================================

from js_jobs import JobId, JobRecord
from js_placer.curves import CurveSettings
from js_placer.engine import Engine
from js_placer.engine_hosts import heard
from js_placer.engine_jobs import job_failed
from js_placer.engine_walk import walk_jobs
from js_placer.room import OpenHost
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_burst import keeper, slack, text_of
from js_placer.testing_curve_room import (
    MIB,
    NOW_MS,
    Said,
    aged,
    assert_said,
    assert_texts,
    busy_until,
    engine_in,
    figures,
    job_of,
    jobs_of,
    live,
    mode,
    names_of,
    no_class,
    plain_open,
    reading,
    refusal,
    table_of_host,
    totals,
    walk,
    ms_list,
)
from js_placer.testing_curve_scene import CORES, Running, started
from js_placer.testing_curves import queued_of, teach
from js_sched.ordered import OrderedMap
from js_sched.refusal import RefusalKind
from js_types import HostId
from js_types.sched.usage import NodeLoad
from std.testing import assert_equal, assert_true

comptime LIMIT: UInt64 = CORES
"""The limit of a curve host of the tests: its cores."""


def _read_after_starts(fresh_ms: UInt64) raises -> Engine:
    # A host `a` of three jobs of no class, a minute old, and four that started `fresh_ms` before `NOW_MS`, each booked flat at
    # 10 000 m (70 000 m in all, predicted for 62 s), all held since before the reading at `NOW_MS - 5 s` (idle) and the one at
    # `NOW_MS`, which reads 80 000 m busy: the newest reading's window opened at `NOW_MS - 5 s`.
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    for n in range(3):
        live(engine, "a", "old-" + String(n), 10_000, no_class(), aged(60_000))
    for n in range(4):
        live(engine, "a", "new-" + String(n), 10_000, no_class(), aged(fresh_ms))
    heard(engine, host("a"), Optional[NodeLoad](reading(1, 0)), at(NOW_MS - 5_000))
    heard(engine, host("a"), Optional[NodeLoad](reading(2, 80_000)), at(NOW_MS))
    return engine^


# Asserts that a job that started after the newest reading's window opened is subtracted from the reading by the share of the
# window it ran. Seven jobs booked flat at 10 000 m each (70 000 m, charged for their life) under a reading of 80 000 m: when four
# of them started a second before the reading, inside its 5 s window, the reading holds the use of the three that ran it whole
# (30 000 m) and a fifth of each of the four (2000 m each), 38 000 m, so 42 000 m is above what it holds and the sum is 112 000 m
# now, 101 920 m at 2 s, 90 160 m at 6 s, 76 300 m at 20 s, 70 840 m at 60 s and 70 000 m from 62 s, where the correction is gone
# and the jobs are still charged; a job that names 8000 m is refused as `cpu-curve` with 112 000 m counted at offset 0 and the
# correction of +42 000 m. When the four started when the window opened (5 s before the reading, the boundary) or before it (6 s),
# the reading holds all seven, 10 000 m is above their terms, the sum is 80 000 m now, 77 600 m at 2 s, 74 800 m at 6 s, 71 500 m
# at 20 s, 70 200 m at 60 s and 70 000 m from 62 s, and the job of 8000 m fills the host to its 88 000 m and is placed.
def test_jobs_that_started_after_the_newest_window_opened_are_subtracted_by_their_share() raises:
    var fresh = ms_list(1_000, 5_000, 6_000)
    var corrections = List[Int64]()
    corrections.append(42_000)
    corrections.append(10_000)
    corrections.append(10_000)
    var counted_nows = ms_list(112_000, 80_000, 80_000)
    var loads = List[List[String]]()
    loads.append(figures(112_000, 101_920, 90_160, 76_300, 70_840, 70_000))
    loads.append(figures(80_000, 77_600, 74_800, 71_500, 70_200, 70_000))
    loads.append(figures(80_000, 77_600, 74_800, 71_500, 70_200, 70_000))
    for n in range(3):
        var label = String(fresh[n])
        var engine = _read_after_starts(fresh[n])
        _ = walk(engine, List[JobRecord](), names_of("a"), NOW_MS)
        var table = table_of_host(engine, "a")
        var offsets = ms_list(0, 2_000, 6_000, 20_000, 60_000, 62_000)
        assert_texts(totals(table, offsets), loads[n], label)
        assert_equal(table.correction_at(0), corrections[n], label)

        var tables = Tables()
        var engine2 = _read_after_starts(fresh[n])
        var job = job_of(tables, "named", 8_000, MIB)
        var walked = walk(engine2, jobs_of(job), names_of("a"), NOW_MS)
        var fits = counted_nows[n] == 80_000
        assert_equal(len(walked.placed_text()) == 1, fits, label)
        var refused = refusal(engine2, "a", RefusalKind.CpuCurve)
        if fits:
            assert_said(refused, Optional[Said](), label)
        else:
            assert_said(refused, Optional[Said](Said("named", counted_nows[n], 8_000, LIMIT, 0, 0)), label)


comptime BURST: Int = 200
"""The jobs of the burst."""
comptime RUN_S: UInt64 = 30
"""How long a job of the burst runs, in seconds: four cores all the while."""
comptime JOB_MILLIS: UInt64 = 4_000
"""What a job of the burst uses while it runs, in millicores."""
comptime BESIDE_MILLIS: UInt64 = 40_000
"""What each host uses beside its jobs, in millicores: work no job accounts for (the agent, the host's own services, what ended jobs leave behind), which only the reading shows. Below half the cores, so a host holding no job does not read as implausibly busy."""
comptime READ_EVERY_S: UInt64 = 5
"""Seconds between two readings of a host."""
comptime HORIZON_S: UInt64 = 600
"""The most seconds the burst is given to place and run every job."""


struct Burst(Movable):
    """What the burst showed: per host (`a` to `e`), the most its sum reached at any offset after any pass (the predicted load), the most it used in any second (the simulated load), and the jobs placed on it; and the second the last job ended, when all ended."""

    var predicted: List[UInt64]
    """Per host, the most its sum reached."""
    var simulated: List[UInt64]
    """Per host, the most it used in any second."""
    var placed: List[Int]
    """Per host, the jobs placed on it."""
    var done_s: Optional[UInt64]
    """The second the last job ended, when all ended."""

    def __init__(out self, hosts: Int):
        """A burst that showed nothing yet, over `hosts` hosts."""
        self.predicted = List[UInt64]()
        self.simulated = List[UInt64]()
        self.placed = List[Int]()
        for _ in range(hosts):
            self.predicted.append(0)
            self.simulated.append(0)
            self.placed.append(0)
        self.done_s = Optional[UInt64]()

    def text(self) -> String:
        """The figures, for a failure message."""
        return String(
            "done_s=", self.done_s.or_else(0), " predicted=", text_of(self.predicted), " simulated=", text_of(self.simulated)
        )


def _index_of(hosts: List[HostId], on: HostId) -> Int:
    for i in range(len(hosts)):
        if hosts[i] == on:
            return i
    return -1


# Places a burst of `BURST` jobs of a class that uses four cores for `RUN_S` seconds (taught so: its curve is what its jobs use)
# over the five hosts, at a CPU slack of `slack_permille` above 1.0, second by second from `NOW_MS`: each second the jobs that
# ran their time end, every `READ_EVERY_S` seconds each host reads what it demanded over the window before, then one pass walks
# the queue and each job it places starts at once, and each host uses its jobs' CPU and `BESIDE_MILLIS` beside them, from before
# the burst on. Each host holds a job of nothing from before the first reading (`keeper`).
def _burst(slack_permille: UInt32) raises -> Burst:
    var names = names_of("a", "b", "c", "d", "e")
    var tables = Tables()
    var engine = engine_in(slack(slack_permille), CurveSettings(), names)
    teach(engine.sizes, tables, "short", 24, busy_until(Int(RUN_S), 64, Int(RUN_S)))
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
        var record = queued_of(tables, "burst-" + number, "short")
        records.insert(record.id.copy(), record.copy())
        queue.append(record^)
    var hosts = List[HostId]()
    for name in names:
        hosts.append(host(name))
    var open = plain_open(names)
    var running = OrderedMap[JobId, Running]()
    var used = List[UInt64]()
    var window = List[UInt64]()
    for _ in range(len(hosts)):
        used.append(0)
        window.append(BESIDE_MILLIS * READ_EVERY_S)
    var shown = Burst(len(hosts))
    for name in names:
        keeper(engine, name)
    var first_s = NOW_MS // 1000
    var seq = UInt64(1)
    for on in hosts:
        heard(engine, on, Optional[NodeLoad](reading(seq, 0)), at(NOW_MS - READ_EVERY_S * 1000))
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
            seq += 1
            for i in range(len(hosts)):
                used[i] += window[i] // READ_EVERY_S
                window[i] = 0
                heard(engine, hosts[i], Optional[NodeLoad](reading(seq, used[i])), at(now_ms))
        for on in hosts:
            heard(engine, on, Optional[NodeLoad](), at(now_ms))
        var walked = walk_jobs(engine, queue, open, at(now_ms))
        for decided in walked[0]:
            var record = records.get(decided.job).value().copy()
            started(
                engine, decided.job, record, decided.host, decided.booked.cpu_millis, decided.booked.memory_bytes, now_ms
            )
            shown.placed[_index_of(hosts, decided.host)] += 1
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
            var uses = BESIDE_MILLIS + jobs * JOB_MILLIS
            if charges > shown.predicted[i]:
                shown.predicted[i] = charges
            if uses > shown.simulated[i]:
                shown.simulated[i] = uses
            window[i] += uses
    return shown^


# Asserts the burst: 200 jobs of four cores, queued at once over five hosts of 88 cores that each use 40 000 m beside their jobs,
# placed pass after pass a second apart while each host reads its load every 5 s. At either CPU slack (1.0 and the default 1.1,
# which a curve host does not apply) no host's sum, with the 40 000 m beside the jobs the reading adds, reaches more than its
# 88 000 m at any offset after any pass (the predicted load) and no host uses more than its 88 000 m in any second (the
# simulated load); each host holds a job of nothing that ran in every reading (`keeper`), so the 40 000 m beside the jobs counts
# in full from the first pass. Every job is placed and has ended within the horizon, and the hosts are filled: the fullest second
# of the fullest host comes within one job's four cores of the limit.
def test_a_burst_of_short_jobs_over_five_hosts_keeps_every_host_within_its_cores() raises:
    var slacks = List[UInt32]()
    slacks.append(0)
    slacks.append(100)
    for permille in slacks:
        var label = String(permille)
        var shown = _burst(permille)
        assert_true(Bool(shown.done_s), label + ": " + shown.text())
        var placed = 0
        for count in shown.placed:
            placed += count
        assert_equal(placed, BURST, label)
        for i in range(len(shown.placed)):
            assert_true(shown.predicted[i] <= LIMIT, label + " host " + String(i) + ": predicted " + String(shown.predicted[i]))
            assert_true(shown.simulated[i] <= LIMIT, label + " host " + String(i) + ": simulated " + String(shown.simulated[i]))
        var fullest = UInt64(0)
        for figure in shown.simulated:
            if figure > fullest:
                fullest = figure
        assert_true(fullest + JOB_MILLIS > LIMIT, label + ": " + String(fullest))


def main() raises:
    test_jobs_that_started_after_the_newest_window_opened_are_subtracted_by_their_share()
    test_a_burst_of_short_jobs_over_five_hosts_keeps_every_host_within_its_cores()
    print("test_curve_burst: PASS")
