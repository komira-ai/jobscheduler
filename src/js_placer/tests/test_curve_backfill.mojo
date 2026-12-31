# =============================================================================
# test_curve_backfill.mojo: the walk's backfill under `--placement-curves on`
# (`jobs_backfill`): hosts of 88 cores (88 000 m, the limit of a curve host)
# busy with jobs of `fill` (4000 m each for 40 s, then done), a compile at the
# front of the queue that fits no host now, and small jobs behind it. Every
# clock is the test's: a pass at a farm time first ends the jobs that ran their
# time, then walks the queue, and each job it places starts at once. Each job
# uses, second by second, what its class was taught; where a test says so, each
# host reads that use every 5 s, as a host's heartbeat does, so the readings
# take part in each placement.
#
# The port of crates/js-sched-placer/src/curve_backfill_tests.rs: the tests
# small_jobs_behind_a_compile_that_fits_no_host_now_are_placed_at_once_and_it_starts_as_early,
# the_queue_never_fills_a_host_past_its_cores_when_the_held_compile_places,
# a_large_job_behind_one_that_holds_holds_nothing_and_one_of_the_same_size_waits_unoffered,
# a_job_its_memory_keeps_off_every_host_now_holds_one_host_closed and
# without_curves_a_job_that_fits_no_host_holds_every_host_it_could_use.
# The scene is `testing_curve_scene.Scene`; `curve_held_tests.rs` and
# `curve_reserve_tests.rs`, its submodules, are in test_curve_held.mojo and
# test_curve_reserve.mojo.
#
# Differences from the Rust tests: a placement is the text `job@host`; what a
# minute of passes showed is a `Minute` of fields, the pass that placed the
# compile being `compile_second` and its host `compile_host` (none: not placed);
# the per-host maps of the minute are lists in the order of the hosts.
#
# Catches a walk where one job that fits no host now holds every host it could
# use from the jobs behind it, one that keeps a job that fits beside the held
# job off the held host, one that delays the held job, a queue that drains in a
# burst onto a host past its cores once the held job places, small jobs piled
# onto one host because its reading lags their use, small jobs that keep the
# held host from the compile past its start, a walk where every job that waits
# holds a host, one that offers a waiting size again, a job whose start no host
# can tell holding every curve host from the jobs behind it, one that holds no
# host and lets the jobs behind it keep every host from it, and backfill that
# reaches a mode with no curves.
# =============================================================================

from js_jobs import AllocationRecord, Capacity, JobRecord
from js_placer.engine import Settings
from js_placer.engine_hosts import heard
from js_placer.engine_predict import take_refused
from js_placer.room import OpenHost, Room
from js_placer.sizes_class import Curves
from js_placer.testing import at, host
from js_placer.testing_curve_burst import slack
from js_placer.testing_curve_room import (
    GIB,
    NOW_MS,
    assert_texts,
    mode,
    names_of,
    reading,
    spec_of_class,
)
from js_placer.testing_curve_scene import CORES, Fill, Scene, measured
from js_placer.testing_curves import queued_spec
from js_sched.ordered import OrderedMap
from js_sched.refusal import RefusalKind
from js_types import HostId
from js_types.sched.usage import NodeLoad
from std.testing import assert_equal, assert_false, assert_true

comptime READ_EVERY_S: UInt64 = 5
"""Seconds between two readings of a host, when the hosts read."""


struct _Minute(Movable):
    """What a minute of passes showed: the pass, in seconds after `NOW_MS`, that placed `compile-00` and the host it went to; the fullest any host's table booked at any moment after any pass; the most any host's jobs used in any second; and how many jobs of the queue were still queued at the end."""

    var compile_second: Optional[UInt64]
    var compile_host: String
    var fullest: UInt64
    var used: UInt64
    var left: Int

    def __init__(out self):
        self.compile_second = Optional[UInt64]()
        self.compile_host = String("")
        self.fullest = 0
        self.used = 0
        self.left = 0

    def compile_text(self) -> String:
        if not self.compile_second:
            return String("not placed")
        return String(self.compile_second.value()) + "@" + self.compile_host

    def text(self) -> String:
        return String(
            "compile=", self.compile_text(), " fullest=", self.fullest, " used=", self.used, " left=", self.left
        )


