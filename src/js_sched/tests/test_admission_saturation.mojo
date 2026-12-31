# =============================================================================
# test_admission_saturation.mojo: a host whose CPUs are all busy and whose tasks
# queue for them: the measured term of the CPU predicate is the cores demanded,
# busy plus waiting, so it can read above the host's cores where busy cores
# cannot.
#
# The port of crates/js-sched/tests/admission_saturation.rs under its Rust names:
# a_host_at_87_of_88_busy_with_a_long_run_queue_is_full,
# a_busy_host_where_nothing_waited_is_charged_its_busy_cores,
# a_lease_landing_exactly_on_the_limit_with_the_waiting_term_is_placed and
# a_full_host_takes_work_again_two_windows_after_its_queue_drains.
#
# An 88-core host (96 800 m under the default CPU slack of 1.1) holds 25 leases
# predicted at 2000 m (50 000 m), each covered by its readings. The rig feeds
# readings as the host's heartbeats, a window being 5 s of farm time; the pressure
# counter is the `some` total of the host's CPU pressure, which counts from boot,
# so it starts above 0.
#
# Differences from the Rust tests: the rig is `js_sched.testing_load`; `Asked`
# stands for the tuple `ask` answers.
#
# Catches: a measured term that is busy cores, which cannot exceed the host's
# cores; a host refused for being busy where nothing waited, and a pressure counter
# since boot read as one window's; a waiting term rounded up, and the limit read as
# exclusive; a saturated reading that holds the host after its queue drained, and
# one forgotten a window early.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.refusal import Refusal, RefusalKind
from js_sched.scheduler.view import load_counters, take_refusals
from js_sched.testing_load import GIB, W_MS, Rig, leases, w, warm
from js_sched.testing_rule import Measured, holds, view
from js_types.sched import LeaseId, Resources

# The host's pressure counter at the baseline, in microseconds: what it held at
# boot plus the time some task waited since.
comptime SINCE_BOOT_USEC: UInt64 = 7_000_000_000


def _host() -> Resources:
    """An 88-core host with 256 GiB."""
    return Resources.new(88_000, 256 * GIB)


def _window(mut r: Rig, busy: UInt64, pressure: UInt64, covered: List[LeaseId]) raises:
    """One window on `a`: `busy` millicores busy over it, the pressure counter at
    `pressure` microseconds, every lease of `covered` running the whole window."""
    r.ms += W_MS
    var load = r.reading("a", busy, 64 * GIB, covered.copy())
    load.cpu_pressure_some_total_usec = pressure
    _ = r.beat("a", Optional(load^))


def _saturated(busy: UInt64, waited: UInt64) raises -> Measured:
    """The host `a` with its 25 leases placed and covered, a baseline, and one
    window of `busy` millicores in which some task waited `waited` microseconds of
    the 5 s."""
    var r = Rig.on()
    r.up("a", _host())
    for _ in range(25):
        _ = r.action(2_000, GIB, Optional(warm(2_000, 0)))
    var held = leases(r.tick())
    assert_equal(len(held), 25)
    _window(r, 0, SINCE_BOOT_USEC, held)
    _window(r, busy, SINCE_BOOT_USEC + waited, held)
    return Measured(r^, held^)


struct Asked(Movable):
    """Whether one more lease was placed, and the refusal given."""

    var placed: Bool
    var refusal: Optional[Refusal]

    def __init__(out self, placed: Bool, var refusal: Optional[Refusal]):
        self.placed = placed
        self.refusal = refusal^


def _ask(mut r: Rig) raises -> Asked:
    """Asks `a` for one more lease of 2000 m: whether it was placed, and the
    refusal it gave."""
    _ = r.action(2_000, GIB, Optional(warm(2_000, 0)))
    var placed = len(r.tick()) != 0
    var kept = take_refusals(r.s).kept.copy()
    if len(kept) == 0:
        return Asked(placed, Optional[Refusal]())
    return Asked(placed, Optional[Refusal](kept[0].refusal))


def test_a_host_at_87_of_88_busy_with_a_long_run_queue_is_full() raises:
    var m = _saturated(87_000, 4_750_000)
    var v = view(m.r, "a")
    assert_false(v.fallback)
    assert_true(holds(v.measured_cpu_millis, UInt32(169_650)))
    assert_equal(v.left_cpu_millis, UInt64(169_650))
    var refusal = Refusal.of(RefusalKind.Cpu, 169_650, 2_000, 96_800).measured(
        Optional[UInt64](169_650)
    )
    var asked = _ask(m.r)
    assert_false(asked.placed)
    assert_true(Bool(asked.refusal))
    assert_true(asked.refusal.value() == refusal)
    assert_equal(load_counters(m.r.s).refused_cpu, UInt64(1))


def test_a_busy_host_where_nothing_waited_is_charged_its_busy_cores() raises:
    var m = _saturated(87_000, 0)
    assert_true(holds(view(m.r, "a").measured_cpu_millis, UInt32(87_000)))
    var asked = _ask(m.r)
    assert_true(asked.placed)
    assert_false(Bool(asked.refusal))

    var r = Rig.on()
    r.up("a", _host())
    var held = leases(r.tick())
    _window(r, 0, 0, held)
    _window(r, 87_000, SINCE_BOOT_USEC, held)
    assert_true(holds(view(r, "a").measured_cpu_millis, UInt32(87_000)))


def test_a_lease_landing_exactly_on_the_limit_with_the_waiting_term_is_placed() raises:
    var m = _saturated(80_000, 925_000)
    assert_true(holds(view(m.r, "a").measured_cpu_millis, UInt32(94_800)))
    var asked = _ask(m.r)
    assert_true(asked.placed)
    assert_false(Bool(asked.refusal))

    var n = _saturated(80_000, 925_063)
    assert_true(holds(view(n.r, "a").measured_cpu_millis, UInt32(94_801)))
    var over = _ask(n.r)
    assert_false(over.placed)
    assert_true(Bool(over.refusal))
    assert_equal(over.refusal.value().counted, UInt64(94_801))
    assert_equal(over.refusal.value().new, UInt64(2_000))


def test_a_full_host_takes_work_again_two_windows_after_its_queue_drains() raises:
    var m = _saturated(87_000, 4_750_000)
    assert_false(_ask(m.r).placed)
    var pressure = SINCE_BOOT_USEC + 4_750_000
    _window(m.r, 87_000, pressure, m.held)
    # The newer of the two windows is still full.
    assert_equal(len(m.r.tick()), 0)
    _window(m.r, 87_000, pressure, m.held)
    assert_true(holds(view(m.r, "a").measured_cpu_millis, UInt32(87_000)))
    assert_equal(len(m.r.tick()), 1)


def main() raises:
    test_a_host_at_87_of_88_busy_with_a_long_run_queue_is_full()
    test_a_busy_host_where_nothing_waited_is_charged_its_busy_cores()
    test_a_lease_landing_exactly_on_the_limit_with_the_waiting_term_is_placed()
    test_a_full_host_takes_work_again_two_windows_after_its_queue_drains()
    print("test_admission_saturation: PASS")
