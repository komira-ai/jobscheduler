# =============================================================================
# wire.mojo: the JSON the API sends, reduced to the fields this package uses.
# Unknown fields are ignored, so the API may add fields; a field the
# documentation marks optional may be missing.
#
# The port of `wire.rs` of the Rust crate js-provider-lambdalabs: the three
# reads, the terminate, the launch and the firewall ruleset and ssh key calls.
# serde's strictness is rebuilt by hand: a required member missing
# or of another kind, a number that is not a non-negative integer where one
# goes, and a member named twice in an object that is a record are each
# `Malformed("unexpected answer shape (line L, column C)")`, which quotes
# nothing of the body.
#
# What differs from the Rust crate: the position of a shape error is the end
# of the body (serde names where the value that did not fit ends), and a
# syntax error is at komira's line and byte column (serde's column is one
# past); a record given as a JSON array, which serde reads by position, is a
# shape error.
# =============================================================================

from json import JsonValue, parse_json_value, write_json_string

from js_elastic import HostStatus

from .error import ApiError, ErrorCode, KEPT, plain
from .model import (
    Architecture,
    FirewallRuleset,
    Instance,
    InstanceId,
    InstanceTypeOffer,
    InvalidInstanceId,
    LaunchRequest,
    Region,
    SshKey,
    Tag,
)

comptime _MAX_U32: UInt64 = 4294967295
comptime _MAX_U64: UInt64 = 18446744073709551615


# --- errors ----------------------------------------------------------------------


def _shape() -> ApiError:
    """The shape error before the body names where it is: `Malformed` with no
    text, which `_placed` fills in."""
    return ApiError.Malformed(String())


def _line_column(text: String) -> String:
    """`line L, column C` of the end of `text`: the line is one past the line
    ends, the column the bytes after the last one."""
    var line = 1
    var column = 0
    for b in text.as_bytes():
        if b == 0x0A:
            line += 1
            column = 0
        else:
            column += 1
    return "line " + String(line) + ", column " + String(column)


def _number_after(text: String, marker: String) -> Int:
    """The number that follows `marker` in `text`, or 1."""
    var at = text.find(marker).or_else(-1)
    if at < 0:
        return 1
    var bytes = text.as_bytes()
    var i = at + marker.byte_length()
    var n = 0
    var any = False
    while i < len(bytes) and bytes[i] >= 0x30 and bytes[i] <= 0x39:
        n = n * 10 + Int(bytes[i] - 0x30)
        any = True
        i += 1
    if any:
        return n
    return 1


def _placed(error: ApiError, body: String) -> ApiError:
    """`error` with the position of the body in it when it is a bare shape
    error; any other error as it is."""
    if error.kind == ApiError.MALFORMED and error.text.byte_length() == 0:
        return ApiError.Malformed("unexpected answer shape (" + _line_column(body) + ")")
    return error.copy()


def _decode(body: String) raises ApiError -> JsonValue:
    """The JSON in `body`. A syntax error is `Malformed` with the line and the
    byte column of the first byte that is not JSON, and nothing else."""
    try:
        return parse_json_value(body)
    except e:
        var message = String(e)
        raise ApiError.Malformed(
            "unexpected answer shape (line "
            + String(_number_after(message, " at line "))
            + ", column "
            + String(_number_after(message, ", byte column "))
            + ")"
        )


# --- reading a document -------------------------------------------------------------


def _optional(object: JsonValue, key: String) -> Optional[JsonValue]:
    """The member `key` of `object`, none when it is not there."""
    if not object.is_object() or not object.has(key):
        return None
    try:
        return Optional[JsonValue](object.get(key))
    except:
        return None


def _field(object: JsonValue, key: String) raises ApiError -> JsonValue:
    """The member `key` of `object`, which must be an object that has it."""
    var found = _optional(object, key)
    if not found:
        raise _shape()
    return found.take()


def _at(array: JsonValue, i: Int) raises ApiError -> JsonValue:
    """The element `i` of `array`."""
    try:
        return array.element_at(i)
    except:
        raise _shape()


