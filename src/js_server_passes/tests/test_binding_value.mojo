# =============================================================================
# test_binding_value.mojo: a host binding as the store and the file hold it:
# the entry's fields checked into a binding, the JSON value of a stored binding
# with the fields this build does not know kept, and the clock skew between the
# store and this server, which moves a cordon end from one clock to the other.
#
# The port of the behaviour of `Entry`, `Stored`, `Skew`, `stored_value` of
# crates/js-lease-server/src/agent_state.rs and of `encode`, `field` and
# `decode` of crates/js-lease-server/src/host_keys.rs, which the Rust tests
# reach through the tests of agent_state_unit_tests.rs and
# agent_state_clock_tests.rs; the tests are the Mojo port's own, named for what
# each value does.
#
# Catches a binding that comes back as another one from its entry, an entry
# that is taken for a binding although a part of it is wrong, a stored value
# that is read although it is not the fields of a binding, and a reason that
# repeats the value; a field this build does not know that is dropped or that
# beats the one this build writes; a cordon end that moves past the range of a
# time, or that moves the wrong way between the clocks.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from json import JsonValue, parse_json_bytes
from js_jobs_suite.shared import Shared
from js_registry import Binding
from js_registry.credential import Credential
from js_server_passes.binding_value import BindingEntry, ExtraField, Skew, decode, key_of, stored_value
from js_server_passes.testing_rig import Under
from js_state import Flaw, StoreError
from js_state_conformance import FakeBackend
from js_types import HostId
from js_wire import InstanceIdentity, Taint

comptime _CREDENTIAL = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _entry(
    credential: String,
    provider: Optional[String] = None,
    instance_id: Optional[String] = None,
    reason: Optional[String] = None,
    run_id: Optional[String] = None,
    check: Optional[String] = None,
) -> BindingEntry:
    return BindingEntry(credential.copy(), provider.copy(), instance_id.copy(), reason.copy(), run_id.copy(), check.copy(), None)


def _refusal(var entry: BindingEntry, id: String = "a") raises -> String:
    """The reason the entry is refused for the host `id`."""
    try:
        _ = entry^.into_binding(id)
    except e:
        return e.message.copy()
    raise Error("the entry was accepted")


def _undecoded(text: String) raises -> String:
    """The reason `decode` refuses `text`."""
    try:
        _ = decode("hosts/binding/a", _bytes(text))
    except e:
        return e.message.copy()
    raise Error("the value was decoded")


def test_an_entry_of_a_binding_makes_the_binding_again() raises:
    """The entry of a binding with an instance, a taint and a cordon end holds
    each field, and makes the same binding for the same host; one of a bare
    binding holds none of them."""
    var bound = Binding(
        Credential.of_token("t"), Optional[InstanceIdentity](InstanceIdentity(String("aws"), String("i-0abc")))
    ).with_taint(Optional[Taint](Taint(String("residue"), Optional[String]("run-1"), Optional[String]("tmp")))).with_cordon(
        Optional[UInt64](77)
    )
    var entry = BindingEntry(bound)
    assert_equal(entry.credential, Credential.of_token("t").to_hex())
    assert_equal(entry.instance_provider.value(), "aws")
    assert_equal(entry.instance_id.value(), "i-0abc")
    assert_equal(entry.taint_reason.value(), "residue")
    assert_equal(entry.taint_run_id.value(), "run-1")
    assert_equal(entry.taint_check.value(), "tmp")
    assert_equal(entry.cordon_until_ms.value(), 77)
    var made = entry^.into_binding("host-a")
    assert_true(made[0] == HostId.new("host-a"), "the host")
    assert_true(made[1] == bound, "the binding")

    var bare = BindingEntry(Binding(Credential.of_token("t"), None))
    assert_false(Bool(bare.instance_provider))
    assert_false(Bool(bare.instance_id))
    assert_false(Bool(bare.taint_reason))
    assert_false(Bool(bare.cordon_until_ms))


