# =============================================================================
# binding_value.mojo: a host binding as the store and the file hold it: the
# entry (a file entry's fields), the JSON value of a stored binding with the
# fields this build does not know, and the clock skew between the store and
# this server.
#
# The port of `Entry`, `Stored`, `Skew` and `stored_value` of crates/js-lease-
# server/src/agent_state.rs and of `BINDINGS`, `encode`, `field` and `decode` of
# crates/js-lease-server/src/host_keys.rs. `binding_store` writes them, and
# `binding_file` writes the file.
#
# Differences from the Rust code:
# - A failure is a `BindingError` carrying the text Rust's `io::Error` or
#   `String` carries; a commit the store refused for a key's condition carries
#   the key (`refused_key`).
# - The fields of a stored value are written in name order, as a JSON object of
#   a sorted map is.
# =============================================================================

from json import JsonValue, parse_json_bytes
from js_registry import Binding
from js_registry.credential import Credential
from js_state import StoreTime, Store
from js_types import HostId
from js_wire import InstanceIdentity, Taint

comptime BINDINGS = "hosts/binding/"
"""The prefix of the host bindings in the store."""

comptime VERSION: UInt64 = 1
"""The version this build writes."""


struct BindingError(Copyable, Movable, Writable):
    """Why a binding could not be read or written: the words of the failure,
    and the key the store refused a write of when it refused for the key's
    condition (and did not fail)."""

    var message: String
    """What went wrong."""
    var refused_key: Optional[String]
    """The key the store refused the write of, when that is the cause."""

    def __init__(out self, message: String):
        """A failure with `message`."""
        self.message = message.copy()
        self.refused_key = Optional[String]()

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct ExtraField(Copyable, Movable):
    """A field of a stored value that this build does not know, kept to be
    written back."""

    var name: String
    """The field's name."""
    var value: JsonValue
    """The field's value."""

    def __init__(out self, var name: String, var value: JsonValue):
        """The field `name` holding `value`."""
        self.name = name^
        self.value = value^

    def __init__(out self, *, copy: Self):
        """A copy of `copy`."""
        self.name = copy.name.copy()
        self.value = copy.value.copy()


def key_of(host: HostId) -> String:
    """The key of `host`'s binding."""
    return String(BINDINGS) + String(host.as_str())


# --- the entry: a binding as a file or the store holds it ----------------------


struct BindingEntry(Copyable, Movable):
    """A binding's fields as a file entry holds them (the host id is the
    entry's, or the store's key)."""

    var credential: String
    var instance_provider: Optional[String]
    var instance_id: Optional[String]
    var taint_reason: Optional[String]
    var taint_run_id: Optional[String]
    var taint_check: Optional[String]
    var cordon_until_ms: Optional[UInt64]

    def __init__(out self, binding: Binding):
        """The entry of `binding`."""
        var instance = binding.instance()
        var taint = binding.taint()
        self.credential = binding.credential().to_hex()
        self.instance_provider = Optional[String]()
        self.instance_id = Optional[String]()
        if instance:
            self.instance_provider = Optional[String](instance.value().provider.copy())
            self.instance_id = Optional[String](instance.value().instance_id.copy())
        self.taint_reason = Optional[String]()
        self.taint_run_id = Optional[String]()
        self.taint_check = Optional[String]()
        if taint:
            self.taint_reason = Optional[String](taint.value().reason.copy())
            self.taint_run_id = taint.value().run_id.copy()
            self.taint_check = taint.value().check.copy()
        self.cordon_until_ms = binding.cordon_until_ms()

    def __init__(
        out self,
        var credential: String,
        var instance_provider: Optional[String],
        var instance_id: Optional[String],
        var taint_reason: Optional[String],
        var taint_run_id: Optional[String],
        var taint_check: Optional[String],
        cordon_until_ms: Optional[UInt64],
    ):
        """An entry of the fields read from a file or a stored value."""
        self.credential = credential^
        self.instance_provider = instance_provider^
        self.instance_id = instance_id^
        self.taint_reason = taint_reason^
        self.taint_run_id = taint_run_id^
        self.taint_check = taint_check^
        self.cordon_until_ms = cordon_until_ms

    def into_binding(var self, id: String) raises BindingError -> Tuple[HostId, Binding]:
        """The binding of the host `id` this entry holds, checked: a host id
        that is valid, a credential of 64 lower-case hex digits, an instance
        with both its provider and its id or neither, a taint with a reason
        when it holds a run or a check."""
        var host: HostId
        try:
            host = HostId.new(id)
        except:
            raise BindingError("a host id is not valid")
        var credential = Credential.from_hex(self.credential)
        if not credential:
            raise BindingError("a credential is not 64 lower-case hex digits")
        var instance = Optional[InstanceIdentity]()
        if self.instance_provider and self.instance_id:
            instance = Optional[InstanceIdentity](
                InstanceIdentity(self.instance_provider.value().copy(), self.instance_id.value().copy())
            )
        elif self.instance_provider or self.instance_id:
            raise BindingError("an instance has only one of provider and id")
        var taint = Optional[Taint]()
        if self.taint_reason:
            taint = Optional[Taint](
                Taint(self.taint_reason.value().copy(), self.taint_run_id.copy(), self.taint_check.copy())
            )
        elif self.taint_run_id or self.taint_check:
            raise BindingError("a taint has a run or a check but no reason")
        var binding = Binding(credential.value().copy(), instance^).with_taint(taint^)
        return (host^, binding^.with_cordon(self.cordon_until_ms))