def _record(value: JsonValue) raises ApiError:
    """Checks that `value` is an object that names no member twice, as serde
    reads a struct."""
    if not value.is_object():
        raise _shape()
    var seen = List[String]()
    for i in range(value.num_members()):
        try:
            var key = value.key_at(i)
            for earlier in seen:
                if earlier == key:
                    raise _shape()
            seen.append(key^)
        except:
            raise _shape()


def _text(value: JsonValue) raises ApiError -> String:
    """The text of a JSON string."""
    if not value.is_string():
        raise _shape()
    try:
        return value.as_string()
    except:
        raise _shape()


def _unsigned(value: JsonValue, limit: UInt64) raises ApiError -> UInt64:
    """A JSON number that is a non-negative integer not above `limit`."""
    if not value.is_integral_number():
        raise _shape()
    var n = UInt64(0)
    try:
        n = value.as_uint64()
    except:
        raise _shape()
    if n > limit:
        raise _shape()
    return n


def _text_or_empty(object: JsonValue, key: String) raises ApiError -> String:
    """The string member `key`; empty when it is not there."""
    var found = _optional(object, key)
    if not found:
        return String()
    return _text(found.value())


def _text_or_none(object: JsonValue, key: String) raises ApiError -> Optional[String]:
    """The string member `key`; none when it is not there or is null."""
    var found = _optional(object, key)
    if not found or found.value().is_null():
        return None
    return Optional[String](_text(found.value()))


def _envelope(body: String) raises ApiError -> JsonValue:
    """The document of a `{"data": .., "page_token": ..}` answer, which must
    be an object that names no member twice."""
    var doc = _decode(body)
    _record(doc)
    return doc^


def _page_token(doc: JsonValue) raises ApiError -> Optional[String]:
    """The page token of an answer; none when it is not there or is null."""
    return _text_or_none(doc, "page_token")


# --- the instance types ---------------------------------------------------------------


def _region(value: JsonValue) raises ApiError -> Region:
    _record(value)
    return Region(_text(_field(value, "name")), _text_or_empty(value, "description"))


def _offer(value: JsonValue) raises ApiError -> InstanceTypeOffer:
    _record(value)
    var kind = _field(value, "instance_type")
    _record(kind)
    var specs = _field(kind, "specs")
    _record(specs)
    var name = _text(_field(kind, "name"))
    var description = _text_or_empty(kind, "description")
    var gpu_description = _text_or_empty(kind, "gpu_description")
    var price = _unsigned(_field(kind, "price_cents_per_hour"), _MAX_U64)
    var vcpus = _unsigned(_field(specs, "vcpus"), _MAX_U32)
    var memory_gib = _unsigned(_field(specs, "memory_gib"), _MAX_U32)
    var storage_gib = _unsigned(_field(specs, "storage_gib"), _MAX_U64)
    var gpus = _unsigned(_field(specs, "gpus"), _MAX_U32)
    var spelled = _text_or_empty(kind, "architecture")
    var architecture = Architecture.Other(plain(spelled, 40))
    if spelled == "x86_64":
        architecture = Architecture.X86_64()
    elif spelled == "arm64":
        architecture = Architecture.Arm64()
    var regions = List[Region]()
    var listed = _optional(value, "regions_with_capacity_available")
    if listed:
        if not listed.value().is_array():
            raise _shape()
        for i in range(listed.value().array_len()):
            regions.append(_region(_at(listed.value(), i)))
    return InstanceTypeOffer(
        name=name^,
        description=description^,
        gpu_description=gpu_description^,
        price_cents_per_hour=price,
        vcpus=Int(vcpus),
        memory_gib=Int(memory_gib),
        storage_gib=Int(storage_gib),
        gpus=Int(gpus),
        architecture=architecture^,
        regions=regions^,
    )


def _offers(body: String) raises ApiError -> List[InstanceTypeOffer]:
    var doc = _envelope(body)
    _ = _page_token(doc)
    var data = _field(doc, "data")
    if not data.is_object():
        raise _shape()
    # A map's values come in key order, then the offers are ordered by name;
    # the second order is stable.
    var keys = List[String]()
    var found = List[InstanceTypeOffer]()
    for i in range(data.num_members()):
        var key = String()
        var member = JsonValue.null()
        try:
            key = data.key_at(i)
            member = data.value_at(i)
        except:
            raise _shape()
        var offer = _offer(member)
        var at = len(keys)
        while at > 0 and keys[at - 1] > key:
            at -= 1
        keys.insert(at, key^)
        found.insert(at, offer^)
    var ordered = List[InstanceTypeOffer]()
    for offer in found:
        var at = len(ordered)
        while at > 0 and ordered[at - 1].name > offer.name:
            at -= 1
        ordered.insert(at, offer.copy())
    return ordered^