def test_an_entry_with_a_part_wrong_is_refused() raises:
    """A host id that is not valid, a credential that is not a digest, half an
    instance and a taint with a run or a check but no reason are each refused
    with the fault named; a value kept with an instance of both parts and a
    taint of a reason is accepted."""
    assert_equal(_refusal(_entry(_CREDENTIAL), "Bad Id"), "a host id is not valid")
    assert_equal(_refusal(_entry("abc")), "a credential is not 64 lower-case hex digits")
    assert_equal(
        _refusal(_entry(_CREDENTIAL, provider=Optional[String]("aws"))), "an instance has only one of provider and id"
    )
    assert_equal(
        _refusal(_entry(_CREDENTIAL, instance_id=Optional[String]("i"))), "an instance has only one of provider and id"
    )
    assert_equal(
        _refusal(_entry(_CREDENTIAL, run_id=Optional[String]("r"))), "a taint has a run or a check but no reason"
    )
    assert_equal(
        _refusal(_entry(_CREDENTIAL, check=Optional[String]("c"))), "a taint has a run or a check but no reason"
    )
    var made = _entry(
        _CREDENTIAL, Optional[String]("aws"), Optional[String]("i"), Optional[String]("residue")
    ).into_binding("a")
    assert_true(Bool(made[1].instance()), "the instance")
    assert_equal(made[1].taint().value().reason, "residue")


def test_a_stored_value_reads_back_with_its_unknown_fields() raises:
    """A stored value holds the fields of a binding and, beside them, fields
    this build does not know, which `into_binding` hands back with the binding;
    a null field is an absent one."""
    var text = String('{"version":1,"credential":"') + _CREDENTIAL + String(
        '","instance_provider":null,"taint_reason":"residue","taint_run_id":"r","cordon_until_ms":null,'
        '"future":{"a":[1,2]},"note":"x"}'
    )
    var stored = decode("hosts/binding/a", _bytes(text))
    var made = stored.into_binding("a")
    assert_equal(made[1].taint().value().reason, "residue")
    assert_equal(made[1].taint().value().run_id.value(), "r")
    assert_false(Bool(made[1].instance()))
    assert_false(Bool(made[1].cordon_until_ms()))
    assert_equal(len(made[2]), 2)
    assert_equal(made[2][0].name, "future")
    assert_equal(made[2][1].name, "note")
    var copied = made[2][0].copy()
    assert_equal(copied.value.serialize(), '{"a":[1,2]}')
    assert_equal(key_of(HostId.new("a")), "hosts/binding/a")


def test_a_value_that_is_not_the_fields_of_a_binding_is_refused_by_key() raises:
    """A value that is not JSON, not an object, with no or a bad version, no
    credential or a field of the wrong type is refused with the reason that
    names the key and nothing of the value."""
    var reason = "hosts/binding/a does not hold this key's fields"
    var head = String('{"version":1,"credential":"') + _CREDENTIAL + '"'
    assert_equal(_undecoded("not json"), reason)
    assert_equal(_undecoded("[1]"), reason)
    assert_equal(_undecoded('{"credential":"' + _CREDENTIAL + '"}'), reason)
    assert_equal(_undecoded('{"version":-1,"credential":"' + _CREDENTIAL + '"}'), reason)
    assert_equal(_undecoded('{"version":1.5,"credential":"' + _CREDENTIAL + '"}'), reason)
    assert_equal(_undecoded('{"version":1}'), reason)
    assert_equal(_undecoded(head + ',"instance_provider":5}'), reason)
    assert_equal(_undecoded(head + ',"cordon_until_ms":-3}'), reason)
    assert_equal(_undecoded(head + ',"cordon_until_ms":"soon"}'), reason)
    assert_equal(len(decode("hosts/binding/a", _bytes(head + "}")).extra), 0)


