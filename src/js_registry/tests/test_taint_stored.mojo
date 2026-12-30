# =============================================================================
# test_taint_stored.mojo: `Registry.take_stored_taint`: the taint a caller takes
# from the store a server shares with others, after its own conditional commit
# lost to another server's change.
#
# The port of crates/js-registry/tests/taint_stored.rs: every test.
#
# Catches: a call that keeps the registry's own taint over the store's, one that
# reports a change it did not make, one that leaves a taint the store no longer
# holds, a resync that drops a taint the agent's own word does not end, and a
# call that makes a host up.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry.testing import Fixture, bound_taint, fixture, host, host_view, same_taint, taint_of, taint_with
from js_wire import Taint


def _taint(reason: String, run: Optional[String]) -> Taint:
    return taint_with(reason, run, Optional[String]())


def _held(fx: Fixture, name: String) raises -> Optional[Taint]:
    return host_view(fx, name).taint.copy()


# (ported)
def test_the_stored_taint_replaces_the_held_one_and_fills_an_empty_host() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var a = host("a")
    var stored = _taint("residue", Optional[String]("r1"))
    assert_true(fx.registry.take_stored_taint(a, Optional[Taint](stored.copy())))
    assert_true(same_taint(_held(fx, "a"), Optional[Taint](stored.copy())))
    assert_false(fx.registry.take_stored_taint(a, Optional[Taint](stored.copy())))

    var newer = _taint("residue", Optional[String]("r2"))
    assert_true(fx.registry.take_stored_taint(a, Optional[Taint](newer.copy())))
    assert_true(same_taint(_held(fx, "a"), Optional[Taint](newer.copy())))
    assert_true(same_taint(bound_taint(fx, "a"), Optional[Taint](newer.copy())))


# (ported)
def test_a_store_that_holds_none_ends_the_held_taint() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var a = host("a")
    assert_false(fx.registry.take_stored_taint(a, Optional[Taint]()))
    assert_true(fx.registry.taint_host(a, _taint("residue", Optional[String]("r1"))))
    assert_true(fx.registry.take_stored_taint(a, Optional[Taint]()))
    assert_false(Bool(_held(fx, "a")))
    assert_false(Bool(bound_taint(fx, "a")))
    assert_false(fx.registry.take_stored_taint(a, Optional[Taint]()))


# (ported)
def test_a_taint_the_server_made_is_never_taken_from_the_store() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    _ = fx.join("b", "u")
    var a = host("a")
    var b = host("b")
    var job = _taint("host-job", Optional[String]("job-1"))
    assert_true(fx.registry.taint_host(a, job.copy()))
    assert_false(fx.registry.take_stored_taint(a, Optional[Taint]()))
    var other = Optional[Taint](_taint("residue", Optional[String]("r1")))
    assert_false(fx.registry.take_stored_taint(a, other.copy()))
    assert_true(same_taint(_held(fx, "a"), Optional[Taint](job.copy())))

    assert_true(fx.registry.taint_after_prepare(b))
    var prepared = _held(fx, "b")
    assert_true(Bool(prepared))
    assert_false(fx.registry.take_stored_taint(b, Optional[Taint]()))
    assert_false(fx.registry.take_stored_taint(b, other.copy()))
    assert_true(same_taint(_held(fx, "b"), prepared))


# (ported)
def test_an_unknown_host_takes_no_stored_taint() raises:
    var fx = fixture(2)
    var ghost = host("ghost")
    assert_false(fx.registry.take_stored_taint(ghost, Optional[Taint]()))
    assert_false(fx.registry.take_stored_taint(ghost, Optional[Taint](taint_of("residue"))))
    assert_equal(len(fx.registry.hosts()), 0)


def main() raises:
    test_the_stored_taint_replaces_the_held_one_and_fills_an_empty_host()
    test_a_store_that_holds_none_ends_the_held_taint()
    test_a_taint_the_server_made_is_never_taken_from_the_store()
    test_an_unknown_host_takes_no_stored_taint()
    print("test_taint_stored: PASS")
