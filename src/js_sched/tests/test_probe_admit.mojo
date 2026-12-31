# =============================================================================
# test_probe_admit.mojo: the rule that says whether a probe may run on the
# worker it names (`admit_probe`), and the code and sentence of each refusal.
#
# The port of the two tests of crates/js-sched/tests/probe.rs that call
# `admit_probe` and `ProbeRefusal` directly and read no scheduler:
# admit_probe_checks_in_order_and_admits_a_cordoned_serving_worker_that_fits
# and every_probe_refusal_names_its_worker_with_its_code_and_sentence. The
# other tests of that file drive a scheduler and come with it.
#
# Differences from the Rust tests: `NodeCaps::from_report` is
# `node_caps_from_report`; `ProbeHost` holds its parts by value;
# `admit_probe` returns an `Optional[ProbeRefusal]` (empty when admitted).
#
# Catches: a check skipped or reordered, so that a worker gets the wrong
# reason; a refusal that names the wrong worker, a code that is not the one the
# wire answers, and a sentence that loses what the operator needs (the phase,
# the drain state, what is lacking, what was asked and what the worker has).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report, request_from_platform
from js_sched import Cordon
from js_sched.input import Request
from js_sched.probe import ProbeHost, ProbeRefusal, admit_probe
from js_sched.unservable import Unservable
from js_types.sched import (
    FarmTime,
    LeaseKind,
    NodePhase,
    Resources,
    WorkKey,
    WorkerId,
)

comptime GIB: UInt64 = 1 << 30


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _linux() raises -> NodeCaps:
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("x86_64")))
    entries.append(CapEntry(String("os"), String("linux")))
    var drivers = List[String]()
    drivers.append(String("container"))
    return node_caps_from_report(entries).with_drivers(drivers)


def _probe(n: Int, host: String) -> Request:
    """A request of one core and one GiB pinned to `host`."""
    var r = Request.new(
        WorkKey.new("main", String(n)), LeaseKind.Action, Resources.new(1_000, GIB)
    )
    r.pin = Optional[WorkerId](_w(host))
    return r^


def _host(
    cordon: Optional[Cordon], var phase: NodePhase, capacity: Resources
) raises -> Optional[ProbeHost]:
    return Optional[ProbeHost](
        ProbeHost(
            cordon=cordon.copy(), phase=phase^, capacity=capacity.copy(), caps=_linux()
        )
    )


def _refused(
    got: Optional[ProbeRefusal], want: ProbeRefusal
) raises:
    assert_true(Bool(got))
    assert_equal(got.value(), want)


def test_admit_probe_checks_in_order_and_admits_a_cordoned_serving_worker_that_fits() raises:
    var capacity = Resources.new(4_000, 8 * GIB)
    var cordoned = Optional[Cordon](Cordon.Cordoned)
    var a = _w("a")
    var small = _probe(1, "a")
    assert_false(
        Bool(admit_probe(a, _host(cordoned.copy(), NodePhase.Serving(), capacity), small))
    )
    # Not serving and open: the phase is named first.
    _refused(
        admit_probe(
            a, _host(Optional[Cordon](), NodePhase.MemoryPressure(), capacity), small
        ),
        ProbeRefusal.NotServing(_w("a"), NodePhase.MemoryPressure()),
    )
    # Open and too large: not cordoned is named first.
    var huge = _probe(2, "a")
    huge.resources = Resources.new(64_000, GIB)
    _refused(
        admit_probe(
            a, _host(Optional[Cordon](), NodePhase.Serving(), capacity), huge
        ),
        ProbeRefusal.NotCordoned(_w("a")),
    )
    _refused(
        admit_probe(a, _host(cordoned.copy(), NodePhase.Serving(), capacity), huge),
        ProbeRefusal.TooLarge(_w("a"), huge.resources.copy()),
    )
    # A whole-worker probe books what the worker has: any size fits.
    huge.whole_worker = True
    assert_false(
        Bool(admit_probe(a, _host(cordoned.copy(), NodePhase.Serving(), capacity), huge))
    )
    _refused(
        admit_probe(a, Optional[ProbeHost](), small),
        ProbeRefusal.UnknownHost(_w("a")),
    )


