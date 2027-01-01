# =============================================================================
# request.mojo: from the flags of a command to the JSON of its request.
#
# Ports `parse_duration` of `crates/js-cli/src/cli.rs` and, of
# `crates/js-cli/src/jobs/mod.rs` and `call.rs`, the value of each kind of
# flag (`value`), the values given to a flag (`given`), the retry key
# (`retry_key`, `draw`, `fresh_id`), the lost-answer texts (`unanswered`) and
# the reading of `--request` (`read`, `text_at`).
#
# The Rust program reads a file or standard input itself; here a `FileSource`
# reads the files and the caller passes the standard input text, so a test
# hands in both.
# =============================================================================

from crypto import system_entropy
from js_job_surface import Choice, Command, Flag, Idempotency, Kind
from js_types import debug_quoted
from json import JsonValue, parse_json_value

from ._serde_json import serde_json_error
from .failure import Failure


trait FileSource:
    """Where `js` reads the files its flags name: `read_text` answers the
    whole text of the file at `path`, or raises the operating system's words
    for what went wrong (`No such file or directory (os error 2)`), or
    `stream did not contain valid UTF-8` for bytes that are not text."""

    def read_text(self, path: String) raises -> String:
        ...


trait RandomSource:
    """Where `js` draws the id of a retry key: `fill` overwrites every byte of
    `bytes` with random ones, or raises why it cannot."""

    def fill(mut self, mut bytes: List[UInt8]) raises:
        ...


struct SystemRandom(RandomSource):
    """The system's random source: the CSPRNG of komira's `crypto`."""

    def __init__(out self):
        """The system's random source."""
        pass

    def fill(mut self, mut bytes: List[UInt8]) raises:
        """Overwrites every byte of `bytes` with random ones."""
        system_entropy(Span(bytes))


# --- durations ---------------------------------------------------------------


def _duration_refusal(text: String) -> Error:
    return Error(debug_quoted(text) + " is not a positive duration such as 90, 90s, 15m or 2h")


def parse_duration(text: String) raises -> UInt64:
    """A duration in whole seconds: `90`, `90s`, `15m` or `2h`. Zero is
    refused, and so is any other text, with `"<text>" is not a positive
    duration such as 90, 90s, 15m or 2h`."""
    var bytes = text.as_bytes()
    var split = 0
    while split < len(bytes) and bytes[split] >= 0x30 and bytes[split] <= 0x39:
        split += 1
    var unit = String(text[byte=split:])
    var factor = UInt64(0)
    if unit == "" or unit == "s":
        factor = 1
    elif unit == "m":
        factor = 60
    elif unit == "h":
        factor = 3600
    if split == 0 or factor == 0:
        raise _duration_refusal(text)
    var count = UInt64(0)
    for k in range(split):
        var digit = UInt64(bytes[k] - 0x30)
        if count > (UInt64.MAX - digit) // 10:
            raise _duration_refusal(text)
        count = count * 10 + digit
    if count > UInt64.MAX // factor:
        raise _duration_refusal(text)
    var seconds = count * factor
    if seconds == 0:
        raise _duration_refusal(text)
    return seconds


# --- the value of each kind of flag -------------------------------------------


struct _Integer(Movable):
    """The reading of integer text: whether it is one of the width asked and
    its value."""

    var ok: Bool
    var negative: Bool
    var magnitude: UInt64

    def __init__(out self, ok: Bool, negative: Bool, magnitude: UInt64):
        self.ok = ok
        self.negative = negative
        self.magnitude = magnitude