struct _Entry(Copyable, Movable):
    var prefix: String
    var count: Int
    var class_: String

    def __init__(out self, prefix: String, count: Int, class_: String):
        self.prefix = prefix
        self.count = count
        self.class_ = class_


# A pass a second for 60 s over the measured shape under `settings`, with `queue` (each entry an id prefix, a count and a class)
# queued in its order. With `reads`, every `READ_EVERY_S` seconds, before the pass, each host reads what its jobs used over the
# window before, from a reading of an idle host just before the minute.
def _minute(var settings: Settings, queue: List[_Entry], reads: Bool) raises -> _Minute:
    var scene = Scene(settings^, measured())
    var queued = List[JobRecord]()
    for entry in queue:
        queued.extend(scene.queue(entry.prefix, entry.count, entry.class_))
    var hosts = List[HostId]()
    for name in scene.names:
        hosts.append(host(name))
    var seq = UInt64(1)
    if reads:
        for on in hosts:
            heard(scene.engine, on, Optional[NodeLoad](reading(seq, 0)), at(NOW_MS - READ_EVERY_S * 1000))
    var busy = List[UInt64]()
    var window = List[UInt64]()
    var first = scene.uses(NOW_MS)
    for i in range(len(hosts)):
        busy.append(0)
        window.append(first.get(hosts[i]).value() * READ_EVERY_S)
    var shown = _Minute()
    for second in range(UInt64(60)):
        var now_ms = NOW_MS + second * 1000
        scene.end_ran(now_ms)
        if reads and second % READ_EVERY_S == 0:
            seq += 1
            for i in range(len(hosts)):
                busy[i] += window[i] // READ_EVERY_S
                window[i] = 0
                heard(scene.engine, hosts[i], Optional[NodeLoad](reading(seq, busy[i])), at(now_ms))
        var walked = scene.walk(queued, now_ms, Optional[OrderedMap[HostId, OpenHost]]())
        if not shown.compile_second:
            for entry in walked.placed:
                if String(entry[0].as_str()) == "compile-00":
                    shown.compile_second = Optional[UInt64](second)
                    shown.compile_host = String(entry[1].as_str())
        var peaks = scene.peaks()
        for i in range(len(peaks)):
            if peaks.value_at(i) > shown.fullest:
                shown.fullest = peaks.value_at(i)
        var uses = scene.uses(now_ms)
        var most = UInt64(0)
        for i in range(len(hosts)):
            var used = uses.get(hosts[i]).value()
            window[i] += used
            if used > most:
                most = used
        if most > shown.used:
            shown.used = most
    shown.left = len(queued)
    return shown^


def _queue_of(*entries: _Entry) -> List[_Entry]:
    var out = List[_Entry]()
    for entry in entries:
        out.append(entry.copy())
    return out^


def _no_open() -> Optional[OrderedMap[HostId, OpenHost]]:
    return Optional[OrderedMap[HostId, OpenHost]]()