def _check(refusal: ProbeRefusal, code: String, sentence: String) raises:
    assert_true(refusal.host() == _w("a"))
    assert_equal(String(refusal.code()), code)
    assert_equal(String(refusal), sentence)
    assert_equal(String(Unservable.Probe(refusal.copy())), sentence)


def test_every_probe_refusal_names_its_worker_with_its_code_and_sentence() raises:
    var deadline = FarmTime.from_millis(10_000)
    _check(
        ProbeRefusal.UnknownHost(_w("a")),
        "probe-host-unknown",
        "probe host a is not a live worker",
    )
    _check(
        ProbeRefusal.NotServing(_w("a"), NodePhase.Draining()),
        "probe-host-not-serving",
        "probe host a is not serving (draining)",
    )
    _check(
        ProbeRefusal.NotCordoned(_w("a")),
        "probe-host-not-cordoned",
        "probe host a is not cordoned: a probe runs only on a worker kept from ordinary"
        " work",
    )
    _check(
        ProbeRefusal.Draining(_w("a"), Cordon.Draining(deadline)),
        "probe-host-draining",
        "probe host a is draining: a probe runs only on a worker cordoned without a"
        " drain",
    )
    _check(
        ProbeRefusal.Draining(_w("a"), Cordon.Paused(deadline)),
        "probe-host-draining",
        "probe host a is draining (paused): a probe runs only on a worker cordoned"
        " without a drain",
    )
    _check(
        ProbeRefusal.Draining(_w("a"), Cordon.Drained),
        "probe-host-draining",
        "probe host a is drained: a probe runs only on a worker cordoned without a"
        " drain",
    )
    _check(
        ProbeRefusal.Draining(_w("a"), Cordon.Cordoned),
        "probe-host-draining",
        "probe host a is draining: a probe runs only on a worker cordoned without a"
        " drain",
    )
    _check(
        ProbeRefusal.NoDriver(_w("a"), LeaseKind.Vm),
        "probe-host-mismatch",
        "probe host a serves no lease of kind vm: that needs a driver among vm",
    )
    _check(
        ProbeRefusal.PlatformMismatch(
            _w("a"), ["os=macos", "arch=arm64"]
        ),
        "probe-host-mismatch",
        "probe host a does not satisfy the probe's platform: it lacks os=macos,"
        " arch=arm64",
    )
    _check(
        ProbeRefusal.TooLarge(
            _w("a"), Resources.new(8_000, 16).with_disk_bytes(7)
        ),
        "probe-host-too-small",
        "probe host a is smaller than the probe's request (8000 millicores, 16 bytes"
        " of memory, 0 GPU(s), 0 VM slot(s), 7 bytes of disk)",
    )