def _read_integer(text: String, signed: Bool, bits: Int) -> _Integer:
    """`text` read as Rust's `str::parse` reads an integer of `bits` bits: an
    optional `+` (and `-` when `signed`), then at least one ASCII digit, all
    within range."""
    var bytes = text.as_bytes()
    var at = 0
    var negative = False
    if len(bytes) > 0 and (bytes[0] == 0x2B or (signed and bytes[0] == 0x2D)):
        negative = bytes[0] == 0x2D
        at = 1
    if at >= len(bytes):
        return _Integer(False, False, 0)
    var limit = UInt64.MAX
    if bits < 64:
        limit = (UInt64(1) << UInt64(bits)) - 1
    if signed:
        limit = (UInt64(1) << UInt64(bits - 1)) - 1
        if negative:
            limit += 1
    var magnitude = UInt64(0)
    for k in range(at, len(bytes)):
        var c = bytes[k]
        if c < 0x30 or c > 0x39:
            return _Integer(False, False, 0)
        var digit = UInt64(c - 0x30)
        if magnitude > (UInt64.MAX - digit) // 10:
            return _Integer(False, False, 0)
        magnitude = magnitude * 10 + digit
        if magnitude > limit:
            return _Integer(False, False, 0)
    return _Integer(True, negative, magnitude)


