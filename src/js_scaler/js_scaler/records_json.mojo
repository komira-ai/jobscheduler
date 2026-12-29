# =============================================================================
# records_json.mojo: the text of the records file: its writer, its reader and
# the error of either.
#
# The port of the serde side of crates/js-scaler/src/record.rs (`WireOut`,
# `WireIn`, `WireV1`, `Records::encode`, `Records::decode`, `RecordsError`).
#
# The file is one JSON document in serde_json's pretty form (`to_string_pretty`:
# two-space indent, `": "` after a key, one member or element to a line, `{}`
# and `[]` for an empty one, no newline at the end), version 2, with the members
# of every object in the order `encode_records` writes them. What is never
# written, so the release before this one (which refuses a key it does not
# know) reads what this one writes: `isa_level` of an offer, its accelerator
# facts, and `ends_at` of a record; `provider` of a record only when set; `go`,
# `pool_kinds`, `brake` and `cooled_offers` only while non-empty.
#
# The reader reads versions 1 to 2. It refuses what serde's
# `deny_unknown_fields` refuses (a key the object does not have: the top level,
# a record, a stored offer, a cooldown and a go) and ignores an unknown key of a
# brake and of an offer cool-down; it reads a missing `seen_live` as true, takes
# the last of a key repeated in an object (as `serde_json::Value` does), reads
# a count above what its field holds as an error and an instant above
# `i64::MAX` as `i64::MAX`.
#
# Differences from Rust: `encode_records` and `decode_records` are functions
# (a Mojo struct cannot name a module that names it); an error is a
# `RecordsError` of two kinds whose text is Rust's `Display`, the text of a
# format error being this reader's own and in serde's style; a struct that
# serde would also read from a JSON array of its members is read from an
# object only.
# =============================================================================

from json import (
    JSON_ARRAY,
    JSON_BOOL,
    JSON_NULL,
    JSON_NUMBER,
    JSON_OBJECT,
    JSON_STRING,
    JsonValue,
    parse_json_value,
    write_json_bool,
    write_json_null,
    write_json_string,
)
from js_elastic import AcquireId, InvalidId

from .hello import HelloDimension
from .millis import Millis
from .ordered import OrderedMap
from .record import Phase, Record, StoredExec, StoredOffer
from .records import (
    Brake,
    Cooldown,
    CooldownReason,
    Go,
    OfferCooldown,
    OLDEST,
    Records,
    TIMES_FROM,
    VERSION,
)


