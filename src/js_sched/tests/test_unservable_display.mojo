# =============================================================================
# test_unservable_display.mojo: the sentence of each `Unservable`, built by
# hand, and its equality.
#
# The port of display_of_each_variant_is_pinned of
# crates/js-sched/tests/unservable.rs, which builds each value by hand and
# reads no scheduler. The other tests of that file drive a scheduler and come
# with it; the sentences they pin for `Cordoned` are also built by hand here.
#
# Differences from the Rust tests: `Cordoned` carries a `List[HeldWorker]`. The
# tests after the first are new: the scheduler compares a stored reason to a
# new one to see whether the wait's text changed, so equality is tested.
#
# Catches: a sentence that changes a word; a `Cordoned` sentence that says
# "cordoned" when a worker is not serving, or that omits a phase; a reason that
# compares equal to another in `lacks` order, workers or any figure.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.probe import ProbeRefusal
from js_sched.unservable import HeldWorker, Unservable
from js_types.sched import LeaseKind, NodePhase, Resources, WorkerId


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def test_display_of_each_variant_is_pinned() raises:
    assert_equal(String(Unservable.NoWorker()), "no worker is connected")
    assert_equal(
        String(Unservable.EveryWorkerCordoned()), "every connected worker is cordoned"
    )
    assert_equal(
        String(Unservable.EveryWorkerHeldBack()),
        "every connected worker is cordoned or not serving",
    )
    assert_equal(
        String(Unservable.NoDriver(3, LeaseKind.Vm)),
        "none of the 3 live worker(s) serves lease kind vm: that needs a driver among vm",
    )
    assert_equal(
        String(Unservable.NoDriver(1, LeaseKind.Action)),
        "none of the 1 live worker(s) serves lease kind action: that needs a driver"
        " among container, native, fake, local",
    )
    assert_equal(
        String(
            Unservable.PlatformMismatch(
                2, False, LeaseKind.Action, _w("x"), ["os=macos", "arch=arm64"]
            )
        ),
        "none of the 2 live worker(s) satisfies the action's platform; the closest, x,"
        " lacks os=macos, arch=arm64",
    )
    assert_equal(
        String(
            Unservable.PlatformMismatch(
                2, True, LeaseKind.Vm, _w("x"), ["vm.slots>=1"]
            )
        ),
        "none of the 2 live worker(s) serving lease kind vm satisfies the action's"
        " platform; the closest, x, lacks vm.slots>=1",
    )
    var asked = Resources.new(500, 7).with_gpus(2).with_vms(3)
    assert_equal(
        String(Unservable.TooLarge(1, asked^)),
        "the 1 live worker(s) that satisfy the action's platform are all smaller than"
        " its request (500 millicores, 7 bytes of memory, 2 GPU(s), 3 VM slot(s))",
    )
    assert_equal(
        String(Unservable.TooLarge(2, Resources.new(500, 7).with_disk_bytes(4096))),
        "the 2 live worker(s) that satisfy the action's platform are all smaller than"
        " its request (500 millicores, 7 bytes of memory, 0 GPU(s), 0 VM slot(s),"
        " 4096 bytes of disk)",
    )


def test_a_cordoned_sentence_names_each_worker_and_each_phase_but_serving() raises:
    var only_cordoned = List[HeldWorker]()
    only_cordoned.append(HeldWorker(_w("m"), NodePhase.Serving()))
    only_cordoned.append(HeldWorker(_w("n"), NodePhase.Serving()))
    assert_equal(
        String(Unservable.Cordoned(only_cordoned^)),
        "every live worker that can run it is cordoned: m, n",
    )
    var mixed = List[HeldWorker]()
    mixed.append(HeldWorker(_w("m"), NodePhase.Serving()))
    mixed.append(HeldWorker(_w("n"), NodePhase.Quarantined("dirty")))
    assert_equal(
        String(Unservable.Cordoned(mixed^)),
        "every live worker that can run it is cordoned or not serving: m, n"
        " (quarantined)",
    )


def test_a_probe_reads_as_its_refusal() raises:
    var refusal = ProbeRefusal.UnknownHost(_w("a"))
    var cause = Unservable.Probe(refusal.copy())
    assert_equal(String(cause), "probe host a is not a live worker")
    assert_true(cause.is_probe())
    assert_true(cause.refusal().value() == refusal)
    assert_false(Bool(Unservable.NoWorker().refusal()))