# --- the stored value: JSON ----------------------------------------------------


struct Stored(Movable):
    """A binding as the store holds it under `hosts/binding/<host id>`: the
    fields of a file entry but the id, and the fields this build does not
    know."""

    var entry: BindingEntry
    var extra: List[ExtraField]

    def __init__(out self, var entry: BindingEntry, var extra: List[ExtraField]):
        self.entry = entry^
        self.extra = extra^

    def into_binding(self, id: String) raises BindingError -> Tuple[HostId, Binding, List[ExtraField]]:
        """The binding of the host `id` this value holds, checked as a file
        entry is, and the fields kept with it."""
        var made = self.entry.copy().into_binding(id)
        return (made[0].copy(), made[1].copy(), self.extra.copy())


def _known(name: String) -> Bool:
    return (
        name == "version"
        or name == "credential"
        or name == "instance_provider"
        or name == "instance_id"
        or name == "taint_reason"
        or name == "taint_run_id"
        or name == "taint_check"
        or name == "cordon_until_ms"
    )


def _text_field(value: JsonValue, name: String) raises -> Optional[String]:
    """The string field `name` of an object; none when it is absent or null."""
    if not value.has(name):
        return Optional[String]()
    var field = value.get(name)
    if field.is_null():
        return Optional[String]()
    if not field.is_string():
        raise Error("not a string")
    return Optional[String](field.as_string())


def _number(field: JsonValue) raises -> UInt64:
    """A whole number of 0 or more."""
    if not field.is_integral_number() or field.serialize().startswith("-"):
        raise Error("not a u64")
    return field.as_uint64()


def _decoded(bytes: List[UInt8]) raises -> Stored:
    """`decode`, raising the plain `Error` of whatever is wrong."""
    var value = parse_json_bytes(bytes)
    if not value.is_object():
        raise Error("not an object")
    _ = _number(value.get("version"))
    var credential = value.get("credential").as_string()
    var cordon = Optional[UInt64]()
    if value.has("cordon_until_ms") and not value.get("cordon_until_ms").is_null():
        cordon = Optional[UInt64](_number(value.get("cordon_until_ms")))
    var entry = BindingEntry(
        credential^,
        _text_field(value, "instance_provider"),
        _text_field(value, "instance_id"),
        _text_field(value, "taint_reason"),
        _text_field(value, "taint_run_id"),
        _text_field(value, "taint_check"),
        cordon,
    )
    var extra = List[ExtraField]()
    for i in range(value.num_members()):
        var name = value.key_at(i)
        if not _known(name):
            extra.append(ExtraField(name^, value.value_at(i)))
    return Stored(entry^, extra^)


def decode(key: String, bytes: List[UInt8]) raises BindingError -> Stored:
    """The value at `key` as a binding's fields, or a reason that names the key
    and nothing of the value (`host_keys::decode`)."""
    try:
        return _decoded(bytes)
    except:
        raise BindingError(key + " does not hold this key's fields")


