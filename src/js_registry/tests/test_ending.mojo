# =============================================================================
# test_ending.mojo: `Registry.mark_ending`: a host whose release was under way
# before a restart is admitted already marked when it says hello again, and the
# shape a host announced is listed beside the one the pool books.
#
# The port of crates/js-registry/tests/ending.rs: every test.
#
# Catches: a mark held only on records the registry already has, a mark that
# stays forever on a name or that a second hello drops, a remove that returns
# early for an unknown host, a mark that waits for the host to be quiet, a
# claim taken from the pool's shape, and a mark refused for silence.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry import Binding, Busy
from js_registry.testing import (
    busy_is,
    cred,
    fixture,
    host,
    host_view,
    mark_text,
    taint_of,
    try_drain,
    try_release,
    try_remove,
)
from js_types import HostState
from js_wire import HeldRun, HeldState, Taint


# (ported)
def test_a_host_marked_before_its_hello_is_admitted_releasing() raises:
    var fx = fixture(2)
    fx.registry.mark_ending(host("a"))
    assert_equal(len(fx.registry.hosts()), 0)
    _ = fx.join("a", "t")
    _ = fx.join("b", "t")
    assert_equal(mark_text(fx, "a"), "Releasing")
    assert_true(host_view(fx, "a").state == HostState.Live)
    assert_equal(mark_text(fx, "b"), "none")
    assert_false(Bool(try_drain(fx, "b")))
    assert_equal(mark_text(fx, "b"), "Draining")


# (ported)
def test_the_mark_holds_across_hellos_until_the_host_is_removed() raises:
    var fx = fixture(1)
    fx.registry.mark_ending(host("a"))
    _ = fx.join("a", "t")
    fx.pass_grace()
    _ = fx.join("a", "t")
    assert_equal(mark_text(fx, "a"), "Releasing")
    assert_false(Bool(try_remove(fx, "a")))
    _ = fx.join("a", "t")
    assert_equal(mark_text(fx, "a"), "none")


# (ported)
def test_removing_a_host_that_never_said_hello_ends_its_mark() raises:
    var fx = fixture(1)
    fx.registry.mark_ending(host("a"))
    assert_false(Bool(try_remove(fx, "a")))
    _ = fx.join("a", "t")
    assert_equal(mark_text(fx, "a"), "none")


# (ported)
def test_marking_a_known_host_does_not_wait_for_its_runs() raises:
    var fx = fixture(1)
    _ = fx.join("a", "t")
    var listing = fx.heartbeat("a", 1)
    listing.held.append(HeldRun("r1", HeldState.Running))
    _ = fx.registry.heartbeat(listing, cred("t"))
    fx.registry.mark_ending(host("a"))
    assert_equal(mark_text(fx, "a"), "Releasing")
    assert_true(host_view(fx, "a").releasing)
    assert_false(Bool(try_remove(fx, "a")))
    assert_equal(len(fx.registry.hosts()), 0)


# (ported)
def test_a_host_lists_the_shape_it_announced() raises:
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    fx.beat("a", epoch)
    var a = host_view(fx, "a")
    assert_equal(a.claim.value().resources().cpu_millis(), UInt64(8000))
    assert_equal(a.claim.value().resources().memory_bytes(), UInt64(16) << 30)
    assert_equal(a.shape.resources().cpu_millis(), UInt64(8000))
    var binding = Binding(cred("t"), None).with_taint(Optional[Taint](taint_of("residue")))
    fx.registry.restore_tainted(host("b"), binding^)
    var b = host_view(fx, "b")
    assert_true(b.state == HostState.Awaiting)
    assert_false(Bool(b.claim))


# (ported)
def test_a_silent_host_that_books_nothing_is_drained_released_and_removed() raises:
    var fx = fixture(3)
    _ = fx.join("a", "t")
    fx.pass_grace()
    var binding = Binding(cred("t"), None).with_taint(Optional[Taint](taint_of("residue")))
    fx.registry.restore_tainted(host("b"), binding^)
    for name in ["a", "b"]:
        assert_true(host_view(fx, name).state != HostState.Live, name)
        assert_false(Bool(try_drain(fx, name)), name)
        assert_equal(mark_text(fx, name), "Draining", name)
        assert_false(Bool(try_release(fx, name)), name)
        assert_equal(mark_text(fx, name), "Releasing", name)
        assert_false(Bool(try_remove(fx, name)), name)
    assert_equal(len(fx.registry.hosts()), 0)


# (ported)
def test_a_silent_host_that_still_lists_a_run_is_not_drained() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var listing = fx.heartbeat("a", 1)
    listing.held.append(HeldRun("r1", HeldState.Running))
    _ = fx.registry.heartbeat(listing, cred("t"))
    fx.pass_grace()
    assert_true(host_view(fx, "a").state == HostState.Lost)
    assert_true(busy_is(try_drain(fx, "a"), Busy.Runs))
    assert_equal(mark_text(fx, "a"), "none")


def main() raises:
    test_a_host_marked_before_its_hello_is_admitted_releasing()
    test_the_mark_holds_across_hellos_until_the_host_is_removed()
    test_removing_a_host_that_never_said_hello_ends_its_mark()
    test_marking_a_known_host_does_not_wait_for_its_runs()
    test_a_host_lists_the_shape_it_announced()
    test_a_silent_host_that_books_nothing_is_drained_released_and_removed()
    test_a_silent_host_that_still_lists_a_run_is_not_drained()
    print("test_ending: PASS")
