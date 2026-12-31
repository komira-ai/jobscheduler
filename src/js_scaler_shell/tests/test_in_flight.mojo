# =============================================================================
# test_in_flight.mojo: the launches whose provider call is out.
#
# New tests for crates/js-lease-server/src/scaler/in_flight.rs, which has none of
# its own (the Rust server reads it through the operator's listing of the
# providers): an entry is put in just before the provider is called, with the
# time of the server's clock then, and taken out as soon as the call returns or
# raises, so it holds only calls in progress.
#
# Catches: an entry that stays after its call landed (the listing would show a
# launch that is over for ever), one that stays when the call raised, an entry
# missing while the call is out, a launch listed with another launch's pool,
# host, offer, zone or time, and a list that is not ordered by acquire id.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId
from js_scaler import AcquirePlan
from js_scaler.fixtures import at, offer
from js_scaler_shell.in_flight import Out
from js_types import ProviderId


def _plan(acquire: String, name: String, zone: Optional[String]) raises -> AcquirePlan:
    var chosen = offer("a10", 60)
    chosen.zone = zone.copy()
    return AcquirePlan(
        acquire=AcquireId.new(acquire),
        attempt=0,
        pool=String("gpu"),
        provider=ProviderId.new("cloud"),
        name=name.copy(),
        offer=chosen^,
        lifetime=Optional[UInt64](),
    )


def _call_that_raises(flight: Out, plan: AcquirePlan) raises:
    """A provider call that fails: the entry is ended in `finally`, as the
    shell's launch ends it."""
    var landing = flight.begin(plan, at(5))
    try:
        raise Error("the provider is down")
    finally:
        landing.end()


def test_a_launch_is_listed_while_its_call_is_out() raises:
    """(new) From `begin` until the landing ends, the launch is listed with the
    pool, the name given to the machine, the offer's id, its zone and the time
    the provider was called."""
    var out = Out()
    assert_equal(len(out.now()), 0)
    var landing = out.begin(_plan("gpu-1", "js-one", Optional[String]("z1")), at(7))
    var listed = out.now()
    assert_equal(len(listed), 1)
    assert_equal(listed[0].pool, "gpu")
    assert_equal(listed[0].host, "js-one")
    assert_equal(listed[0].offer, "a10")
    assert_equal(listed[0].zone.value(), "z1")
    assert_true(listed[0].since == at(7))
    landing.end()
    assert_equal(len(out.now()), 0)


def test_a_landed_launch_is_not_listed() raises:
    """(new) Once the call returns and its landing ends, nothing is listed; a
    launch with no zone lists none."""
    var out = Out()
    var landing = out.begin(_plan("gpu-1", "js-one", Optional[String]()), at(1))
    assert_false(Bool(out.now()[0].zone))
    landing.end()
    assert_equal(len(out.now()), 0)
    var again = out.begin(_plan("gpu-1", "js-one", Optional[String]()), at(2))
    assert_equal(len(out.now()), 1)
    assert_true(out.now()[0].since == at(2))
    again.end()
    assert_equal(len(out.now()), 0)


def test_a_launch_that_ends_by_a_raise_is_not_listed() raises:
    """(new) A call that raises leaves no entry behind, so the listing never
    shows a launch whose call failed; the raise itself reaches the caller."""
    var out = Out()
    var raised = False
    try:
        _call_that_raises(out, _plan("gpu-1", "js-one", Optional[String]("z1")))
    except e:
        raised = True
        assert_equal(String(e), "the provider is down")
    assert_true(raised)
    assert_equal(len(out.now()), 0)


def test_two_launches_are_listed_by_acquire_id() raises:
    """(new) Two calls out at once are two entries, ordered by acquire id whatever
    the order they began in; ending one leaves the other."""
    var out = Out()
    var second = out.begin(_plan("gpu-b", "js-b", Optional[String]()), at(2))
    var first = out.begin(_plan("gpu-a", "js-a", Optional[String]("z1")), at(1))
    var listed = out.now()
    assert_equal(len(listed), 2)
    assert_equal(listed[0].host, "js-a")
    assert_equal(listed[1].host, "js-b")
    first.end()
    listed = out.now()
    assert_equal(len(listed), 1)
    assert_equal(listed[0].host, "js-b")
    second.end()
    assert_equal(len(out.now()), 0)


def main() raises:
    test_a_launch_is_listed_while_its_call_is_out()
    print("test_a_launch_is_listed_while_its_call_is_out: PASS")
    test_a_landed_launch_is_not_listed()
    print("test_a_landed_launch_is_not_listed: PASS")
    test_a_launch_that_ends_by_a_raise_is_not_listed()
    print("test_a_launch_that_ends_by_a_raise_is_not_listed: PASS")
    test_two_launches_are_listed_by_acquire_id()
    print("test_two_launches_are_listed_by_acquire_id: PASS")