def is_number(text: String) -> Bool:
    """Whether Rust's `str::parse::<f64>` reads `text`: an optional sign, then
    `inf`, `infinity` or `nan` in any case, or digits with an optional point
    (at least one digit around it) and an optional exponent."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and (bytes[0] == 0x2B or bytes[0] == 0x2D):
        at = 1
    var word = String(text[byte=at:]).lower()
    if word == "inf" or word == "infinity" or word == "nan":
        return True
    var whole = 0
    while at < len(bytes) and bytes[at] >= 0x30 and bytes[at] <= 0x39:
        at += 1
        whole += 1
    var fraction = 0
    if at < len(bytes) and bytes[at] == 0x2E:
        at += 1
        while at < len(bytes) and bytes[at] >= 0x30 and bytes[at] <= 0x39:
            at += 1
            fraction += 1
    if whole + fraction == 0:
        return False
    if at < len(bytes) and (bytes[at] == 0x65 or bytes[at] == 0x45):
        at += 1
        if at < len(bytes) and (bytes[at] == 0x2B or bytes[at] == 0x2D):
            at += 1
        var exponent = 0
        while at < len(bytes) and bytes[at] >= 0x30 and bytes[at] <= 0x39:
            at += 1
            exponent += 1
        if exponent == 0:
            return False
    return at == len(bytes)


def _bad(text: String, want: String) -> Error:
    return Error(debug_quoted(text) + " is not " + want)


def _number_value(number: _Integer) -> JsonValue:
    """The JSON number of an integer already read in range."""
    if number.negative:
        return JsonValue.from_i64(-Int64(number.magnitude))
    return JsonValue.from_u64(number.magnitude)


def _scalar(code: Int, choices: List[Choice], text: String) raises -> JsonValue:
    """`text` as the proto3 JSON value of a flag whose kind is `code`; the
    reason it is refused otherwise. 64-bit integers and floats are JSON
    strings, as proto3 JSON writes them."""
    if code == Kind.BOOL:
        if text == "true":
            return JsonValue.from_bool(True)
        if text == "false":
            return JsonValue.from_bool(False)
        raise _bad(text, "true or false")
    if code == Kind.I32:
        var number = _read_integer(text, True, 32)
        if not number.ok:
            raise _bad(text, "a 32-bit integer")
        return _number_value(number)
    if code == Kind.I64:
        if not _read_integer(text, True, 64).ok:
            raise _bad(text, "a 64-bit integer")
        return JsonValue.from_string(text.copy())
    if code == Kind.U32:
        var number = _read_integer(text, False, 32)
        if not number.ok:
            raise _bad(text, "a whole number below 2^32")
        return _number_value(number)
    if code == Kind.U64:
        if not _read_integer(text, False, 64).ok:
            raise _bad(text, "a whole number below 2^64")
        return JsonValue.from_string(text.copy())
    if code == Kind.F32 or code == Kind.F64:
        if not is_number(text):
            raise _bad(text, "a number")
        return JsonValue.from_string(text.copy())
    if code == Kind.SECONDS:
        return JsonValue.from_u64(parse_duration(text))
    if code == Kind.ENUM:
        var names = String()
        for k in range(len(choices)):
            if choices[k].short == text:
                return JsonValue.from_string(choices[k].name.copy())
            if k > 0:
                names += ", "
            names += choices[k].short
        raise _bad(text, "one of " + names)
    # Text, and the path of a file flag.
    return JsonValue.from_string(text.copy())


def _key_text(key: JsonValue) -> String:
    """A map key's JSON as the text of the key: a string as it is, any other
    value as its JSON text."""
    if key.is_string():
        return key.text.copy()
    return key.serialize()


def flag_value(kind: Kind, text: String) raises -> JsonValue:
    """`text` as the proto3 JSON value of a flag of `kind`, or the reason it
    is refused (`"yes" is not true or false`). A `KEY=VALUE` flag gives a
    one-member object; a file flag gives the path as a string (the file is
    read by `given_value`)."""
    if kind.code != Kind.PAIR:
        return _scalar(kind.code, kind.choices, text)
    var at = text.find("=").or_else(-1)
    if at < 0:
        raise _bad(text, "KEY=VALUE")
    var no_choices = List[Choice]()
    var key = _key_text(_scalar(kind.key.value(), no_choices, String(text[byte=0:at])))
    var item = _scalar(kind.value.value(), kind.choices, String(text[byte = at + 1 :]))
    var object = JsonValue.empty_object()
    object.set_member(key^, item^)
    return object^


# --- JSON text -----------------------------------------------------------------


def parse_json_text(text: String) raises -> JsonValue:
    """`text` read as JSON, or the reason `serde_json` refuses it with, and
    where (`EOF while parsing an object at line 1 column 1`)."""
    var why = serde_json_error(text)
    if why != "":
        raise Error(why^)
    return parse_json_value(text)


# --- building the request ---------------------------------------------------------


def _append_member(mut object: JsonValue, var key: String, var value: JsonValue):
    """Adds the member to `object` (which must be an object) at its end."""
    object.obj_keys.append(key^)
    object.children.append(value^)


def _find(object: JsonValue, key: String) -> Int:
    """The index of the first member `key` of `object`, or -1."""
    for k in range(len(object.obj_keys)):
        if object.obj_keys[k] == key:
            return k
    return -1


def _spelling(name: String) -> String:
    """`name` without underscores and in lower case: `jobId` and `job_id`
    are the one field."""
    var out = String()
    for ch in name.codepoint_slices():
        var one = String(ch)
        if one != "_":
            out += one.lower()
    return out^


def _find_field(object: JsonValue, key: String) -> Int:
    """The index of the member of `object` that names the same proto3 field as
    `key` (in either spelling), or -1."""
    var want = _spelling(key)
    for k in range(len(object.obj_keys)):
        if _spelling(object.obj_keys[k]) == want:
            return k
    return -1


def _put(mut object: JsonValue, var key: String, var value: JsonValue):
    """Sets the member `key` of `object`: replaces its value if there is one,
    else adds it at the end."""
    var at = _find(object, key)
    if at >= 0:
        object.children[at] = value^
    else:
        _append_member(object, key^, value^)


def placed(field: List[String], var value: JsonValue) -> JsonValue:
    """`value` at the path `field`, in objects of one member each: `["spec",
    "image"]` and `"x"` give `{"spec":{"image":"x"}}`. An empty path gives
    `value`."""
    var out = value^
    var k = len(field)
    while k > 0:
        k -= 1
        var object = JsonValue.empty_object()
        _append_member(object, field[k].copy(), out^)
        out = object^
    return out^


def merge(mut into: JsonValue, var part: JsonValue):
    """Merges `part` into `into`: where both are objects, member by member and
    deeply; anywhere else `part` replaces what `into` held. This is what
    joining two encoded messages does in protobuf for the request fields the
    flags set."""
    if not into.is_object() or not part.is_object():
        into = part^
        return
    for k in range(len(part.obj_keys)):
        var at = _find_field(into, part.obj_keys[k])
        if at >= 0:
            merge(into.children[at], part.children[k].copy())
        else:
            _append_member(into, part.obj_keys[k].copy(), part.children[k].copy())


def read_json_file[F: FileSource](flag: String, path: String, mut files: F) raises Failure -> JsonValue:
    """The JSON in the file a file flag `flag` (its name without dashes)
    names, or the usage failure `--{flag}: {path}: {why}`."""
    var text = String()
    try:
        text = files.read_text(path)
    except e:
        raise Failure.usage("--" + flag + ": " + path + ": " + String(e))
    try:
        return parse_json_text(text)
    except e:
        raise Failure.usage("--" + flag + ": " + path + ": is not JSON: " + String(e))


def given_value[F: FileSource](flag: Flag, values: List[String], mut files: F) raises Failure -> Optional[JsonValue]:
    """The values given to `flag`, as proto3 JSON: the field's value, or none
    when the flag was not given. The first path of a file flag is read, with
    `files`. The values of a `KEY=VALUE` flag are merged into one object (a
    key given again takes its last value); those of a repeated flag are an
    array; of any other flag the last wins."""
    if len(values) == 0:
        return Optional[JsonValue]()
    if flag.kind.code == Kind.FILE:
        return Optional[JsonValue](read_json_file(flag.name, values[0], files))
    var parsed = List[JsonValue]()
    for k in range(len(values)):
        try:
            parsed.append(flag_value(flag.kind, values[k]))
        except e:
            raise Failure.flag("--" + flag.name, String(e))
    if flag.kind.code == Kind.PAIR:
        var object = JsonValue.empty_object()
        for k in range(len(parsed)):
            _put(object, parsed[k].obj_keys[0].copy(), parsed[k].children[0].copy())
        return Optional[JsonValue](object^)
    if flag.repeated:
        var array = JsonValue.empty_array()
        for k in range(len(parsed)):
            array.children.append(parsed[k].copy())
        return Optional[JsonValue](array^)
    return Optional[JsonValue](parsed[len(parsed) - 1].copy())


# --- the retry key ----------------------------------------------------------------


def _camel(name: String) -> String:
    """`job_id` as `jobId`: the JSON name of a field."""
    var out = String()
    var up = False
    for c in name.codepoint_slices():
        if c == "_":
            up = True
        elif up:
            out += String(c).upper()
            up = False
        else:
            out += String(c)
    return out^


def text_at(whole: JsonValue, path: List[String]) -> Optional[String]:
    """The text at the field `path` of the request `whole` (JSON as the user
    wrote it, a field by its own name or its JSON name), through nested
    objects; none when it is absent or not a string."""
    var node = whole.copy()
    for k in range(len(path)):
        var at = _find(node, path[k])
        if at < 0:
            at = _find(node, _camel(path[k]))
        if at < 0:
            return Optional[String]()
        var next = node.children[at].copy()
        node = next^
    if node.is_string():
        return Optional[String](node.text.copy())
    return Optional[String]()


def _hex_digit(value: Int) -> String:
    """The lower-case hexadecimal digit of `value`, 0 to 15."""
    if value < 10:
        return chr(0x30 + value)
    return chr(0x61 + value - 10)


def draw_id[R: RandomSource](mut source: R) raises Failure -> String:
    """128 random bits from `source` as 32 lower-case hexadecimal characters,
    or the server failure `cannot draw a random id: {why}`."""
    var bytes = List[UInt8]()
    for _ in range(16):
        bytes.append(0)
    try:
        source.fill(bytes)
    except e:
        raise Failure.server("cannot draw a random id: " + String(e))
    var id = String()
    for k in range(len(bytes)):
        id += _hex_digit(Int(bytes[k] >> 4))
        id += _hex_digit(Int(bytes[k] & 0x0F))
    return id^


@fieldwise_init
struct RetryKey(Copyable, Movable):
    """A command's retry key: its flag and the value sent."""

    # The flag's name without dashes (`id`).
    var flag: String
    # The path of the field in the request (`["spec", "job_id"]`).
    var field: List[String]
    # The value sent.
    var id: String
    # The value was drawn by `js` (printed before the request is sent).
    var drawn: Bool