# Asserts the measured shape: a compile at the front of the queue fits no host now (each holds 76 000 m of jobs that end 10, 20
# and 30 s from now, and its 22 000 m would pass the 88 000 m), and the six jobs of `pin` and six of `slow` behind it are all
# placed at once, two of each on `a`: the compile holds `a`, where its CPU fits first (from 10 s), with its curve in `a`'s sum from
# then, and a job of `pin` (it ends at 6 s) and one of `slow` (1000 m to 30 s, beside the compile's 22 000 m from 10 s) both fit
# that sum. The compile waits, a host could run it, and it is placed on `a` by the pass 10 s from now, when the jobs on `a` end:
# the same pass as when no job queues behind it. Before backfill the compile closed every host to every job behind it, and the
# twelve small jobs waited 10 s for it.
def test_small_jobs_behind_a_compile_that_fits_no_host_now_are_placed_at_once_and_it_starts_as_early() raises:
    var scene = Scene(mode(Curves.On), measured())
    var queue = scene.queue("compile", 1, "compile")
    queue.extend(scene.queue("pin", 6, "pin"))
    queue.extend(scene.queue("slow", 6, "slow"))
    var walked = scene.pass_(queue, NOW_MS, _no_open())
    assert_equal(len(walked.waiting), 1)
    assert_equal(String(walked.waiting[0][0].as_str()), "compile-00")
    assert_true(walked.waiting[0][1])
    assert_equal(len(walked.placed), 12, String(" ").join(walked.placed_text()))
    assert_equal(walked.count_on("slow-", "a"), 2, String(" ").join(walked.placed_text()))
    assert_equal(walked.count_on("pin-", "a"), 2, String(" ").join(walked.placed_text()))
    var refused = take_refused(scene.engine)
    assert_equal(refused.count(host("a"), RefusalKind.CpuCurve), UInt64(1), "the compile alone")

    var alone = _minute(mode(Curves.On), _queue_of(_Entry("compile", 1, "compile")), False)
    var with_smalls = _minute(
        mode(Curves.On),
        _queue_of(_Entry("compile", 1, "compile"), _Entry("pin", 6, "pin"), _Entry("slow", 6, "slow")),
        False,
    )
    assert_equal(alone.compile_text(), "10@a")
    assert_equal(with_smalls.compile_text(), alone.compile_text())
    assert_equal(with_smalls.left, 0)


# Asserts the burst when the compile finally places, with each job using what its class was taught and each host reading that use
# every 5 s (so the readings judge each placement, as on the farm): at a slack of 1.0, a queue of the compile, 60 jobs of `pin`
# and 30 of `slow` over the measured shape, a pass a second for 60 s. In no second does any host's jobs use more than its 88 000
# m, nor does any host's table book more than that at any moment after any pass: not in the pass that places the compile, nor in
# those after it, when the jobs behind it no longer wait for it and the hosts the fills leave fill again. The compile is placed on
# `a`, the host it held, in the same pass as when it queues alone, and every job of the queue is placed within the minute.
def test_the_queue_never_fills_a_host_past_its_cores_when_the_held_compile_places() raises:
    var queue = _queue_of(_Entry("compile", 1, "compile"), _Entry("pin", 60, "pin"), _Entry("slow", 30, "slow"))
    var shown = _minute(slack(0), queue, True)
    var alone = _minute(slack(0), _queue_of(_Entry("compile", 1, "compile")), True)
    assert_equal(shown.compile_host, "a", shown.text())
    assert_equal(shown.compile_text(), alone.compile_text(), shown.text() + " " + alone.text())
    assert_true(shown.used <= CORES, shown.text())
    assert_true(shown.fullest <= CORES, shown.text())
    assert_equal(shown.left, 0, shown.text())


# Asserts which jobs hold: of two compiles at the front, the second (the same size) waits without being offered a host, so only
# the first is refused on `b`; a `link` behind them, of another size, fits no host now either and is refused on `b` and `c`, but
# it holds nothing, since the host it could start on first is not held and a host it could use is held for the compile ahead of
# it; so a job of `slow` behind all three is placed on `a`, held for the compile from 10 s, where it fits beside it (1000 m to
# 30 s beside the compile's 22 000 m). `a` frees first (10 s), `b` next (20 s); `c` is full (96 000 m) and refuses all three it
# is offered: the compile, the link and the job of `slow`. `a`, held, refuses the compile and the link, offered it behind the
# compile: its 22 000 m now meets the 76 000 m on `a`.
def test_a_large_job_behind_one_that_holds_holds_nothing_and_one_of_the_same_size_waits_unoffered() raises:
    var fills = List[Fill]()
    fills.append(Fill("a", 19, 30))
    fills.append(Fill("b", 19, 20))
    fills.append(Fill("c", 24, 10))
    var scene = Scene(mode(Curves.On), fills^)
    var queue = scene.queue("compile", 2, "compile")
    queue.extend(scene.queue("link", 1, "link"))
    queue.extend(scene.queue("slow", 1, "slow"))
    var walked = scene.pass_(queue, NOW_MS, _no_open())
    assert_texts(walked.placed_text(), names_of("slow-00@a"))
    assert_texts(walked.waiting_text(), names_of("compile-00", "compile-01", "link-00"))
    for entry in walked.waiting:
        assert_true(entry[1], String(entry[0].as_str()) + " could run somewhere")
    var refused = take_refused(scene.engine)
    assert_equal(refused.count(host("a"), RefusalKind.CpuCurve), UInt64(2))
    assert_equal(refused.count(host("b"), RefusalKind.CpuCurve), UInt64(2))
    assert_equal(refused.count(host("c"), RefusalKind.CpuCurve), UInt64(3))