def test_a_refusal_is_told_by_its_variant_and_compares_by_every_field() raises:
    var kinds = List[ProbeRefusal]()
    kinds.append(ProbeRefusal.UnknownHost(_w("a")))
    kinds.append(ProbeRefusal.NotServing(_w("a"), NodePhase.Draining()))
    kinds.append(ProbeRefusal.NotCordoned(_w("a")))
    kinds.append(ProbeRefusal.Draining(_w("a"), Cordon.Drained))
    kinds.append(ProbeRefusal.NoDriver(_w("a"), LeaseKind.Vm))
    kinds.append(ProbeRefusal.PlatformMismatch(_w("a"), ["x"]))
    kinds.append(ProbeRefusal.TooLarge(_w("a"), Resources.new(1, 2)))
    for i in range(len(kinds)):
        var flags = List[Bool]()
        flags.append(kinds[i].is_unknown_host())
        flags.append(kinds[i].is_not_serving())
        flags.append(kinds[i].is_not_cordoned())
        flags.append(kinds[i].is_draining())
        flags.append(kinds[i].is_no_driver())
        flags.append(kinds[i].is_platform_mismatch())
        flags.append(kinds[i].is_too_large())
        for j in range(len(flags)):
            assert_equal(flags[j], i == j)
        for j in range(len(kinds)):
            assert_equal(kinds[i] == kinds[j], i == j)
            assert_equal(kinds[i] != kinds[j], i != j)
    # The same variant differs by each field it carries, and by the host.
    assert_true(ProbeRefusal.UnknownHost(_w("a")) != ProbeRefusal.UnknownHost(_w("b")))
    assert_true(
        ProbeRefusal.NotServing(_w("a"), NodePhase.Draining())
        != ProbeRefusal.NotServing(_w("a"), NodePhase.MemoryPressure())
    )
    assert_true(
        ProbeRefusal.Draining(_w("a"), Cordon.Drained)
        != ProbeRefusal.Draining(_w("a"), Cordon.Cordoned)
    )
    assert_true(
        ProbeRefusal.NoDriver(_w("a"), LeaseKind.Vm)
        != ProbeRefusal.NoDriver(_w("a"), LeaseKind.Action)
    )
    assert_true(
        ProbeRefusal.PlatformMismatch(_w("a"), ["x"])
        != ProbeRefusal.PlatformMismatch(_w("a"), ["y"])
    )
    assert_true(
        ProbeRefusal.TooLarge(_w("a"), Resources.new(1, 2))
        != ProbeRefusal.TooLarge(_w("a"), Resources.new(1, 3))
    )
    # The fields a variant carries read back.
    var drain = ProbeRefusal.Draining(_w("a"), Cordon.Drained)
    assert_true(drain.cordon() == Cordon.Drained)
    assert_true(ProbeRefusal.NotServing(_w("a"), NodePhase.Draining()).phase() == NodePhase.Draining())
    assert_true(ProbeRefusal.NoDriver(_w("a"), LeaseKind.Vm).kind() == LeaseKind.Vm)
    assert_equal(
        len(ProbeRefusal.PlatformMismatch(_w("a"), ["x"]).lacks()), 1
    )
    assert_true(ProbeRefusal.TooLarge(_w("a"), Resources.new(1, 2)).asked() == Resources.new(1, 2))


def test_a_probe_the_worker_has_no_driver_or_platform_for_is_refused_by_name() raises:
    var capacity = Resources.new(4_000, 8 * GIB)
    var cordoned = Optional[Cordon](Cordon.Cordoned)
    var vm = _probe(3, "a")
    vm.kind = LeaseKind.Vm
    _refused(
        admit_probe(_w("a"), _host(cordoned.copy(), NodePhase.Serving(), capacity), vm),
        ProbeRefusal.NoDriver(_w("a"), LeaseKind.Vm),
    )
    var mac = _probe(4, "a")
    var props = List[CapEntry]()
    props.append(CapEntry(String("OSFamily"), String("macos")))
    mac.needs = request_from_platform(props)
    var refused = admit_probe(
        _w("a"), _host(cordoned.copy(), NodePhase.Serving(), capacity), mac
    )
    assert_true(Bool(refused))
    assert_true(refused.value().is_platform_mismatch())
    assert_true(len(refused.value().lacks()) > 0)
    _refused(
        admit_probe(
            _w("a"),
            _host(Optional[Cordon](Cordon.Draining(FarmTime.from_millis(5))), NodePhase.Serving(), capacity),
            _probe(5, "a"),
        ),
        ProbeRefusal.Draining(_w("a"), Cordon.Draining(FarmTime.from_millis(5))),
    )


def main() raises:
    test_admit_probe_checks_in_order_and_admits_a_cordoned_serving_worker_that_fits()
    test_every_probe_refusal_names_its_worker_with_its_code_and_sentence()
    test_a_refusal_is_told_by_its_variant_and_compares_by_every_field()
    test_a_probe_the_worker_has_no_driver_or_platform_for_is_refused_by_name()
    print("test_probe_admit: PASS")
