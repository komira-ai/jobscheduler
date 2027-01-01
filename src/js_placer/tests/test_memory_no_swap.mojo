# =============================================================================
# test_memory_no_swap.mojo: a host refused every queued job for want of swap,
# through the registry the server runs and whole passes over the job tables on
# the in-memory fake: the host says hello with a swap of 8 GiB and no zswap, as
# an agent that started before its host's swap setup does, and the heartbeats of
# its session then report the swap and zswap it has since (`swap_bytes`,
# `zswap`). The placer's settings are the server's under `--placement-curves on`,
# with every host booked by curve, so the host, which reports the cap of its jobs,
# has its memory judged and needs a swap behind it.
#
# The port of crates/js-sched-placer/src/memory_no_swap_tests.rs.
#
# Differences from Rust:
#
#   - The log lines are the placer's own log (`PlaceLog.capturing()`), installed
#     in the engine, and read without a target: `WARN ...` and `INFO ...`.
#   - A pass's answer is a `_Passed` struct; what a pass told the metrics is kept
#     in a shared cell.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_caps import MEMORY_CAP_BYTES, SWAP_BYTES
from js_jobs import Capacity, JobId, JobStore, RandomIds
from js_placer.engine import Settings
from js_placer.log import PlaceLog
from js_placer.pass_sinks import JobHosts, NoStarts, PassMetrics
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs_with
from js_placer.room import OpenHost
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, host
from js_placer.testing_curves import queued_of
from js_registry import Credential, PoolConfig, Registry, SequentialSessions
from js_sched.ordered import OrderedMap
from js_sizing import GIB
from js_types import (
    Admission,
    ClassId,
    HostId,
    ProviderId,
    ResourceClass,
    Resources,
    Shape,
    TextMap,
)
from js_whole import WholeNodeConfig
from js_wire import (
    GpuDevice,
    Heartbeat,
    HeldRun,
    Hello,
    InstanceIdentity,
    Phase,
    ProtocolRange,
    SignedIdentity,
    WireAccelerator,
    WireShape,
)

comptime NOW_MS: UInt64 = 5_000_000
comptime SMALL: UInt64 = 8 * GIB
"""The swap the host's hello reports: the 8 GiB file the image ships with."""
comptime BIG: UInt64 = 64 * GIB
"""The swap the host's setup makes: a 64 GiB file."""
comptime REFUSED = "a host is refused every queued job: its agent reports no swap to take what its jobs hold beyond their memory charge"
"""The warning a host gets when the walks start to refuse it every job for want of swap."""
comptime NO_LONGER = "a host is no longer refused queued jobs for want of swap"
"""The line a host gets when the walks stop refusing it so."""


struct _Cell(Movable):
    var refused: List[String]

    def __init__(out self):
        self.refused = List[String]()


struct _Told(PassMetrics, Copyable, Movable):
    # What a pass told the metrics of the refusals.
    var cell: ArcPointer[_Cell]

    def __init__(out self):
        self.cell = ArcPointer[_Cell](_Cell())

    def job_placed(self, waited_ns: UInt64):
        pass

    def store_write_failed(self):
        pass

    def refused(self, host: HostId, reason: String):
        self.cell[].refused.append(String(host.as_str()) + ":" + reason)

    def taken(self) -> List[String]:
        var out = self.cell[].refused.copy()
        self.cell[].refused = List[String]()
        return out^


def _pool() raises -> PoolConfig:
    # The pool `builders` of Linux hosts on x86_64, booking each host's whole memory, as the server sets it up.
    var caps = TextMap()
    _ = caps.insert("os", "linux")
    _ = caps.insert("arch", "x86_64")
    var shape = Shape.new(Resources.new(1_000, GIB, 0, Optional[String]()), caps^)
    var class_ = ResourceClass.new(ClassId.new("linux"), Admission.BookAll(), 0)
    var name = ProviderId.new("builders")
    return PoolConfig.new(name^, class_^, shape^, 8).booking_whole_memory()


