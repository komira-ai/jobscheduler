# =============================================================================
# test_sim_ae_head_under_best_fit.mojo: sim ae, head liveness under best fit.
# Three 88-thread hosts under pure best fit (the pack limit at 1.0); a stream of
# 4-core, 5-minute leases that keeps every host full; and one host, `c`, that
# holds a long lease with a late peak: 30 minutes, quiet (4 cores) except for 60
# cores in minutes 20 to 24, learned as a curve. As the peak comes into the
# horizon `c` admits only what fits beside it, so best fit leaves it the lightest
# host now, while `a` and `b` stay packed. A 44-core head request then holds the
# host with the smallest binding ratio, `c`, which is the one with the late peak:
# the head cannot run beside the peak and waits it out. It starts within the bound
# of the design (the longest remaining lease on the held host at reservation, plus
# `2W`, plus one round), no stream lease is placed on `c` meanwhile, and `a` and
# `b` keep taking the stream. Exercises: the reservation under best fit.
#
# The port of crates/js-sched/tests/sim_ae_head_under_best_fit.rs: the test
# ae_a_44_core_head_on_the_late_peak_host_starts_within_the_bound. Logical ticks
# only (a tick is a second, a profile minute 60 ticks); no assertion reads a
# clock.
#
# Catches: a blocked head under best fit whose held host is refilled by the
# stream (it would wait while the stream runs), and a hold that does not reach the
# host with the late peak; the bound is the design's, from the leases on the held
# host at reservation.
#
# Differences from the Rust test: the model is `js_sched.testing_world`, whose
# curves are the scheduler's own; the held host and the start of the head are
# kept in separate variables.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.admission.counters import Prediction
from js_sched.scheduler.view import head_hold, load_view, queued_len
from js_sched.testing_load import Point, dilated, w
from js_sched.testing_world import GIB, Phase, Spec, W, World, ph1

comptime CORES: UInt64 = 88
# `C`, in millicores.
comptime C: UInt64 = CORES * 1_000
comptime MINUTE: UInt64 = 60
# The long lease: its length in minutes, its busy minutes and their cores, and its
# quiet cores.
comptime LONG_MINUTES: Int = 30
comptime PEAK_FROM: Int = 20
comptime PEAK_TO: Int = 25
comptime PEAK_MILLIS: UInt32 = 60_000
comptime QUIET_MILLIS: UInt32 = 4_000
# The stream's leases: predicted and booked at 4 cores, really 3 (so no host's
# demand passes its cores and every lease lasts its five minutes of ticks).
comptime STREAM_PREDICTED: UInt64 = 4_000
comptime STREAM_REAL: UInt64 = 3_000
comptime STREAM_TICKS: UInt64 = 5 * MINUTE
# The head: 44 cores for five minutes.
comptime HEAD_MILLIS: UInt64 = 44_000
# The long lease's minute at which the head is submitted: its peak is in the
# horizon.
comptime HEAD_AT_MINUTE: UInt64 = 16


def _warm(cpu_millis: UInt64, life_minutes: UInt8) -> Prediction:
    return Prediction(cpu_millis=cpu_millis, memory_bytes=GIB, cold=False, life_minutes=life_minutes)


def _long_raw() -> List[UInt32]:
    var out = List[UInt32]()
    for m in range(LONG_MINUTES):
        if m >= PEAK_FROM and m < PEAK_TO:
            out.append(PEAK_MILLIS)
        else:
            out.append(QUIET_MILLIS)
    return out^


def _long() -> Spec:
    """The long lease: it asks its raw curve and is predicted at its mean (13
    cores)."""
    var raw = _long_raw()
    var sum = UInt64(0)
    for c in raw:
        sum += UInt64(c)
    var mean = sum // UInt64(len(raw))
    var spec = Spec.flat("long", 0, 0, _warm(mean, 30))
    spec.key = Optional[String]("lg")
    spec.request_cpu = mean
    var demand = List[Phase]()
    for c in raw:
        demand.append(Phase(MINUTE, UInt64(c)))
    spec.demand = demand^
    spec.mem = ph1(UInt64(LONG_MINUTES) * MINUTE, GIB)
    return spec^


def _stream() -> Spec:
    var spec = Spec.flat("stream", STREAM_REAL, STREAM_TICKS, _warm(STREAM_PREDICTED, 5))
    spec.request_cpu = STREAM_PREDICTED
    spec.mem = ph1(STREAM_TICKS, GIB)
    return spec^


def _head() -> Spec:
    var spec = Spec.flat("head", HEAD_MILLIS, STREAM_TICKS, _warm(HEAD_MILLIS, 5))
    spec.request_cpu = HEAD_MILLIS
    spec.mem = ph1(STREAM_TICKS, GIB)
    return spec^