# Asserts that a job that fits no curve host by its memory now holds one curve host alone, at a start that takes nothing: a job
# naming 150 GiB on hosts `a` and `b`, each held to 100 GiB, can run on both (each has 256 GiB) and fits neither now, so it holds
# `a` (the first) and every job of `pin` behind it goes to `b`.
def test_a_job_its_memory_keeps_off_every_host_now_holds_one_host_closed() raises:
    var fills = List[Fill]()
    fills.append(Fill("a", 0, 0))
    fills.append(Fill("b", 0, 0))
    var scene = Scene(mode(Curves.On), fills^)
    var spec = spec_of_class("bigmem", 1_000, 150 * GIB)
    var queue = List[JobRecord]()
    queue.append(queued_spec(scene.tables, "bigmem-00", spec^))
    queue.extend(scene.queue("pin", 4, "pin"))
    var offer = OpenHost()
    offer.capacity = Optional[Capacity](
        Capacity(cpu_millis=CORES, memory_bytes=100 * GIB, disk_bytes=0, accelerators=0, open_files=None)
    )
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), offer.copy())
    open.insert(host("b"), offer.copy())
    scene.engine.set_room(Room.of(open, List[AllocationRecord]()))
    var walked = scene.pass_(queue, NOW_MS, Optional[OrderedMap[HostId, OpenHost]](open.copy()))
    assert_texts(walked.waiting_text(), names_of("bigmem-00"))
    assert_true(walked.waiting[0][1])
    assert_equal(walked.count_on("pin-", "b"), 4, String(" ").join(walked.placed_text()))


# Asserts that `--placement-curves off` keeps the order before backfill: with no curve to tell a start by, a compile that names
# its 22 000 m and fits no host of the measured shape now holds every host it could run on, and the jobs of `pin` and `slow`
# behind it, which fit every host now, all wait.
def test_without_curves_a_job_that_fits_no_host_holds_every_host_it_could_use() raises:
    var scene = Scene(mode(Curves.Off), measured())
    var spec = spec_of_class("named", 22_000, GIB)
    var queue = List[JobRecord]()
    queue.append(queued_spec(scene.tables, "named-00", spec^))
    queue.extend(scene.queue("pin", 3, "pin"))
    queue.extend(scene.queue("slow", 3, "slow"))
    var walked = scene.pass_(queue, NOW_MS, _no_open())
    assert_equal(len(walked.placed), 0)
    assert_equal(len(walked.waiting), 7, String(" ").join(walked.waiting_text()))
    for entry in walked.waiting:
        assert_true(entry[1], String(entry[0].as_str()) + " could run somewhere")


def main() raises:
    test_small_jobs_behind_a_compile_that_fits_no_host_now_are_placed_at_once_and_it_starts_as_early()
    test_the_queue_never_fills_a_host_past_its_cores_when_the_held_compile_places()
    test_a_large_job_behind_one_that_holds_holds_nothing_and_one_of_the_same_size_waits_unoffered()
    test_a_job_its_memory_keeps_off_every_host_now_holds_one_host_closed()
    test_without_curves_a_job_that_fits_no_host_holds_every_host_it_could_use()
    print("test_curve_backfill: PASS")