def offers(body: String) raises ApiError -> List[InstanceTypeOffer]:
    """The instance types of a `GET /instance-types` body, ordered by name.

    Raises `ApiError.Malformed` when the body is not the documented shape."""
    try:
        return _offers(body)
    except e:
        raise _placed(e, body)


# --- the instances --------------------------------------------------------------------


struct _WireInstance(Copyable, Movable):
    """One instance as the body spells it, before its id is checked."""

    var id: String
    var name: Optional[String]
    var ip: Optional[String]
    var private_ip: Optional[String]
    var status: String
    var region: String
    var instance_type: String
    var hostname: Optional[String]
    var first_healthy: Optional[String]
    var tags: List[Tag]

    def __init__(
        out self,
        var id: String,
        var name: Optional[String],
        var ip: Optional[String],
        var private_ip: Optional[String],
        var status: String,
        var region: String,
        var instance_type: String,
        var hostname: Optional[String],
        var first_healthy: Optional[String],
        var tags: List[Tag],
    ):
        self.id = id^
        self.name = name^
        self.ip = ip^
        self.private_ip = private_ip^
        self.status = status^
        self.region = region^
        self.instance_type = instance_type^
        self.hostname = hostname^
        self.first_healthy = first_healthy^
        self.tags = tags^


def _wire_instance(value: JsonValue) raises ApiError -> _WireInstance:
    _record(value)
    var id = _text(_field(value, "id"))
    var name = _text_or_none(value, "name")
    var ip = _text_or_none(value, "ip")
    var private_ip = _text_or_none(value, "private_ip")
    var status = _text(_field(value, "status"))
    var region_value = _field(value, "region")
    _record(region_value)
    var region = _text(_field(region_value, "name"))
    var type_value = _field(value, "instance_type")
    _record(type_value)
    var instance_type = _text(_field(type_value, "name"))
    var hostname = _text_or_none(value, "hostname")
    var first_healthy = _text_or_none(value, "first_healthy")
    var tags = List[Tag]()
    var listed = _optional(value, "tags")
    if listed and not listed.value().is_null():
        if not listed.value().is_array():
            raise _shape()
        for i in range(listed.value().array_len()):
            var tag = _at(listed.value(), i)
            _record(tag)
            tags.append(Tag(_text(_field(tag, "key")), _text(_field(tag, "value"))))
    return _WireInstance(
        id^, name^, ip^, private_ip^, status^, region^, instance_type^, hostname^, first_healthy^, tags^
    )


def _id(text: String) raises ApiError -> InstanceId:
    """The instance id `text`, or the malformed answer that says it is not
    one."""
    try:
        return InstanceId.new(text)
    except:
        raise ApiError.Malformed("an instance id of an unexpected form")


def _instance(wire: _WireInstance) raises ApiError -> Instance:
    var id = _id(wire.id)
    var first_healthy = Optional[Int64]()
    if wire.first_healthy:
        first_healthy = rfc3339_millis(wire.first_healthy.value())
    return Instance(
        id=id^,
        name=wire.name.copy(),
        status=HostStatus.parse(wire.status),
        region=wire.region.copy(),
        instance_type=wire.instance_type.copy(),
        ip=wire.ip.copy(),
        private_ip=wire.private_ip.copy(),
        hostname=wire.hostname.copy(),
        first_healthy=first_healthy,
        tags=wire.tags.copy(),
    )


def _instances(body: String) raises ApiError -> List[Instance]:
    var doc = _envelope(body)
    var data = _field(doc, "data")
    if not data.is_array():
        raise _shape()
    var token = _page_token(doc)
    var rows = List[_WireInstance]()
    for i in range(data.array_len()):
        rows.append(_wire_instance(_at(data, i)))
    if token and token.value().byte_length() > 0:
        raise ApiError.Incomplete()
    var found = List[Instance]()
    for i in range(len(rows)):
        found.append(_instance(rows[i]))
    return found^