def _hello(swap_bytes: UInt64, zswap: Bool) raises -> Hello:
    # The hello of host `a`, 8 cores and 16 GiB, whose agent reports 16 GiB as the cap of its jobs and the swap facts `swap_bytes` and `zswap`.
    var caps = TextMap()
    _ = caps.insert("os", "linux")
    _ = caps.insert("arch", "x86_64")
    _ = caps.insert(String(MEMORY_CAP_BYTES), String(16 * GIB))
    var out = Hello(
        ProtocolRange.this(),
        "a",
        "builders",
        "0.1.0",
        Optional[InstanceIdentity](),
        WireShape(
            cpu_millis=8_000,
            memory_bytes=16 * GIB,
            gpus=0,
            disk_bytes=0,
            gpu_class=Optional[String](),
            max_leases=Optional[UInt64](),
            accelerator=Optional[WireAccelerator](),
        ),
        caps^,
        List[GpuDevice](),
        TextMap(),
        Phase.Serving,
        List[HeldRun](),
        Optional[SignedIdentity](),
        Optional[String](),
        Optional[UInt64](swap_bytes),
        Optional[Bool](zswap),
        Optional[Bool](),
        Optional[UInt64](),
    )
    return out^


struct _Passed(Movable):
    var placed: List[String]
    var refusals: List[String]
    var said: List[String]

    def __init__(out self, var placed: List[String], var refusals: List[String], var said: List[String]):
        self.placed = placed^
        self.refusals = refusals^
        self.said = said^


struct _World(Movable):
    # A server's registry over `_pool` whose placer is the placer under `on`, every host booked by curve, with host `a` admitted by `_hello` reporting `swap_bytes` and `zswap`: the placer, the registry, the session (its epoch and secret) and the job tables, the clock at `NOW_MS`.
    var placer: SchedPlacer[ManualClock]
    var registry: Registry[SchedPlacer[ManualClock], SequentialSessions, ManualClock]
    var epoch: UInt64
    var secret: String
    var tables: Tables
    var log: PlaceLog

    def __init__(out self, swap_bytes: UInt64, zswap: Bool) raises:
        var clock = ManualClock()
        clock.advance_ns(NOW_MS * 1_000_000)
        var settings = Settings()
        settings.curves = Curves.On
        self.placer = SchedPlacer[ManualClock](settings^, clock.copy())
        self.log = PlaceLog.capturing()
        var `guard` = self.placer.engine()
        `guard`.cell[].engine.sizes.log = self.log.copy()
        `guard`.release()
        self.registry = Registry[SchedPlacer[ManualClock], SequentialSessions, ManualClock](
            _pool(), clock.copy(), SequentialSessions(), self.placer.copy()
        )
        var credential = Credential.of_token("t")
        var welcome = self.registry.hello(_hello(swap_bytes, zswap), credential)
        self.tables = Tables()
        self.tables.set_ms(NOW_MS)
        self.epoch = welcome.epoch
        self.secret = welcome.session.copy()

    def beat(self, seq: UInt64, swap_bytes: Optional[UInt64], zswap: Optional[Bool]) raises:
        # A heartbeat of `a` in its session with the sequence `seq`, reporting the swap size and zswap given, taken by the registry.
        var beat = Heartbeat("a", self.epoch, self.secret.copy(), Phase.Serving)
        beat.seq = Optional[UInt64](seq)
        beat.swap_bytes = swap_bytes
        beat.zswap = zswap
        var credential = Credential.of_token("t")
        _ = self.registry.heartbeat(beat, credential)

    def pass_(mut self, open_a: Bool) raises -> _Passed:
        # One pass with `a` open (8 cores and 16 GiB bookable) when `open_a` says so, else no host open: the jobs it placed, the refusals it told the metrics, and the lines it logged of the host's refusal for want of swap.
        _ = self.log.taken()
        var open = OrderedMap[HostId, OpenHost]()
        if open_a:
            var offer = OpenHost()
            offer.capacity = Optional[Capacity](
                Capacity(
                    cpu_millis=8_000,
                    memory_bytes=16 * GIB,
                    disk_bytes=0,
                    accelerators=0,
                    open_files=Optional[UInt64](),
                )
            )
            open.insert(host("a"), offer^)
        var hosts = JobHosts(open^, List[HostId](), List[HostId](), Optional[WholeNodeConfig]())
        var told = _Told()
        var ids = place_jobs_with(self.placer, self.tables.jobs, hosts, NoStarts(), told.copy())
        var placed = List[String]()
        for id in ids:
            placed.append(String(id.as_str()))
        var said = List[String]()
        for line in self.log.taken():
            if REFUSED in line or NO_LONGER in line:
                said.append(line)
        return _Passed(placed^, told.taken(), said^)

    def shown_no_swap(self) raises -> Optional[Bool]:
        # Whether the memory view the server's `/metrics` renders (`js_host_memory_no_swap`) shows `a` refused every queued job for want of swap after the last pass; none when it lists no `a`.
        var view = self.placer.memory_shadow_view().value().copy()
        var seen = view.hosts.get(host("a"))
        if seen:
            return Optional[Bool](seen.value().no_swap)
        return Optional[Bool]()