@fieldwise_init
struct RecordsError(Copyable, Movable, Equatable, Writable):
    """The records file could not be read."""

    # The text is not records of this version's shape.
    comptime FORMAT: UInt8 = 0
    # The file is of a version this reader does not read (or names none).
    comptime VERSION: UInt8 = 1

    # Which of the two it is.
    var _tag: UInt8
    # For a format error, what is wrong with the text.
    var message: String
    # For a version error, the version the file names, if it names a number.
    var found: Optional[UInt64]

    @staticmethod
    def format(message: String) -> Self:
        """The error of text that is not records of this version's shape."""
        return Self(_tag=Self.FORMAT, message=message.copy(), found=Optional[UInt64]())

    @staticmethod
    def version(found: Optional[UInt64]) -> Self:
        """The error of a file of a version this reader does not read."""
        return Self(_tag=Self.VERSION, message=String(""), found=found)

    def is_version(self) -> Bool:
        """Whether this is the error of a version."""
        return self._tag == Self.VERSION

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == Self.FORMAT:
            return self.message == other.message
        return self.found == other.found

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes Rust's `Display` text: `records: <message>`, or `records:
        version Some(3), this reader reads 1 to 2`."""
        if self._tag == Self.FORMAT:
            writer.write("records: ", self.message)
            return
        var shown = String("None")
        if self.found:
            shown = String("Some(", self.found.value(), ")")
        writer.write("records: version ", shown, ", this reader reads ", OLDEST, " to ", VERSION)


# ---- writing ---------------------------------------------------------------


def _object() -> JsonValue:
    return JsonValue.empty_object()


def _array() -> JsonValue:
    return JsonValue.empty_array()


def _put(mut object: JsonValue, key: String, var value: JsonValue):
    """Adds the member `key` last, in the order the file lists them."""
    object.obj_keys.append(key.copy())
    object.children.append(value^)


def _text(value: String) -> JsonValue:
    return JsonValue.from_string(value.copy())


def _opt_text(value: Optional[String]) -> JsonValue:
    if value:
        return JsonValue.from_string(value.value().copy())
    return JsonValue.null()


def _ms(value: Millis) -> JsonValue:
    return JsonValue.from_u64(value.as_millis())


def _opt_ms(value: Optional[Millis]) -> JsonValue:
    if value:
        return _ms(value.value())
    return JsonValue.null()


def _stored_offer_json(offer: StoredOffer) -> JsonValue:
    var out = _object()
    _put(out, "id", _text(offer.id))
    _put(out, "zone", _opt_text(offer.zone))
    _put(out, "cpu_millis", JsonValue.from_u64(offer.cpu_millis))
    _put(out, "memory_bytes", JsonValue.from_u64(offer.memory_bytes))
    _put(out, "disk_bytes", JsonValue.from_u64(offer.disk_bytes))
    _put(out, "gpus", JsonValue.from_u64(UInt64(offer.gpus)))
    _put(out, "gpu_class", _opt_text(offer.gpu_class))
    _put(out, "os", _text(offer.os))
    _put(out, "arch", _text(offer.arch))
    _put(out, "exec", _text(offer.exec.name()))
    return out^


def _record_json(record: Record) -> JsonValue:
    var out = _object()
    _put(out, "pool", _text(record.pool))
    if record.acquire:
        _put(out, "acquire", _text(record.acquire.value().as_str()))
    else:
        _put(out, "acquire", JsonValue.null())
    _put(out, "name", _text(record.name))
    _put(out, "offer", _stored_offer_json(record.offer))
    _put(out, "price_cents_per_hour", JsonValue.from_u64(record.price_cents_per_hour))
    _put(out, "phase", _text(record.phase.name()))
    _put(out, "since", _ms(record.since))
    _put(out, "launched_at", _ms(record.launched_at))
    _put(out, "token_expires", _opt_ms(record.token_expires))
    _put(out, "cloud_id", _opt_text(record.cloud_id))
    _put(out, "retry_at", _opt_ms(record.retry_at))
    _put(out, "attempt", JsonValue.from_u64(UInt64(record.attempt)))
    _put(out, "gone_at", _opt_ms(record.gone_at))
    _put(out, "registered", JsonValue.from_bool(record.registered))
    _put(out, "condemned", JsonValue.from_bool(record.condemned))
    _put(out, "clean_lists", JsonValue.from_u64(UInt64(record.clean_lists)))
    _put(out, "last_clean", _opt_ms(record.last_clean))
    _put(out, "seen_live", JsonValue.from_bool(record.seen_live))
    if record.provider:
        _put(out, "provider", _text(record.provider.value()))
    return out^


def _cooldown_json(cooldown: Cooldown) -> JsonValue:
    var out = _object()
    _put(out, "until", _ms(cooldown.until))
    _put(out, "reason", _text(cooldown.reason.name()))
    return out^


def _go_json(go: Go) -> JsonValue:
    var out = _object()
    _put(out, "at", _ms(go.at))
    _put(out, "settled", JsonValue.from_u64(go.settled))
    return out^


def _brake_json(brake: Brake) -> JsonValue:
    var out = _object()
    _put(out, "failures", JsonValue.from_u64(UInt64(brake.failures)))
    _put(out, "tripped_at", _opt_ms(brake.tripped_at))
    return out^


def _offer_cooldown_json(held: OfferCooldown) -> JsonValue:
    var out = _object()
    _put(out, "provider", _text(held.provider))
    _put(out, "offer", _text(held.offer))
    _put(out, "zone", _opt_text(held.zone))
    _put(out, "until", _ms(held.until))
    _put(out, "pool", _text(held.pool))
    _put(out, "host", _text(held.host))
    var failed = _array()
    for each in held.failed:
        failed.children.append(_text(each.name()))
    _put(out, "failed", failed^)
    return out^


def _indent(mut buf: List[UInt8], depth: Int):
    for _ in range(depth * 2):
        buf.append(0x20)


def _pretty(value: JsonValue, mut buf: List[UInt8], depth: Int):
    """Writes `value` as `serde_json::to_string_pretty` does."""
    if value.kind == JSON_NULL:
        write_json_null(buf)
    elif value.kind == JSON_BOOL:
        write_json_bool(buf, value.bool_val)
    elif value.kind == JSON_NUMBER:
        for b in value.text.as_bytes():
            buf.append(b)
    elif value.kind == JSON_STRING:
        write_json_string(buf, value.text)
    elif value.kind == JSON_ARRAY:
        if len(value.children) == 0:
            buf.append(0x5B)
            buf.append(0x5D)
            return
        buf.append(0x5B)
        buf.append(0x0A)
        for i in range(len(value.children)):
            _indent(buf, depth + 1)
            _pretty(value.children[i], buf, depth + 1)
            if i + 1 < len(value.children):
                buf.append(0x2C)
            buf.append(0x0A)
        _indent(buf, depth)
        buf.append(0x5D)
    else:
        if len(value.children) == 0:
            buf.append(0x7B)
            buf.append(0x7D)
            return
        buf.append(0x7B)
        buf.append(0x0A)
        for i in range(len(value.children)):
            _indent(buf, depth + 1)
            write_json_string(buf, value.obj_keys[i])
            buf.append(0x3A)
            buf.append(0x20)
            _pretty(value.children[i], buf, depth + 1)
            if i + 1 < len(value.children):
                buf.append(0x2C)
            buf.append(0x0A)
        _indent(buf, depth)
        buf.append(0x7D)


def encode_records(records: Records) -> String:
    """The file's text: JSON, versioned, with fields in a fixed order."""
    var root = _object()
    _put(root, "version", JsonValue.from_u64(UInt64(VERSION)))
    var instances = _array()
    for each in records.instances:
        instances.children.append(_record_json(each))
    _put(root, "instances", instances^)
    var cooldowns = _object()
    for i in range(len(records.cooldowns)):
        _put(cooldowns, records.cooldowns.key_at(i), _cooldown_json(records.cooldowns.value_at(i)))
    _put(root, "cooldowns", cooldowns^)
    var silent = _object()
    for i in range(len(records.silent_since)):
        _put(silent, records.silent_since.key_at(i), _ms(records.silent_since.value_at(i)))
    _put(root, "silent_since", silent^)
    var missing = _object()
    for i in range(len(records.missing_since)):
        _put(missing, records.missing_since.key_at(i), _ms(records.missing_since.value_at(i)))
    _put(root, "missing_since", missing^)
    _put(root, "last_step", _opt_ms(records.last_step))
    if len(records.go) > 0:
        var go = _object()
        for i in range(len(records.go)):
            _put(go, records.go.key_at(i), _go_json(records.go.value_at(i)))
        _put(root, "go", go^)
    if len(records.pool_kinds) > 0:
        var kinds = _object()
        for i in range(len(records.pool_kinds)):
            _put(kinds, records.pool_kinds.key_at(i), _text(records.pool_kinds.value_at(i)))
        _put(root, "pool_kinds", kinds^)
    if len(records.brake) > 0:
        var brakes = _object()
        for i in range(len(records.brake)):
            _put(brakes, records.brake.key_at(i), _brake_json(records.brake.value_at(i)))
        _put(root, "brake", brakes^)
    if len(records.cooled_offers) > 0:
        var cooled = _array()
        for each in records.cooled_offers:
            cooled.children.append(_offer_cooldown_json(each))
        _put(root, "cooled_offers", cooled^)
    var buf = List[UInt8]()
    _pretty(root, buf, 0)
    return String(unsafe_from_utf8=Span(buf))


# ---- reading ---------------------------------------------------------------


def _unexpected(value: JsonValue) -> String:
    """What serde calls the value it found, in "invalid type: ..."."""
    if value.kind == JSON_NULL:
        return String("null")
    if value.kind == JSON_BOOL:
        if value.bool_val:
            return String("boolean `true`")
        return String("boolean `false`")
    if value.kind == JSON_NUMBER:
        if value.is_integral_number():
            return String("integer `", value.text, "`")
        return String("floating point `", value.text, "`")
    if value.kind == JSON_STRING:
        return String("string \"", value.text, "\"")
    if value.kind == JSON_ARRAY:
        return String("sequence")
    return String("map")


def _invalid_type(value: JsonValue, expected: String) -> RecordsError:
    return RecordsError.format(String("invalid type: ", _unexpected(value), ", expected ", expected))


def _quoted_list(names: List[String]) -> String:
    var out = String("")
    for i in range(len(names)):
        if i > 0:
            out += ", "
        out += String("`", names[i], "`")
    return out^


def _unknown_variant(got: String, names: List[String]) -> RecordsError:
    var expected = String("expected one of ", _quoted_list(names))
    if len(names) == 2:
        expected = String("expected `", names[0], "` or `", names[1], "`")
    return RecordsError.format(String("unknown variant `", got, "`, ", expected))


def _expect_object(value: JsonValue, expected: String) raises RecordsError:
    if value.kind != JSON_OBJECT:
        raise _invalid_type(value, expected)


def _no_unknown(object: JsonValue, known: List[String]) raises RecordsError:
    """Refuses a key that is not in `known`, as `deny_unknown_fields` does."""
    for i in range(len(object.obj_keys)):
        var key = object.obj_keys[i].copy()
        var found = False
        for each in known:
            if each == key:
                found = True
        if not found:
            raise RecordsError.format(
                String("unknown field `", key, "`, expected one of ", _quoted_list(known))
            )


def _last(object: JsonValue, name: String) -> Int:
    """The index of the last member named `name`, or -1: a key given twice
    keeps its last value, as `serde_json::Value` holds it."""
    var i = len(object.obj_keys) - 1
    while i >= 0:
        if object.obj_keys[i] == name:
            return i
        i -= 1
    return -1


def _required(object: JsonValue, name: String) raises RecordsError -> Int:
    var at = _last(object, name)
    if at < 0:
        raise RecordsError.format(String("missing field `", name, "`"))
    return at


def _digits(text: String, limit: UInt64) -> Optional[UInt64]:
    """The decimal digits of `text` as a number of at most `limit`; None when a
    byte is not a digit, there is none, or the number is larger."""
    var b = text.as_bytes()
    if len(b) == 0:
        return Optional[UInt64]()
    var acc: UInt64 = 0
    for i in range(len(b)):
        var c = b[i]
        if c < 0x30 or c > 0x39:
            return Optional[UInt64]()
        var d = UInt64(c - 0x30)
        if acc > (limit - d) // 10:
            return Optional[UInt64]()
        acc = acc * 10 + d
    return Optional[UInt64](acc)


def _unsigned(value: JsonValue, limit: UInt64, expected: String) raises RecordsError -> UInt64:
    """`value` as an unsigned integer of at most `limit`: a JSON number of digits
    alone (a fraction, an exponent, a sign and a string are refused)."""
    if value.kind != JSON_NUMBER:
        raise _invalid_type(value, expected)
    var got = _digits(value.text, limit)
    if not got:
        if value.is_integral_number() and not value.text.startswith("-"):
            raise RecordsError.format(
                String("invalid value: integer `", value.text, "`, expected ", expected)
            )
        raise _invalid_type(value, expected)
    return got.value()


def _u64(value: JsonValue) raises RecordsError -> UInt64:
    return _unsigned(value, UInt64.MAX, "u64")


def _string(value: JsonValue) raises RecordsError -> String:
    if value.kind != JSON_STRING:
        raise _invalid_type(value, "a string")
    return value.text.copy()


def _bool(value: JsonValue) raises RecordsError -> Bool:
    if value.kind != JSON_BOOL:
        raise _invalid_type(value, "a boolean")
    return value.bool_val


def _millis(value: JsonValue) raises RecordsError -> Millis:
    """An instant: a `u64` that saturates at the largest instant."""
    return Millis.new(_u64(value))


def _req_string(object: JsonValue, name: String) raises RecordsError -> String:
    return _string(object.children[_required(object, name)])


def _req_u64(object: JsonValue, name: String) raises RecordsError -> UInt64:
    return _u64(object.children[_required(object, name)])


def _req_u32(object: JsonValue, name: String) raises RecordsError -> UInt32:
    return UInt32(_unsigned(object.children[_required(object, name)], UInt64(UInt32.MAX), "u32"))


def _req_bool(object: JsonValue, name: String) raises RecordsError -> Bool:
    return _bool(object.children[_required(object, name)])


def _req_ms(object: JsonValue, name: String) raises RecordsError -> Millis:
    return _millis(object.children[_required(object, name)])


def _opt_string(object: JsonValue, name: String) raises RecordsError -> Optional[String]:
    var at = _last(object, name)
    if at < 0 or object.children[at].kind == JSON_NULL:
        return Optional[String]()
    return Optional[String](_string(object.children[at]))


def _opt_millis(object: JsonValue, name: String) raises RecordsError -> Optional[Millis]:
    var at = _last(object, name)
    if at < 0 or object.children[at].kind == JSON_NULL:
        return Optional[Millis]()
    return Optional[Millis](_millis(object.children[at]))


def _known(names: String) -> List[String]:
    """The keys of `names`, a text of them separated by commas."""
    var out = List[String]()
    for piece in names.split(","):
        out.append(String(piece))
    return out^


def _stored_offer(value: JsonValue) raises RecordsError -> StoredOffer:
    _expect_object(value, "struct StoredOffer")
    _no_unknown(
        value,
        _known("id,zone,cpu_millis,memory_bytes,disk_bytes,gpus,gpu_class,os,arch,isa_level,exec"),
    )
    var exec_text = _req_string(value, "exec")
    var exec = StoredExec.parse(exec_text)
    if not exec:
        raise _unknown_variant(exec_text, _known("container,sandbox-exec"))
    return StoredOffer(
        id=_req_string(value, "id"),
        zone=_opt_string(value, "zone"),
        cpu_millis=_req_u64(value, "cpu_millis"),
        memory_bytes=_req_u64(value, "memory_bytes"),
        disk_bytes=_req_u64(value, "disk_bytes"),
        gpus=_req_u32(value, "gpus"),
        gpu_class=_opt_string(value, "gpu_class"),
        os=_req_string(value, "os"),
        arch=_req_string(value, "arch"),
        isa_level=_opt_string(value, "isa_level"),
        accelerator_facts=None,
        exec=exec.value(),
    )


def _acquire(object: JsonValue) raises RecordsError -> Optional[AcquireId]:
    """The acquire id, which the file must name (as text or null) and which is
    checked when it is read."""
    var value = object.children[_required(object, "acquire")].copy()
    if value.kind == JSON_NULL:
        return Optional[AcquireId]()
    var text = _string(value)
    try:
        return Optional[AcquireId](AcquireId.new(text))
    except bad:
        raise RecordsError.format(String(bad))


def _record(value: JsonValue) raises RecordsError -> Record:
    _expect_object(value, "struct Record")
    _no_unknown(
        value,
        _known("pool,acquire,name,offer,price_cents_per_hour,phase,since,launched_at,token_expires,cloud_id,retry_at,attempt,gone_at,registered,condemned,clean_lists,last_clean,seen_live,ends_at,provider"),
    )
    var phase_text = _req_string(value, "phase")
    var phase = Phase.parse(phase_text)
    if not phase:
        var names = List[String]()
        for each in Phase.all():
            names.append(each.name())
        raise _unknown_variant(phase_text, names)
    var seen_live = True
    var seen_at = _last(value, "seen_live")
    if seen_at >= 0:
        seen_live = _bool(value.children[seen_at])
    return Record(
        pool=_req_string(value, "pool"),
        acquire=_acquire(value),
        name=_req_string(value, "name"),
        offer=_stored_offer(value.children[_required(value, "offer")]),
        price_cents_per_hour=_req_u64(value, "price_cents_per_hour"),
        phase=phase.value(),
        since=_req_ms(value, "since"),
        launched_at=_req_ms(value, "launched_at"),
        token_expires=_opt_millis(value, "token_expires"),
        cloud_id=_opt_string(value, "cloud_id"),
        retry_at=_opt_millis(value, "retry_at"),
        attempt=_req_u32(value, "attempt"),
        gone_at=_opt_millis(value, "gone_at"),
        registered=_req_bool(value, "registered"),
        condemned=_req_bool(value, "condemned"),
        clean_lists=UInt8(
            _unsigned(value.children[_required(value, "clean_lists")], UInt64(UInt8.MAX), "u8")
        ),
        last_clean=_opt_millis(value, "last_clean"),
        seen_live=seen_live,
        ends_at=_opt_millis(value, "ends_at"),
        provider=_opt_string(value, "provider"),
    )


def _instances(value: JsonValue) raises RecordsError -> List[Record]:
    if value.kind != JSON_ARRAY:
        raise _invalid_type(value, "a sequence")
    var out = List[Record]()
    for i in range(len(value.children)):
        out.append(_record(value.children[i]))
    return out^


def _cooldown(value: JsonValue) raises RecordsError -> Cooldown:
    _expect_object(value, "struct Cooldown")
    _no_unknown(value, _known("until,reason"))
    var text = _req_string(value, "reason")
    var reason = CooldownReason.parse(text)
    if not reason:
        var names = List[String]()
        for each in CooldownReason.all():
            names.append(each.name())
        raise _unknown_variant(text, names)
    return Cooldown(until=_req_ms(value, "until"), reason=reason.value())


def _go(value: JsonValue) raises RecordsError -> Go:
    _expect_object(value, "struct Go")
    _no_unknown(value, _known("at,settled"))
    return Go(at=_req_ms(value, "at"), settled=_req_u64(value, "settled"))


def _brake(value: JsonValue) raises RecordsError -> Brake:
    """A brake, tolerantly: an unknown key is ignored and a missing one reads as
    empty."""
    _expect_object(value, "struct Brake")
    var failures = UInt32(0)
    var failures_at = _last(value, "failures")
    if failures_at >= 0:
        failures = UInt32(_unsigned(value.children[failures_at], UInt64(UInt32.MAX), "u32"))
    return Brake(failures=failures, tripped_at=_opt_millis(value, "tripped_at"))


def _offer_cooldown(value: JsonValue) raises RecordsError -> OfferCooldown:
    """An offer cool-down, tolerantly: an unknown key is ignored."""
    _expect_object(value, "struct OfferCooldown")
    var failed_value = value.children[_required(value, "failed")].copy()
    if failed_value.kind != JSON_ARRAY:
        raise _invalid_type(failed_value, "a sequence")
    var failed = List[HelloDimension]()
    for i in range(len(failed_value.children)):
        var text = _string(failed_value.children[i])
        var dimension = HelloDimension.parse(text)
        if not dimension:
            var names = List[String]()
            for each in HelloDimension.all():
                names.append(each.name())
            raise _unknown_variant(text, names)
        failed.append(dimension.value())
    return OfferCooldown(
        provider=_req_string(value, "provider"),
        offer=_req_string(value, "offer"),
        zone=_opt_string(value, "zone"),
        until=_req_ms(value, "until"),
        pool=_req_string(value, "pool"),
        host=_req_string(value, "host"),
        failed=failed^,
    )


def _cooldowns(value: JsonValue) raises RecordsError -> OrderedMap[String, Cooldown]:
    _expect_object(value, "a map")
    var out = OrderedMap[String, Cooldown]()
    for i in range(len(value.obj_keys)):
        out.insert(value.obj_keys[i].copy(), _cooldown(value.children[i]))
    return out^


def _instants(value: JsonValue) raises RecordsError -> OrderedMap[String, Millis]:
    _expect_object(value, "a map")
    var out = OrderedMap[String, Millis]()
    for i in range(len(value.obj_keys)):
        out.insert(value.obj_keys[i].copy(), _millis(value.children[i]))
    return out^


def _gos(value: JsonValue) raises RecordsError -> OrderedMap[String, Go]:
    _expect_object(value, "a map")
    var out = OrderedMap[String, Go]()
    for i in range(len(value.obj_keys)):
        out.insert(value.obj_keys[i].copy(), _go(value.children[i]))
    return out^


def _kinds(value: JsonValue) raises RecordsError -> OrderedMap[String, String]:
    _expect_object(value, "a map")
    var out = OrderedMap[String, String]()
    for i in range(len(value.obj_keys)):
        out.insert(value.obj_keys[i].copy(), _string(value.children[i]))
    return out^


def _brakes(value: JsonValue) raises RecordsError -> OrderedMap[String, Brake]:
    _expect_object(value, "a map")
    var out = OrderedMap[String, Brake]()
    for i in range(len(value.obj_keys)):
        out.insert(value.obj_keys[i].copy(), _brake(value.children[i]))
    return out^


def _cooled_offers(value: JsonValue) raises RecordsError -> List[OfferCooldown]:
    if value.kind != JSON_ARRAY:
        raise _invalid_type(value, "a sequence")
    var out = List[OfferCooldown]()
    for i in range(len(value.children)):
        out.append(_offer_cooldown(value.children[i]))
    return out^


def _version_of(root: JsonValue) -> Optional[UInt64]:
    """The `version` member as a non-negative integer, as `Value::as_u64` reads
    it; None for a root that is not an object, no such member, or a number that
    is not one."""
    if root.kind != JSON_OBJECT:
        return Optional[UInt64]()
    var at = _last(root, "version")
    if at < 0 or root.children[at].kind != JSON_NUMBER:
        return Optional[UInt64]()
    return _digits(root.children[at].text, UInt64.MAX)


def decode_records(text: String) raises RecordsError -> Records:
    """The records in `text`. A file of version 1 is read with no silent or
    missing times. Raises the version error for a file of another version,
    which is not guessed at, and the format error for text that is not
    records."""
    var root = JsonValue()
    try:
        root = parse_json_value(text)
    except bad:
        raise RecordsError.format(String(bad))
    var found = _version_of(root)
    var readable = False
    if found:
        readable = found.value() >= UInt64(OLDEST) and found.value() <= UInt64(VERSION)
    if not readable:
        raise RecordsError.version(found)
    var records = Records()
    if UInt32(found.value()) < TIMES_FROM:
        _no_unknown(root, _known("version,instances,cooldowns"))
        records.instances = _instances(root.children[_required(root, "instances")])
        records.cooldowns = _cooldowns(root.children[_required(root, "cooldowns")])
        return records^
    _no_unknown(
        root,
        _known("version,instances,cooldowns,silent_since,missing_since,last_step,go,pool_kinds,brake,cooled_offers"),
    )
    records.instances = _instances(root.children[_required(root, "instances")])
    records.cooldowns = _cooldowns(root.children[_required(root, "cooldowns")])
    records.silent_since = _instants(root.children[_required(root, "silent_since")])
    records.missing_since = _instants(root.children[_required(root, "missing_since")])
    records.last_step = _opt_millis(root, "last_step")
    var go_at = _last(root, "go")
    if go_at >= 0:
        records.go = _gos(root.children[go_at])
    var kinds_at = _last(root, "pool_kinds")
    if kinds_at >= 0:
        records.pool_kinds = _kinds(root.children[kinds_at])
    var brake_at = _last(root, "brake")
    if brake_at >= 0:
        records.brake = _brakes(root.children[brake_at])
    var cooled_at = _last(root, "cooled_offers")
    if cooled_at >= 0:
        records.cooled_offers = _cooled_offers(root.children[cooled_at])
    return records^