def _ticks_of(class_: String) raises -> UInt64:
    """The length in ticks of a lease of `class_`."""
    if class_ == "long":
        return UInt64(LONG_MINUTES) * MINUTE
    if class_ == "stream" or class_ == "head":
        return STREAM_TICKS
    raise Error("no lease class " + class_)


def _feed(mut world: World, queued: Int) raises:
    """Submits one stream lease when no more than `queued` requests wait, so that
    the stream fills every slot that opens without a backlog of its own."""
    if queued_len(world.s) <= queued:
        _ = world.submit(_stream())


def _starts_between(world: World, class_: String, node: String, from_: UInt64, to: UInt64) -> Int:
    """Starts of `class_` on `node` in the ticks `(from_, to)`."""
    var n = 0
    for s in world.starts:
        if s.class_ == class_ and s.node == node and s.tick > from_ and s.tick < to:
            n += 1
    return n


def test_ae_a_44_core_head_on_the_late_peak_host_starts_within_the_bound() raises:
    var config = LoadConfig()
    config.pack_limit_permille = 1_000
    var world = World(config)
    var points = List[Point]()
    for c in _long_raw():
        points.append(Point(c, GIB))
    world.set_curve("lg", dilated(points, 2), 5)
    world.set_life("lg", 30)
    world.set_life_all(5)
    # `c` measures, then takes the long lease alone; `a` and `b` join after.
    world.linux("c", CORES, 256)
    world.run(10)
    _ = world.submit(_long())
    world.step()
    var long_start = world.tick - 1
    assert_equal(world.running_on("c"), 1, "the long lease is on c")
    world.linux("a", CORES, 256)
    world.linux("b", CORES, 256)
    world.run(10)

    # The stream fills the pool and keeps it full until the long lease's minute
    # 16.
    var submit_at = long_start + HEAD_AT_MINUTE * MINUTE
    while world.tick < submit_at or queued_len(world.s) > 0:
        _feed(world, 0)
        world.step()
        assert_true(world.demand_on("c") <= C, "c is never slowed")
    var op = world.submit(_head())
    var submitted = world.tick

    # The head waits; it holds a host once it is the pool's blocked head.
    var has_reserved = False
    var held_at = UInt64(0)
    var held = String()
    var has_head = False
    var head_at = UInt64(0)
    var head_on = String()
    while not has_head and world.tick < submitted + 3_000:
        _feed(world, 1)
        world.step()
        assert_true(world.demand_on("c") <= C, "c is never slowed")
        if not has_reserved:
            var name = head_hold(world.s, op)
            if name:
                has_reserved = True
                held_at = world.tick - 1
                held = name.value().as_str()
                # The premise: the stream packed `a` and `b`, and best fit left `c`
                # the lightest now, so it is the host of the smallest binding
                # ratio.
                var a = load_view(world.s, w("a")).value().copy()
                var b = load_view(world.s, w("b")).value().copy()
                var c = load_view(world.s, w("c")).value().copy()
                assert_true(a.predicted_cpu_millis + HEAD_MILLIS > C * 11 // 10)
                assert_true(b.predicted_cpu_millis + HEAD_MILLIS > C * 11 // 10)
                assert_true(c.left_cpu_millis < min(a.left_cpu_millis, b.left_cpu_millis))
        for s in world.starts:
            if not has_head and s.operation == op:
                has_head = True
                head_at = s.tick
                head_on = s.node
    assert_true(has_reserved, "the head held a host")
    assert_true(has_head, "the head starts")
    assert_equal(held, "c", "the hold reaches the host with the late peak")
    assert_equal(head_on, held, "the head starts on the host it held")

    # The design's bound: the longest remaining lease on the held host at
    # reservation, plus two windows, plus one round.
    var longest = UInt64(0)
    var found = False
    for s in world.starts:
        if s.node == held and s.tick <= held_at:
            var end = s.tick + _ticks_of(s.class_)
            if end > held_at:
                found = True
                longest = max(longest, end - held_at)
    assert_true(found, "a lease on the held host")
    var bound = held_at + longest + 2 * W + 1
    print(
        "sim ae: submitted at", submitted, ", held c at", held_at, ", started at", head_at,
        ", bound", bound, "(longest remaining", longest, "ticks)",
    )
    assert_true(head_at <= bound, "head at " + String(head_at) + ", bound " + String(bound))
    # It could not run beside the peak: it started once the long lease was into it.
    assert_true(
        head_at >= long_start + UInt64(PEAK_FROM) * MINUTE,
        "head at " + String(head_at),
    )
    # Nothing refilled the held host; the others went on packing the stream.
    assert_equal(_starts_between(world, "stream", "c", held_at, head_at), 0)
    assert_true(_starts_between(world, "stream", "a", held_at, head_at) > 0)
    assert_true(_starts_between(world, "stream", "b", held_at, head_at) > 0)


def main() raises:
    test_ae_a_44_core_head_on_the_late_peak_host_starts_within_the_bound()
    print("test_sim_ae_head_under_best_fit: PASS")