def _refused_line(facts: String) -> String:
    # The warning of a host refused for want of swap with the facts `facts`.
    return " WARN " + REFUSED + " host=a facts=" + facts


def _only(line: String) -> List[String]:
    var out = List[String]()
    out.append(line)
    return out^


def _assert_lines(got: List[String], expected: List[String], label: String = "") raises:
    assert_equal(len(got), len(expected), label)
    for n in range(len(expected)):
        assert_equal(got[n], expected[n], label)


def _queue(mut w: _World, ids: List[String]) raises:
    for id in ids:
        _ = queued_of(w.tables, id, "fall")


def _ids(*ids: String) -> List[String]:
    var out = List[String]()
    for id in ids:
        out.append(String(id))
    return out^


# Asserts a host whose swap is set up after its agent said hello is placed on without a new
# hello or a restart: the hello says 8 GiB of swap and zswap off, so the pass refuses the queued
# job there as `memory-no-swap` (told to the metrics once) and places nothing; a heartbeat of the
# session then reports 64 GiB and zswap on, and the next pass places the job on the host, with no
# refusal. The registry lists the host with the new swap size, and the shape it places the host
# by names both facts. The memory view `/metrics` renders shows the host refused for want of swap
# after the first pass and no longer after the second. Catches swap facts the server takes from
# the hello alone (the job would wait for the agent's next start), a beat's facts kept by the
# registry but not told to the placer, a placer told them but still judging the shape of the
# hello, and a gauge that does not follow the walk's refusal.
def test_a_host_whose_swap_is_set_up_after_its_hello_takes_jobs_from_the_next_beat() raises:
    var world = _World(SMALL, False)
    _ = queued_of(world.tables, "next-1", "fall")
    var first = world.pass_(True)
    assert_equal(len(first.placed), 0)
    _assert_lines(first.refusals, _only("a:memory-no-swap"))
    assert_true(world.shown_no_swap().value(), "the view of the refusing pass")
    world.beat(1, Optional[UInt64](BIG), Optional[Bool](True))
    var second = world.pass_(True)
    _assert_lines(second.placed, _only("next-1"))
    assert_equal(len(second.refusals), 0)
    assert_false(world.shown_no_swap().value(), "the view of the placing pass")
    var listed = world.registry.hosts()[0].copy()
    assert_equal(listed.swap_bytes.value(), BIG)
    var caps = listed.placement_shape().capabilities()
    assert_equal(caps.get("swap-bytes").value(), String(BIG))
    assert_equal(caps.get("zswap").value(), "true")


# Asserts the start and the end of a host's refusal for want of swap are each said once at the
# default log level: the first pass that refuses the host warns, naming the facts its hello
# stated (`swap-bytes=8589934592 zswap=none compressor=none`), and a second pass that refuses it
# the same way says nothing more; once a heartbeat reports 64 GiB and zswap on, the next pass
# says once that the host is no longer refused, with the facts it states now
# (`swap-bytes=68719476736 zswap=true compressor=none`), and the pass after says nothing. Catches
# a refusal said at every pass (a line per host per pass), one never said, and an end that is not
# said.
def test_a_host_entering_and_leaving_the_no_swap_set_is_said_once_each_way() raises:
    var world = _World(SMALL, False)
    _queue(world, _ids("next-1", "next-2", "next-3"))
    var small = "swap-bytes=8589934592 zswap=none compressor=none"
    _assert_lines(world.pass_(True).said, _only(_refused_line(small)))
    _assert_lines(world.pass_(True).said, List[String](), "refused again")
    world.beat(1, Optional[UInt64](BIG), Optional[Bool](True))
    var big = "swap-bytes=68719476736 zswap=true compressor=none"
    var third = world.pass_(True)
    assert_true(len(third.placed) > 0)
    _assert_lines(third.said, _only(" INFO " + NO_LONGER + " host=a facts=" + big))
    _assert_lines(world.pass_(True).said, List[String](), "placed again")


