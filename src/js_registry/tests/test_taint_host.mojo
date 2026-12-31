# =============================================================================
# test_taint_host.mojo: `Registry.taint_host`: the taint a caller puts on a host
# the registry holds, which the first taint of a host outranks like any other;
# and `Registry.clear_taint`, which ends it.
#
# The port of crates/js-registry/tests/taint_host.rs: every test.
#
# Catches: a call that overwrites the first taint, one that reports a taint it
# did not set, a call that inserts a record, a heartbeat that replaces a taint
# the server set, a clear that leaves the taint in the view or the bindings, a
# repeat that reports a clear it did not make, and a clear that leaves the host
# unable to be tainted again.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry.testing import (
    bound_taint,
    cred,
    fixture,
    host,
    host_view,
    same_taint,
    taint_of,
    taint_with,
)
from js_wire import Taint


def _taint(reason: String, run: Optional[String]) -> Taint:
    return taint_with(reason, run, Optional[String]())


# (ported)
def test_a_taint_is_set_once_and_the_first_reason_stands() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var first = _taint("host-job", Optional[String]("job-1"))
    assert_true(fx.registry.taint_host(host("a"), first.copy()))
    assert_true(same_taint(host_view(fx, "a").taint, Optional[Taint](first.copy())))
    assert_true(same_taint(bound_taint(fx, "a"), Optional[Taint](first.copy())))

    assert_false(fx.registry.taint_host(host("a"), _taint("residue", Optional[String]())))
    assert_true(same_taint(host_view(fx, "a").taint, Optional[Taint](first.copy())))
    assert_true(same_taint(bound_taint(fx, "a"), Optional[Taint](first.copy())))


# (ported)
def test_an_unknown_host_is_not_tainted() raises:
    var fx = fixture(2)
    assert_false(fx.registry.taint_host(host("a"), _taint("host-job", Optional[String]("job-1"))))
    assert_equal(len(fx.registry.hosts()), 0)


# (ported)
def test_a_heartbeat_taint_does_not_replace_a_set_taint() raises:
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    var first = _taint("host-job", Optional[String]("job-1"))
    assert_true(fx.registry.taint_host(host("a"), first.copy()))
    var beat = fx.heartbeat("a", epoch)
    beat.taint = Optional[Taint](_taint("residue", Optional[String]()))
    _ = fx.registry.heartbeat(beat, cred("t"))
    assert_true(same_taint(host_view(fx, "a").taint, Optional[Taint](first.copy())))
    assert_true(same_taint(bound_taint(fx, "a"), Optional[Taint](first.copy())))


# (ported)
def test_a_cleared_taint_is_returned_and_gone_from_the_view_and_the_bindings() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var first = _taint("host-job", Optional[String]("job-1"))
    assert_true(fx.registry.taint_host(host("a"), first.copy()))

    assert_true(same_taint(fx.registry.clear_taint(host("a")), Optional[Taint](first.copy())))
    assert_false(Bool(host_view(fx, "a").taint))
    assert_false(Bool(bound_taint(fx, "a")))
    assert_false(Bool(fx.registry.clear_taint(host("a"))))

    var second = _taint("residue", Optional[String]())
    assert_true(fx.registry.taint_host(host("a"), second.copy()))
    assert_true(same_taint(host_view(fx, "a").taint, Optional[Taint](second.copy())))


# (ported)
def test_clearing_an_unknown_host_changes_nothing() raises:
    var fx = fixture(2)
    assert_false(Bool(fx.registry.clear_taint(host("a"))))
    assert_equal(len(fx.registry.hosts()), 0)


def main() raises:
    test_a_taint_is_set_once_and_the_first_reason_stands()
    test_an_unknown_host_is_not_tainted()
    test_a_heartbeat_taint_does_not_replace_a_set_taint()
    test_a_cleared_taint_is_returned_and_gone_from_the_view_and_the_bindings()
    test_clearing_an_unknown_host_changes_nothing()
    print("test_taint_host: PASS")