def test_a_stored_value_has_the_fields_this_build_writes_in_name_order() raises:
    """The value of a binding holds every field it has, in name order, an absent
    field left out, a field this build writes over a kept one of the same name,
    and a kept field beside them."""
    var bound = Binding(
        Credential.of_token("t"), Optional[InstanceIdentity](InstanceIdentity(String("aws"), String("i-0abc")))
    ).with_taint(Optional[Taint](Taint(String("residue"), Optional[String]("run-1"), Optional[String]("tmp")))).with_cordon(
        Optional[UInt64](77)
    )
    var kept = List[ExtraField]()
    kept.append(ExtraField(String("zeta"), JsonValue.from_u64(3)))
    kept.append(ExtraField(String("credential"), JsonValue.from_string(String("old"))))
    kept.append(ExtraField(String("alpha"), JsonValue.from_string(String("a"))))
    var text = String(unsafe_from_utf8=Span(stored_value(bound, kept)))
    var want = String('{"alpha":"a","cordon_until_ms":77,"credential":"') + Credential.of_token("t").to_hex() + String(
        '","instance_id":"i-0abc","instance_provider":"aws","taint_check":"tmp","taint_reason":"residue",'
        '"taint_run_id":"run-1","version":1,"zeta":3}'
    )
    assert_equal(text, want)

    var bare = String(unsafe_from_utf8=Span(stored_value(Binding(Credential.of_token("t"), None), List[ExtraField]())))
    assert_equal(bare, String('{"credential":"') + Credential.of_token("t").to_hex() + '","version":1}')
    assert_true(parse_json_bytes(_bytes(bare)).serialize().byte_length() > 0, "it is JSON")


def test_a_cordon_end_moves_between_the_clocks_by_the_skew() raises:
    """A cordon end goes onto the store's clock by the skew and back by the
    same amount, a binding with none keeps none, an end that would pass the
    range of a time stops at it, and the skew is the store's clock less the
    server's."""
    var ahead = Skew(1_000)
    var behind = Skew(-1_000)
    var plain = Binding(Credential.of_token("t"), None)
    assert_false(Bool(ahead.to_store(plain.copy()).cordon_until_ms()))
    assert_false(Bool(ahead.to_server(plain.copy()).cordon_until_ms()))
    var ends = plain.copy().with_cordon(Optional[UInt64](5_000))
    assert_equal(ahead.to_store(ends.copy()).cordon_until_ms().value(), 6_000)
    assert_equal(ahead.to_server(ends.copy()).cordon_until_ms().value(), 4_000)
    assert_equal(behind.to_store(ends.copy()).cordon_until_ms().value(), 4_000)
    var near_end = plain.copy().with_cordon(Optional[UInt64](UInt64.MAX - 10))
    assert_equal(ahead.to_store(near_end^).cordon_until_ms().value(), UInt64.MAX)
    var near_zero = plain.copy().with_cordon(Optional[UInt64](10))
    assert_equal(ahead.to_server(near_zero.copy()).cordon_until_ms().value(), 0)
    assert_equal(behind.to_store(near_zero^).cordon_until_ms().value(), 0)
    assert_true(ahead == Skew(1_000), "equal skews")
    assert_true(ahead != behind, "unequal skews")

    var clock = ManualClock(7_000 * 1_000_000)
    var store = Under(Shared[FakeBackend.S](FakeBackend(Flaw.NONE).open(clock)))
    assert_equal(Skew.read(store, 4_000).ms, 3_000)
    store.fail_clock(True)
    var refused = String()
    try:
        _ = Skew.read(store, 4_000)
    except e:
        refused = e.message.copy()
    assert_true("injected" in refused, refused)


def main() raises:
    test_an_entry_of_a_binding_makes_the_binding_again()
    test_an_entry_with_a_part_wrong_is_refused()
    test_a_stored_value_reads_back_with_its_unknown_fields()
    test_a_value_that_is_not_the_fields_of_a_binding_is_refused_by_key()
    test_a_stored_value_has_the_fields_this_build_writes_in_name_order()
    test_a_cordon_end_moves_between_the_clocks_by_the_skew()
    print("test_binding_value: PASS")