def _same_path(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for k in range(len(a)):
        if a[k] != b[k]:
            return False
    return True


def resolve_retry_key[R: RandomSource](
    command: Command,
    given_id: Optional[String],
    whole: Optional[JsonValue],
    mut source: R,
) raises Failure -> Optional[RetryKey]:
    """The retry key of `command`: the value of its flag when given
    (`given_id`), else the id in the `whole` request when it has a non-empty
    one, else 128 random bits drawn from `source`. None when `command` has no
    retry key. A flag given empty is refused: the service would choose an id,
    and a run repeated after a lost answer would make a second job."""
    if not command.retry_key:
        return Optional[RetryKey]()
    var field = command.retry_key.value().copy()
    for k in range(len(command.flags)):
        if not _same_path(command.flags[k].field, field):
            continue
        var name = command.flags[k].name.copy()
        var id = given_id.copy()
        if not id and whole:
            var in_whole = text_at(whole.value(), field)
            if in_whole and in_whole.value().byte_length() > 0:
                id = in_whole^
        if id:
            if id.value().byte_length() == 0:
                raise Failure.flag(
                    "--" + name,
                    "must not be empty: leave the flag out to have js draw an id",
                )
            return Optional[RetryKey](RetryKey(name^, field^, id.value().copy(), False))
        return Optional[RetryKey](RetryKey(name^, field^, draw_id(source), True))
    return Optional[RetryKey]()


def unanswered(failure: Failure, command: Command, key: Optional[RetryKey]) -> Failure:
    """What to say when the answer was lost after the request was sent: with a
    retry key, that the thing may exist and the command is run again with that
    key; without one, whether the definition says the call is safe to repeat.
    Any other failure is unchanged."""
    if failure.kind != Failure.UNANSWERED:
        return failure.copy()
    if key:
        return Failure.unanswered(
            "the "
            + command.path[0]
            + " may exist; run the same command again with --"
            + key.value().flag
            + " "
            + key.value().id
        )
    if command.idempotency == Idempotency.UNKNOWN:
        return Failure.unanswered(failure.text + "; the call may have taken effect")
    return Failure.unanswered(failure.text + "; the call is safe to repeat")


# --- --request ---------------------------------------------------------------------


def request_source(path: String) -> String:
    """How a refusal names where the request came from: `standard input` for
    the path `-`, else the path."""
    if path == "-":
        return "standard input"
    return path.copy()


def not_a_message(path: String, message: String, why: String) -> Failure:
    """The usage failure for a request that is JSON but not the message
    `message` (`jobscheduler.v1.GetJobRequest`): `--request: {source}: is not
    a {message}: {why}`."""
    return Failure.usage("--request: " + request_source(path) + ": is not a " + message + ": " + why)


def read_request[F: FileSource](path: String, stdin: String, mut files: F) raises Failure -> String:
    """The text of the request `--request` names: the file `path` read with
    `files`, or `stdin` when `path` is `-`. A file that cannot be read, or a
    text that is not JSON, is the usage failure `--request: {source}: {why}`."""
    var source = request_source(path)
    var text = stdin.copy()
    if path != "-":
        try:
            text = files.read_text(path)
        except e:
            raise Failure.usage("--request: " + source + ": " + String(e))
    try:
        _ = parse_json_text(text)
    except e:
        raise Failure.usage("--request: " + source + ": is not JSON: " + String(e))
    return text^


def value_refusal(kind: Kind, text: String) -> Optional[String]:
    """Why `text` is not a value of `kind`, in the words of the Rust program
    (`"yes" is not true or false`), or none when it is: `flag_value`'s
    refusal, for a caller that only checks the text."""
    try:
        _ = flag_value(kind, text)
    except e:
        return Optional[String](String(e))
    return None