# Asserts the boundaries of the set: a pass the host is not offered in (cordoned, draining or
# held) says nothing of it and leaves it where it stood, so the pass after, which refuses it the
# same way, says nothing either; a beat that changes the facts while the host is still refused
# (its swap turned off: 0 bytes) warns again with the new facts; a beat that repeats facts the
# host's claim already states, and a late beat (a sequence no newer than the last one taken)
# that reports a swap, change nothing; and a host the engine forgot that says hello again with
# no swap (told as a reshape of a host the engine no longer knows, which takes it up as a hello
# does) is warned of again. Catches a host said to leave when it is only not offered, facts
# that change unsaid, a stale beat that moves the host, and a forgotten host kept as if still
# said.
def test_a_host_not_offered_keeps_its_place_and_changed_facts_are_said_again() raises:
    var world = _World(SMALL, False)
    _ = queued_of(world.tables, "next-1", "fall")
    var small = "swap-bytes=8589934592 zswap=none compressor=none"
    _assert_lines(world.pass_(True).said, _only(_refused_line(small)))
    _assert_lines(world.pass_(False).said, List[String](), "not offered")
    _assert_lines(world.pass_(True).said, List[String](), "offered again")
    world.beat(2, Optional[UInt64](0), Optional[Bool]())
    var none = "swap-bytes=0 zswap=none compressor=none"
    _assert_lines(world.pass_(True).said, _only(_refused_line(none)))
    world.beat(3, Optional[UInt64](0), Optional[Bool](False))
    world.beat(1, Optional[UInt64](BIG), Optional[Bool](True))
    var late = world.pass_(True)
    assert_equal(len(late.placed), 0, "a late beat")
    _assert_lines(late.refusals, _only("a:memory-no-swap"))
    assert_equal(len(late.said), 0)
    assert_equal(world.registry.hosts()[0].swap_bytes.value(), UInt64(0))
    world.placer.host_gone(host("a"))
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    _ = caps.insert(String(MEMORY_CAP_BYTES), String(16 * GIB))
    _ = caps.insert(String(SWAP_BYTES), "0")
    var shape = Shape.new(Resources.new(8_000, 16 * GIB, 0, Optional[String]()), caps^)
    world.placer.host_reshaped(host("a"), shape)
    _assert_lines(world.pass_(True).said, _only(_refused_line(none)), "forgotten")


# Asserts a host told a shape that does not describe a node (one with no `arch`, which the
# scheduler cannot take) keeps that shape for the walks, as a hello's such shape is kept.
# Catches a reshape that is lost when the scheduler cannot take it.
def test_a_reshape_the_scheduler_cannot_take_is_kept_for_the_walks() raises:
    var world = _World(SMALL, False)
    var caps = TextMap()
    _ = caps.insert(String(SWAP_BYTES), String(BIG))
    var shape = Shape.new(Resources.new(8_000, 16 * GIB, 0, Optional[String]()), caps^)
    world.placer.host_reshaped(host("a"), shape)
    var `guard` = world.placer.engine()
    var kept = `guard`.cell[].engine.hosts.get(host("a"))
    `guard`.release()
    assert_true(Bool(kept))
    assert_true(kept.value() == shape)


def main() raises:
    test_a_host_whose_swap_is_set_up_after_its_hello_takes_jobs_from_the_next_beat()
    test_a_host_entering_and_leaving_the_no_swap_set_is_said_once_each_way()
    test_a_host_not_offered_keeps_its_place_and_changed_facts_are_said_again()
    test_a_reshape_the_scheduler_cannot_take_is_kept_for_the_walks()
    print("test_memory_no_swap: PASS")