def instances(body: String) raises ApiError -> List[Instance]:
    """The instances of a `GET /instances` body. A page token means the answer
    is one page of several: `ApiError.Incomplete`, never a short list.

    Raises `ApiError.Malformed` when the body is not the documented shape or
    an id is not an instance id."""
    try:
        return _instances(body)
    except e:
        raise _placed(e, body)


def _one_instance(body: String) raises ApiError -> Instance:
    var doc = _envelope(body)
    _ = _page_token(doc)
    return _instance(_wire_instance(_field(doc, "data")))


def one_instance(body: String) raises ApiError -> Instance:
    """The instance of a `GET /instances/{id}` body.

    Raises `ApiError.Malformed` when the body is not the documented shape or
    the id is not an instance id."""
    try:
        return _one_instance(body)
    except e:
        raise _placed(e, body)


# --- the terminate ----------------------------------------------------------------------


def terminate_body(id: InstanceId) -> String:
    """The body of a terminate call for one instance."""
    return '{"instance_ids":["' + id.as_str() + '"]}'


def _terminated(body: String) raises ApiError -> List[InstanceId]:
    var doc = _envelope(body)
    _ = _page_token(doc)
    var data = _field(doc, "data")
    _record(data)
    var texts = List[String]()
    var listed = _optional(data, "terminated_instances")
    if listed:
        if not listed.value().is_array():
            raise _shape()
        for i in range(listed.value().array_len()):
            var row = _at(listed.value(), i)
            _record(row)
            texts.append(_text(_field(row, "id")))
    var ids = List[InstanceId]()
    for text in texts:
        ids.append(_id(text))
    return ids^


def terminated(body: String) raises ApiError -> List[InstanceId]:
    """The ids a terminate answer says were terminated.

    Raises `ApiError.Malformed` when the body is not the documented shape or
    an id is not an instance id."""
    try:
        return _terminated(body)
    except e:
        raise _placed(e, body)


# --- the launch, the firewall rulesets and the ssh keys ------------------------------------


def _put(mut buf: List[UInt8], text: StringSlice):
    """Appends `text` as it is."""
    for b in text.as_bytes():
        buf.append(b)


def _put_string(mut buf: List[UInt8], text: String):
    """Appends `text` as a JSON string."""
    write_json_string(buf, text)


def _text_of(buf: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(buf))


def launch_body(request: LaunchRequest) -> String:
    """The body of a launch call: the region, the type, one ssh key name, the
    name and the tags; the user data only when there is some, and the ruleset
    ids only when there are any."""
    var buf = List[UInt8]()
    _put(buf, '{"region_name":')
    _put_string(buf, request.region)
    _put(buf, ',"instance_type_name":')
    _put_string(buf, request.instance_type)
    _put(buf, ',"ssh_key_names":[')
    _put_string(buf, request.ssh_key)
    _put(buf, '],"name":')
    _put_string(buf, request.name)
    _put(buf, ',"tags":[')
    for i in range(len(request.tags)):
        if i > 0:
            _put(buf, ",")
        _put(buf, '{"key":')
        _put_string(buf, request.tags[i].key)
        _put(buf, ',"value":')
        _put_string(buf, request.tags[i].value)
        _put(buf, "}")
    _put(buf, "]")
    if request.user_data:
        _put(buf, ',"user_data":')
        _put_string(buf, request.user_data.value().expose())
    if len(request.firewall_ruleset_ids) > 0:
        _put(buf, ',"firewall_rulesets":[')
        for i in range(len(request.firewall_ruleset_ids)):
            if i > 0:
                _put(buf, ",")
            _put(buf, '{"id":')
            _put_string(buf, request.firewall_ruleset_ids[i])
            _put(buf, "}")
        _put(buf, "]")
    _put(buf, "}")
    return _text_of(buf)


def _launched(body: String) raises ApiError -> List[InstanceId]:
    var doc = _envelope(body)
    _ = _page_token(doc)
    var data = _field(doc, "data")
    _record(data)
    var listed = _field(data, "instance_ids")
    if not listed.is_array():
        raise _shape()
    var texts = List[String]()
    for i in range(listed.array_len()):
        texts.append(_text(_at(listed, i)))
    var ids = List[InstanceId]()
    for text in texts:
        ids.append(_id(text))
    return ids^


