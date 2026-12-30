# Ported from crates/js-registry/tests/whole_prepare_exclusion.rs: every test,
# the table of reasons and the three that read the registry's own host
# (`own_host`) and taint it (`taint_after_prepare`).

from std.testing import assert_equal, assert_false, assert_true

from js_registry import Exclusion, prepare_exclusion
from js_registry.testing import Fixture, cred, fixture, host, taint_of
from js_registry.whole import prepare_taint
from js_types import Timestamp
from js_wire import RefusalReason, Taint


# (ported)
def test_every_reason_gives_the_exclusion_of_its_row() raises:
    var end = Timestamp.from_millis(5_000)
    var until = Optional[Exclusion](Exclusion.Until(end))
    assert_true(prepare_exclusion(Optional[RefusalReason](RefusalReason.NotQuiet), end).value() == until.value())
    assert_true(prepare_exclusion(Optional[RefusalReason](RefusalReason.NoiseOverBound), end).value() == until.value())
    assert_true(prepare_exclusion(Optional[RefusalReason](RefusalReason.SetupFailed), end).value() == until.value())
    assert_false(Bool(prepare_exclusion(Optional[RefusalReason](RefusalReason.HostUnsafe), end)))
    assert_true(
        prepare_exclusion(Optional[RefusalReason](RefusalReason.Unsupported), end).value() == Exclusion.ForLife()
    )
    assert_true(prepare_exclusion(Optional[RefusalReason](), end).value() == until.value())
    var later = Timestamp.from_millis(9_000)
    assert_true(prepare_exclusion(Optional[RefusalReason](), later).value() == Exclusion.Until(later))


def test_the_prepare_taint_is_host_unsafe_with_no_run_or_check() raises:
    var taint = prepare_taint()
    assert_equal(taint.reason, "host-unsafe")
    assert_false(Bool(taint.run_id))
    assert_false(Bool(taint.check))


def test_exclusions_order_until_before_for_life_and_print() raises:
    var a = Exclusion.Until(Timestamp.from_millis(1))
    var b = Exclusion.Until(Timestamp.from_millis(2))
    assert_true(a < b)
    assert_true(b < Exclusion.ForLife())
    assert_true(Exclusion.ForLife() > b)
    assert_true(a <= a and a >= a and a != b)
    assert_true(Exclusion.ForLife().is_for_life())
    assert_false(a.is_for_life())
    assert_false(Bool(Exclusion.ForLife().until()))
    assert_equal(a.until().value().millis(), UInt64(1))
    assert_true(String(Exclusion.ForLife()).byte_length() > 0)
    assert_true(String(a).byte_length() > 0)


def held_taint(fx: Fixture, name: String) raises -> Optional[Taint]:
    """The taint the registry holds for host `name`."""
    return fx.registry.own_host(host(name)).value().host.taint.copy()


# (ported)
def test_a_known_clean_host_is_tainted_host_unsafe_once() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var a = host("a")
    assert_false(Bool(held_taint(fx, "a")))

    assert_true(fx.registry.taint_after_prepare(a))
    var taint = held_taint(fx, "a").value().copy()
    assert_equal(taint.reason, "host-unsafe")
    assert_false(Bool(taint.run_id))
    assert_false(Bool(taint.check))
    var bound = fx.registry.bindings()
    assert_equal(bound.get(a).value().taint().value().reason, "host-unsafe")

    assert_false(fx.registry.taint_after_prepare(a))
    assert_equal(held_taint(fx, "a").value().reason, "host-unsafe")


# (ported)
def test_a_host_with_a_taint_of_its_own_keeps_it() raises:
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    var report = fx.heartbeat("a", epoch)
    report.taint = Optional[Taint](taint_of("residue"))
    _ = fx.registry.heartbeat(report, cred("t"))

    assert_false(fx.registry.taint_after_prepare(host("a")))
    assert_equal(held_taint(fx, "a").value().reason, "residue")


# (ported)
def test_an_unknown_host_is_left_alone() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var hosts = fx.registry.hosts()

    assert_false(fx.registry.taint_after_prepare(host("nobody")))
    var after = fx.registry.hosts()
    assert_equal(len(after), len(hosts))
    for i in range(len(hosts)):
        assert_true(after[i] == hosts[i])
    assert_false(Bool(fx.registry.own_host(host("nobody"))))
    assert_false(Bool(held_taint(fx, "a")))


def main() raises:
    test_every_reason_gives_the_exclusion_of_its_row()
    test_the_prepare_taint_is_host_unsafe_with_no_run_or_check()
    test_exclusions_order_until_before_for_life_and_print()
    test_a_known_clean_host_is_tainted_host_unsafe_once()
    test_a_host_with_a_taint_of_its_own_keeps_it()
    test_an_unknown_host_is_left_alone()
    print("test_whole_prepare_exclusion: PASS")