def test_equality_is_structural_over_the_variant_and_every_field() raises:
    var causes = List[Unservable]()
    causes.append(Unservable.NoWorker())
    causes.append(Unservable.EveryWorkerCordoned())
    causes.append(Unservable.EveryWorkerHeldBack())
    causes.append(Unservable.NoDriver(3, LeaseKind.Vm))
    causes.append(
        Unservable.PlatformMismatch(2, False, LeaseKind.Action, _w("x"), ["a", "b"])
    )
    causes.append(Unservable.TooLarge(1, Resources.new(500, 7)))
    var held = List[HeldWorker]()
    held.append(HeldWorker(_w("m"), NodePhase.Serving()))
    causes.append(Unservable.Cordoned(held^))
    causes.append(Unservable.Probe(ProbeRefusal.UnknownHost(_w("a"))))
    for i in range(len(causes)):
        var flags = List[Bool]()
        flags.append(causes[i].is_no_worker())
        flags.append(causes[i].is_every_worker_cordoned())
        flags.append(causes[i].is_every_worker_held_back())
        flags.append(causes[i].is_no_driver())
        flags.append(causes[i].is_platform_mismatch())
        flags.append(causes[i].is_too_large())
        flags.append(causes[i].is_cordoned())
        flags.append(causes[i].is_probe())
        for j in range(len(flags)):
            assert_equal(flags[j], i == j)
        for j in range(len(causes)):
            assert_equal(causes[i] == causes[j], i == j)
            assert_equal(causes[i] != causes[j], i != j)
    # The same variant differs by each field it carries.
    assert_true(Unservable.NoDriver(3, LeaseKind.Vm) != Unservable.NoDriver(2, LeaseKind.Vm))
    assert_true(Unservable.NoDriver(3, LeaseKind.Vm) != Unservable.NoDriver(3, LeaseKind.Action))
    var base = Unservable.PlatformMismatch(2, False, LeaseKind.Action, _w("x"), ["a", "b"])
    assert_true(base == Unservable.PlatformMismatch(2, False, LeaseKind.Action, _w("x"), ["a", "b"]))
    assert_true(base != Unservable.PlatformMismatch(3, False, LeaseKind.Action, _w("x"), ["a", "b"]))
    assert_true(base != Unservable.PlatformMismatch(2, True, LeaseKind.Action, _w("x"), ["a", "b"]))
    assert_true(base != Unservable.PlatformMismatch(2, False, LeaseKind.Vm, _w("x"), ["a", "b"]))
    assert_true(base != Unservable.PlatformMismatch(2, False, LeaseKind.Action, _w("y"), ["a", "b"]))
    assert_true(base != Unservable.PlatformMismatch(2, False, LeaseKind.Action, _w("x"), ["b", "a"]))
    assert_true(Unservable.TooLarge(1, Resources.new(500, 7)) != Unservable.TooLarge(2, Resources.new(500, 7)))
    assert_true(Unservable.TooLarge(1, Resources.new(500, 7)) != Unservable.TooLarge(1, Resources.new(500, 8)))
    var a = List[HeldWorker]()
    a.append(HeldWorker(_w("m"), NodePhase.Serving()))
    var b = List[HeldWorker]()
    b.append(HeldWorker(_w("m"), NodePhase.Draining()))
    var c = List[HeldWorker]()
    c.append(HeldWorker(_w("n"), NodePhase.Serving()))
    assert_true(Unservable.Cordoned(a.copy()) == Unservable.Cordoned(a.copy()))
    assert_true(Unservable.Cordoned(a.copy()) != Unservable.Cordoned(b^))
    assert_true(Unservable.Cordoned(a.copy()) != Unservable.Cordoned(c^))
    assert_true(
        Unservable.Probe(ProbeRefusal.UnknownHost(_w("a")))
        != Unservable.Probe(ProbeRefusal.NotCordoned(_w("a")))
    )


def test_the_fields_of_a_variant_read_back() raises:
    var m = Unservable.PlatformMismatch(2, True, LeaseKind.Vm, _w("x"), ["a"])
    assert_equal(m.serving(), 2)
    assert_true(m.some_cannot_serve())
    assert_true(m.kind() == LeaseKind.Vm)
    assert_true(m.closest() == _w("x"))
    assert_equal(len(m.lacks()), 1)
    var d = Unservable.NoDriver(3, LeaseKind.Vm)
    assert_equal(d.live(), 3)
    var t = Unservable.TooLarge(4, Resources.new(500, 7))
    assert_equal(t.matching(), 4)
    assert_true(t.asked() == Resources.new(500, 7))
    var held = List[HeldWorker]()
    held.append(HeldWorker(_w("m"), NodePhase.Serving()))
    var c = Unservable.Cordoned(held^)
    assert_equal(len(c.workers()), 1)
    assert_true(c.workers()[0] == HeldWorker(_w("m"), NodePhase.Serving()))
    assert_true(c.workers()[0] != HeldWorker(_w("m"), NodePhase.Draining()))
    assert_true(c.workers()[0] != HeldWorker(_w("n"), NodePhase.Serving()))


def main() raises:
    test_display_of_each_variant_is_pinned()
    test_a_cordoned_sentence_names_each_worker_and_each_phase_but_serving()
    test_a_probe_reads_as_its_refusal()
    test_equality_is_structural_over_the_variant_and_every_field()
    test_the_fields_of_a_variant_read_back()
    print("test_unservable_display: PASS")
