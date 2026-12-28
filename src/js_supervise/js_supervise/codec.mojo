# =============================================================================
# codec.mojo: the exit record as JSON, version 1.
#
# The port of `encode`, `encode_stream`, `hex`, `unhex`, `field`, `number`,
# `decode_stream` and `decode` of `crates/js-supervise/src/lib.rs`.
#
# The writer emits the bytes serde_json's `to_string` gives the Rust record:
# the members of an object in the order of their names (the workspace builds
# serde_json without `preserve_order`, so its objects are sorted maps), no
# white space, the escapes of RFC 8259 with lowercase `\u00xx`, other text as
# it is. The reader is komira's `json` parser, which keeps a number's text, so
# a 64-bit count reads back exactly. It reads the member `name` of an object
# as serde_json does a document that names it twice: the last member counts.
# The text of a refusal is the Rust one word for word, except the text of a
# document that is not JSON (`not JSON: ` and then komira's parse error, where
# Rust has serde_json's).
# =============================================================================

from json import (
    JsonValue,
    parse_json_bytes,
    write_i64_dec,
    write_json_bool,
    write_json_string,
    write_u64_dec,
)

from .record import (
    ExitRecord,
    ExitRecordError,
    LogTail,
    MAX_TAIL_RECORDED,
    RunEnd,
    StreamTail,
)


def _put(mut out: List[UInt8], text: String):
    """Appends the bytes of `text`."""
    out.extend(Span(text.as_bytes()))


def hex_text(bytes: Span[UInt8, _]) -> String:
    """The bytes as lowercase hexadecimal."""
    var table = String("0123456789abcdef")
    var digits = table.as_bytes()
    var out = List[UInt8]()
    for i in range(len(bytes)):
        out.append(digits[Int(bytes[i] >> 4)])
        out.append(digits[Int(bytes[i] & 15)])
    return String(unsafe_from_utf8=Span(out))


def _nibble(b: UInt8) -> Int:
    """The value of the lowercase hexadecimal digit `b`, or -1."""
    if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
        return Int(b - UInt8(ord("0")))
    if b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
        return Int(b - UInt8(ord("a"))) + 10
    return -1


def unhex(text: String) raises ExitRecordError -> List[UInt8]:
    """The bytes of lowercase hexadecimal `text`.

    Raises:
        `ExitRecordError` for a byte that is not `0-9a-f` (so an upper case
        digit is refused), and for an odd number of digits.
    """
    var raw = text.as_bytes()
    var digits = List[Int]()
    for i in range(len(raw)):
        var n = _nibble(raw[i])
        if n < 0:
            raise ExitRecordError(String(), "the tail is not lowercase hexadecimal")
        digits.append(n)
    if len(digits) % 2 != 0:
        raise ExitRecordError(String(), "the tail has an odd number of digits")
    var out = List[UInt8]()
    for i in range(0, len(digits), 2):
        out.append(UInt8((digits[i] << 4) | digits[i + 1]))
    return out^


def _stream_json(mut out: List[UInt8], stream: StreamTail, max_tail: Int):
    """One stream: its tail cut to the last `max_tail` bytes."""
    var kept = 0
    if len(stream.bytes) > max_tail:
        kept = len(stream.bytes) - max_tail
    _put(out, '{"file_cut":')
    write_json_bool(out, stream.file_cut)
    _put(out, ',"tail":"')
    _put(out, hex_text(Span(stream.bytes)[kept:]))
    _put(out, '","total":')
    write_u64_dec(out, stream.total)
    _put(out, "}")


def encode_record(record: ExitRecord, max_tail: Int = MAX_TAIL_RECORDED) -> List[UInt8]:
    """The record as the JSON of its form version 1, in the bytes the Rust
    writer makes. Each stream's tail is cut to its last `max_tail` bytes."""
    var out = List[UInt8]()
    _put(out, '{"end":')
    if record.end.is_exited():
        _put(out, '{"exited":')
        write_i64_dec(out, Int64(record.end.code))
    else:
        _put(out, '{"failed":')
        write_json_string(out, record.end.why)
    _put(out, '},"finished_ms":')
    write_u64_dec(out, record.finished_ms)
    _put(out, ',"stderr":')
    _stream_json(out, record.tail.stderr, max_tail)
    _put(out, ',"stdout":')
    _stream_json(out, record.tail.stdout, max_tail)
    _put(out, ',"version":1}')
    return out^