def launched(body: String) raises ApiError -> List[InstanceId]:
    """The ids a launch answer lists.

    Raises `ApiError.Malformed` when the body is not the documented shape or an
    id is not an instance id."""
    try:
        return _launched(body)
    except e:
        raise _placed(e, body)


def _ruleset(value: JsonValue) raises ApiError -> FirewallRuleset:
    _record(value)
    var id = _text(_field(value, "id"))
    var name = _text(_field(value, "name"))
    var region = _region_name(_field(value, "region"))
    var rules = _field(value, "rules")
    if not rules.is_array():
        raise _shape()
    return FirewallRuleset(id=id^, name=name^, region=region^, rules=rules.array_len())


def _region_name(value: JsonValue) raises ApiError -> String:
    """The name of a region object."""
    _record(value)
    return _text(_field(value, "name"))


def _rulesets(body: String) raises ApiError -> List[FirewallRuleset]:
    var doc = _envelope(body)
    _ = _page_token(doc)
    var data = _field(doc, "data")
    if not data.is_array():
        raise _shape()
    var found = List[FirewallRuleset]()
    for i in range(data.array_len()):
        found.append(_ruleset(_at(data, i)))
    return found^


def rulesets(body: String) raises ApiError -> List[FirewallRuleset]:
    """The rulesets of a `GET /firewall-rulesets` body: a ruleset that does not
    say what it holds is `ApiError.Malformed`, not an empty one."""
    try:
        return _rulesets(body)
    except e:
        raise _placed(e, body)


def _one_ruleset(body: String) raises ApiError -> FirewallRuleset:
    var doc = _envelope(body)
    _ = _page_token(doc)
    return _ruleset(_field(doc, "data"))


def one_ruleset(body: String) raises ApiError -> FirewallRuleset:
    """The ruleset of a `POST /firewall-rulesets` body."""
    try:
        return _one_ruleset(body)
    except e:
        raise _placed(e, body)


def ruleset_body(region: String, name: String) -> String:
    """The body of a create-ruleset call: a name, a region and no rules."""
    var buf = List[UInt8]()
    _put(buf, '{"name":')
    _put_string(buf, name)
    _put(buf, ',"region":')
    _put_string(buf, region)
    _put(buf, ',"rules":[]}')
    return _text_of(buf)


def _key(value: JsonValue) raises ApiError -> SshKey:
    _record(value)
    return SshKey(id=_text(_field(value, "id")), name=_text(_field(value, "name")))


def _keys(body: String) raises ApiError -> List[SshKey]:
    var doc = _envelope(body)
    _ = _page_token(doc)
    var data = _field(doc, "data")
    if not data.is_array():
        raise _shape()
    var found = List[SshKey]()
    for i in range(data.array_len()):
        found.append(_key(_at(data, i)))
    return found^


def keys(body: String) raises ApiError -> List[SshKey]:
    """The keys of a `GET /ssh-keys` body."""
    try:
        return _keys(body)
    except e:
        raise _placed(e, body)


def _one_key(body: String) raises ApiError -> SshKey:
    var doc = _envelope(body)
    _ = _page_token(doc)
    return _key(_field(doc, "data"))


def one_key(body: String) raises ApiError -> SshKey:
    """The key of a `POST /ssh-keys` body. Only the id and the name are read:
    the private half of a made pair is not kept."""
    try:
        return _one_key(body)
    except e:
        raise _placed(e, body)


def key_body(name: String) -> String:
    """The body of an add-key call: a name and no public key, which has the API
    make a pair."""
    var buf = List[UInt8]()
    _put(buf, '{"name":')
    _put_string(buf, name)
    _put(buf, "}")
    return _text_of(buf)


# --- an error body ------------------------------------------------------------------------


struct ErrorParts(Copyable, Movable):
    """The code and request id of an error body."""

    # The code, `Unparsed` when the body carried none.
    var code: ErrorCode
    # The request id, kept to printable ASCII and 80 characters.
    var request_id: Optional[String]

    def __init__(out self, var code: ErrorCode, var request_id: Optional[String]):
        self.code = code^
        self.request_id = request_id^