def _put(mut fields: List[ExtraField], var name: String, var value: JsonValue):
    """Adds the field `name`, replacing a field of that name."""
    for i in range(len(fields)):
        if fields[i].name == name:
            fields[i] = ExtraField(name^, value^)
            return
    fields.append(ExtraField(name^, value^))


def stored_value(binding: Binding, extra: List[ExtraField]) raises BindingError -> List[UInt8]:
    """The value of a host's key that holds `binding`, over the fields `extra`
    kept: the fields this build writes win over a kept one of the same name, an
    absent field is left out, and the fields are in name order."""
    var entry = BindingEntry(binding)
    var fields = List[ExtraField]()
    for field in extra:
        _put(fields, field.name.copy(), field.value.copy())
    _put(fields, "version", JsonValue.from_u64(VERSION))
    _put(fields, "credential", JsonValue.from_string(entry.credential.copy()))
    if entry.instance_provider:
        _put(fields, "instance_provider", JsonValue.from_string(entry.instance_provider.value().copy()))
    if entry.instance_id:
        _put(fields, "instance_id", JsonValue.from_string(entry.instance_id.value().copy()))
    if entry.taint_reason:
        _put(fields, "taint_reason", JsonValue.from_string(entry.taint_reason.value().copy()))
    if entry.taint_run_id:
        _put(fields, "taint_run_id", JsonValue.from_string(entry.taint_run_id.value().copy()))
    if entry.taint_check:
        _put(fields, "taint_check", JsonValue.from_string(entry.taint_check.value().copy()))
    if entry.cordon_until_ms:
        _put(fields, "cordon_until_ms", JsonValue.from_u64(entry.cordon_until_ms.value()))
    # Name order, as a JSON object of a sorted map is written.
    var order = List[Int]()
    for i in range(len(fields)):
        var at = len(order)
        for j in range(len(order)):
            if fields[i].name < fields[order[j]].name:
                at = j
                break
        order.insert(at, i)
    try:
        var object = JsonValue.empty_object()
        for n in range(len(order)):
            object.set_member(fields[order[n]].name.copy(), fields[order[n]].value.copy())
        var bytes = List[UInt8]()
        bytes.extend(Span(object.serialize().as_bytes()))
        return bytes^
    except e:
        raise BindingError(String(e))


# --- the clock skew ------------------------------------------------------------


def _shifted(ms: UInt64, by: Int64) -> UInt64:
    """`ms` moved by `by`, held to the range of a `UInt64`."""
    if by >= 0:
        var sum = ms + UInt64(by)
        if sum < ms:
            return UInt64.MAX
        return sum
    var less = UInt64(-by)
    if less > ms:
        return 0
    return ms - less


@fieldwise_init
struct Skew(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The store's clock less this server's, in milliseconds, as last read:
    what puts a time of this server's clock (a cordon end the registry holds)
    on the store's, and back."""

    var ms: Int64
    """The store's clock less the server's."""

    @staticmethod
    def read[S: Store](store: S, server_ms: UInt64) raises BindingError -> Skew:
        """The store's clock less `server_ms`, read now from `store`; raises
        when the store could not read its clock."""
        var at: StoreTime
        try:
            at = store.now()
        except e:
            raise BindingError(String(e))
        return Skew(Int64(at.ns // 1_000_000) - Int64(server_ms))

    def to_store(self, var binding: Binding) -> Binding:
        """`binding` with its cordon end on the store's clock, from this
        server's."""
        var until = binding.cordon_until_ms()
        var moved = Optional[UInt64]()
        if until:
            moved = Optional[UInt64](_shifted(until.value(), self.ms))
        return binding^.with_cordon(moved)

    def to_server(self, var binding: Binding) -> Binding:
        """`binding` with its cordon end on this server's clock, from the
        store's."""
        var until = binding.cordon_until_ms()
        var moved = Optional[UInt64]()
        if until:
            moved = Optional[UInt64](_shifted(until.value(), -self.ms))
        return binding^.with_cordon(moved)

    def __eq__(self, other: Self) -> Bool:
        return self.ms == other.ms

    def __ne__(self, other: Self) -> Bool:
        return self.ms != other.ms
