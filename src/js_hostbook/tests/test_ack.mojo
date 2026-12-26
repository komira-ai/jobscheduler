# =============================================================================
# test_ack.mojo: `StartAck` and `Observed`.
#
# Ports `only_absent_frees_a_booking` (crates/js-provider/src/ack.rs) and adds
# the variants' payloads, their equality and their text, which Rust derives.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_hostbook import Observed, StartAck
from js_types import HostId, RefusalCode


def test_only_absent_frees_a_booking() raises:
    """Only an explicit absence frees a booking; Unknown and Present do
    not."""
    var host = HostId.new("h")
    assert_true(Observed.Absent().frees_booking())
    assert_false(Observed.Unknown().frees_booking())
    assert_false(Observed.Present(host^).frees_booking())


def test_an_observation_keeps_its_variant_and_host() raises:
    """Each observation says which variant it is, only Present carries a
    host, and two are equal when the variant and the host are."""
    var present = Observed.Present(HostId.new("a"))
    assert_true(present.is_present())
    assert_false(present.is_absent())
    assert_false(present.is_unknown())
    assert_true(present.host().value() == HostId.new("a"))
    assert_true(Observed.Absent().is_absent())
    assert_true(Observed.Unknown().is_unknown())
    assert_false(Bool(Observed.Absent().host()))
    assert_true(present == Observed.Present(HostId.new("a")))
    assert_false(present == Observed.Present(HostId.new("b")))
    assert_false(present == Observed.Absent())
    assert_true(Observed.Absent() == Observed.Absent())
    assert_false(Observed.Absent() == Observed.Unknown())
    assert_true(Observed.Unknown() == Observed.Unknown())


def test_a_start_ack_keeps_its_variant_and_payload() raises:
    """A started ack carries the host and no refusal, a refused one the code
    and no host, and two are equal when the variant and the payload are."""
    var started = StartAck.Started(HostId.new("a"))
    assert_true(started.is_started())
    assert_false(started.is_refused())
    assert_true(started.host().value() == HostId.new("a"))
    assert_false(Bool(started.refusal()))
    var refused = StartAck.Refused(RefusalCode.NoCapacity)
    assert_true(refused.is_refused())
    assert_false(refused.is_started())
    assert_true(refused.refusal().value() == RefusalCode.NoCapacity)
    assert_false(Bool(refused.host()))
    assert_true(started == StartAck.Started(HostId.new("a")))
    assert_false(started == StartAck.Started(HostId.new("b")))
    assert_false(started == refused)
    assert_true(refused == StartAck.Refused(RefusalCode.NoCapacity))
    assert_false(refused == StartAck.Refused(RefusalCode.NoFit))


def test_the_acks_write_their_variant() raises:
    """The text of an ack names its variant and payload."""
    assert_equal(String(Observed.Present(HostId.new("a"))), "Present { host: a }")
    assert_equal(String(Observed.Absent()), "Absent")
    assert_equal(String(Observed.Unknown()), "Unknown")
    assert_equal(String(StartAck.Started(HostId.new("a"))), "Started { host: a }")
    assert_equal(String(StartAck.Refused(RefusalCode.NoFit)), "Refused(" + String(RefusalCode.NoFit) + ")")


def test_a_value_built_from_raw_parts_never_fails() raises:
    """A tag without its payload, or an unknown tag, compares and writes
    without aborting."""
    var empty_started = StartAck(0, Optional[HostId](), Optional[RefusalCode]())
    var empty_refused = StartAck(1, Optional[HostId](), Optional[RefusalCode]())
    var bad_tag = StartAck(9, Optional[HostId](), Optional[RefusalCode]())
    assert_equal(String(empty_started), "Invalid")
    assert_equal(String(empty_refused), "Invalid")
    assert_equal(String(bad_tag), "Invalid")
    assert_true(empty_started == StartAck(0, Optional[HostId](), Optional[RefusalCode]()))
    assert_false(empty_started == StartAck.Started(HostId.new("a")))
    assert_false(empty_refused == StartAck.Refused(RefusalCode.NoFit))
    var empty_present = Observed(0, Optional[HostId]())
    var bad_observed = Observed(9, Optional[HostId]())
    assert_equal(String(empty_present), "Invalid")
    assert_equal(String(bad_observed), "Invalid")
    assert_true(empty_present == Observed(0, Optional[HostId]()))
    assert_false(empty_present == Observed.Present(HostId.new("a")))
    assert_false(Observed.Present(HostId.new("a")) == empty_present)


def main() raises:
    test_only_absent_frees_a_booking()
    test_an_observation_keeps_its_variant_and_host()
    test_a_start_ack_keeps_its_variant_and_payload()
    test_the_acks_write_their_variant()
    test_a_value_built_from_raw_parts_never_fails()
    print("test_ack: PASS")