def _error_parts(body: String) raises ApiError -> ErrorParts:
    var doc = _decode(body)
    _record(doc)
    var error = _field(doc, "error")
    _record(error)
    var code = _text(_field(error, "code"))
    var request_id = _text_or_none(error, "request_id")
    var kept = Optional[String]()
    if request_id:
        kept = Optional[String](plain(request_id.value(), KEPT))
    return ErrorParts(ErrorCode.parse(code), kept^)


def error_parts(body: String) -> ErrorParts:
    """The code and request id of an error body; a body that is not one reads
    as `ErrorCode.Unparsed` with no request id. The `message` and `suggestion`
    are not read."""
    try:
        return _error_parts(body)
    except:
        return ErrorParts(ErrorCode.Unparsed(), Optional[String]())


# --- a time -----------------------------------------------------------------------------


def _digits(bytes: Span[UInt8, _], start: Int, count: Int) -> Int:
    """The number written by `count` digits of `bytes` from `start`, or -1 when
    they are not all digits (or are not there)."""
    if start < 0 or start + count > len(bytes):
        return -1
    var n = 0
    for i in range(start, start + count):
        if bytes[i] < 0x30 or bytes[i] > 0x39:
            return -1
        n = n * 10 + Int(bytes[i] - 0x30)
    return n


def _days_in_month(year: Int, month: Int) -> Int:
    if month == 2:
        var leap = (year % 4 == 0 and year % 100 != 0) or year % 400 == 0
        return 29 if leap else 28
    if month == 4 or month == 6 or month == 9 or month == 11:
        return 30
    return 31


def _days_from_civil(year: Int, month: Int, day: Int) -> Int:
    """The days from 1970-01-01 to the date."""
    var y = year - 1 if month <= 2 else year
    var era = y // 400
    var yoe = y - era * 400
    var shifted = month - 3 if month > 2 else month + 9
    var doy = (153 * shifted + 2) // 5 + day - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468


def rfc3339_millis(text: String) -> Optional[Int64]:
    """The milliseconds since the Unix epoch (UTC) of the RFC 3339 date-time
    `text`: `YYYY-MM-DDThh:mm:ss`, a fraction of a second kept to the
    millisecond, and `Z` or `+hh:mm` or `-hh:mm`. Anything else is none."""
    var b = text.as_bytes()
    var year = _digits(b, 0, 4)
    var month = _digits(b, 5, 2)
    var day = _digits(b, 8, 2)
    var hour = _digits(b, 11, 2)
    var minute = _digits(b, 14, 2)
    var second = _digits(b, 17, 2)
    if year < 0 or month < 1 or month > 12 or day < 1 or hour < 0 or minute < 0 or second < 0:
        return None
    if b[4] != 0x2D or b[7] != 0x2D or b[13] != 0x3A or b[16] != 0x3A:
        return None
    if b[10] != 0x54 and b[10] != 0x74:
        return None
    if day > _days_in_month(year, month) or hour > 23 or minute > 59 or second > 59:
        return None
    var at = 19
    var millis = 0
    if at < len(b) and b[at] == 0x2E:
        at += 1
        var first = at
        while at < len(b) and b[at] >= 0x30 and b[at] <= 0x39:
            if at - first < 3:
                millis += Int(b[at] - 0x30) * (100 if at - first == 0 else (10 if at - first == 1 else 1))
            at += 1
        if at == first:
            return None
    var offset = 0
    if at < len(b) and (b[at] == 0x5A or b[at] == 0x7A):
        at += 1
    elif at < len(b) and (b[at] == 0x2B or b[at] == 0x2D):
        var sign = 1 if b[at] == 0x2B else -1
        var hours = _digits(b, at + 1, 2)
        var minutes = _digits(b, at + 4, 2)
        if hours < 0 or minutes < 0 or hours > 23 or minutes > 59 or b[at + 3] != 0x3A:
            return None
        offset = sign * (hours * 3600 + minutes * 60)
        at += 6
    else:
        return None
    if at != len(b):
        return None
    var days = _days_from_civil(year, month, day)
    var seconds = days * 86400 + hour * 3600 + minute * 60 + second - offset
    return Optional[Int64](Int64(seconds) * 1000 + Int64(millis))