def _member(value: JsonValue, name: String) -> Optional[JsonValue]:
    """The member `name` of the object `value`: the last one if it names the
    member more than once; nothing for a value that is not an object."""
    if not value.is_object():
        return None
    var i = value.num_members() - 1
    while i >= 0:
        try:
            if value.key_at(i) == name:
                return Optional[JsonValue](value.value_at(i))
        except:
            return None  # cov: unreachable i is below num_members
        i -= 1
    return None


def _field(value: JsonValue, name: String) raises ExitRecordError -> JsonValue:
    """The member `name` of the object `value`."""
    var found = _member(value, name)
    if not found:
        raise ExitRecordError(String(), name + " is missing")
    return found.take()


def _as_u64(value: JsonValue) -> Optional[UInt64]:
    """The whole number `value` holds, when it is a JSON number of one that
    fits 64 bits unsigned."""
    if not value.is_number() or not value.is_integral_number():
        return None
    try:
        return Optional[UInt64](value.as_uint64())
    except:
        return None


def _text(value: JsonValue) -> Optional[String]:
    """The text `value` holds, when it is a JSON string."""
    if not value.is_string():
        return None
    try:
        return Optional[String](value.as_string())
    except:
        return None  # cov: unreachable a string value gives its text


def _flag(value: JsonValue) -> Optional[Bool]:
    """The truth `value` holds, when it is `true` or `false`."""
    if not value.is_bool():
        return None
    try:
        return Optional[Bool](value.as_bool())
    except:
        return None  # cov: unreachable a bool value gives its truth


def _as_i32(value: JsonValue) -> Optional[Int32]:
    """The whole number `value` holds, when it is a JSON number of one that
    fits 32 bits signed."""
    if not value.is_number() or not value.is_integral_number():
        return None
    try:
        var code = value.as_int64()
        if code < Int64(Int32.MIN) or code > Int64(Int32.MAX):
            return None
        return Optional[Int32](Int32(code))
    except:
        return None


def _number(value: JsonValue, name: String) raises ExitRecordError -> UInt64:
    """The number in the member `name` of `value`."""
    var found = _as_u64(_field(value, name))
    if not found:
        raise ExitRecordError(String(), name + " is not a number")
    return found.value()


def _decode_stream(value: JsonValue, name: String) raises ExitRecordError -> StreamTail:
    """One stream of a record: the member `name` of `value`."""
    var stream = _field(value, name)
    var tail = _text(_field(stream, "tail"))
    if not tail:
        raise ExitRecordError(String(), name + ".tail is not text")
    var bytes = unhex(tail.value())
    var total = _number(stream, "total")
    var cut = _flag(_field(stream, "file_cut"))
    if not cut:
        raise ExitRecordError(String(), name + ".file_cut is not true or false")
    return StreamTail(bytes^, total, cut.value())


def _decode_end(end: JsonValue) raises ExitRecordError -> RunEnd:
    """The end of a record: `exited` when it has the member, else `failed`."""
    var exited = _member(end, "exited")
    if exited:
        var code = _as_i32(exited.value())
        if not code:
            raise ExitRecordError(String(), "end.exited is not an exit status")
        return RunEnd.Exited(code.value())
    var failed = _member(end, "failed")
    if failed:
        var why = _text(failed.value())
        if not why:
            raise ExitRecordError(String(), "end.failed is not text")
        return RunEnd.Failed(why.take())
    raise ExitRecordError(String(), "end is neither exited nor failed")


def _parse(bytes: List[UInt8]) raises ExitRecordError -> JsonValue:
    """The JSON document in `bytes`."""
    try:
        return parse_json_bytes(bytes)
    except e:
        raise ExitRecordError(String(), "not JSON: " + String(e))


def decode_record(bytes: List[UInt8]) raises ExitRecordError -> ExitRecord:
    """The record in `bytes`, of form version 1; members it does not know are
    ignored.

    Raises:
        `ExitRecordError` (with no path) that names the member that is
        missing or of the wrong kind, the form version when it is not 1, or
        that the text is not JSON.
    """
    var value = _parse(bytes)
    var version = _member(value, "version")
    var seen = Optional[UInt64]()
    if version:
        seen = _as_u64(version.value())
    if not seen or seen.value() != 1:
        var shown = String("None")
        if seen:
            shown = "Some(" + String(seen.value()) + ")"
        raise ExitRecordError(String(), "the form version is " + shown + ", not 1")
    var end = _decode_end(_field(value, "end"))
    var stdout = _decode_stream(value, "stdout")
    var stderr = _decode_stream(value, "stderr")
    var finished = _number(value, "finished_ms")
    return ExitRecord(end^, LogTail(stdout^, stderr^), finished)
