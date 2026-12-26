# =============================================================================
# test_command_table_golden.mojo: the command table of js_job_surface equals
# the table the Rust program is built from.
#
# The golden is crates/js-cli/tests/cli/goldens/job_surface.json, staged from
# `//crates/js-cli:job_surface.json`: every command of the generated `SURFACE`
# (its words, its call, its doc, its retry key and each flag with its kind
# written as Rust's `Debug` writes it), which the Rust test of the table holds
# the Rust program to.
# =============================================================================

from json import JsonValue, parse_json_value
from std.testing import assert_equal, assert_true

from js_job_surface import Choice, Command, Flag, Idempotency, Kind, commands

comptime _GOLDEN = "golden/job_surface.json"


def _golden() raises -> JsonValue:
    var text: String
    with open(_GOLDEN, "r") as f:
        text = f.read()
    return parse_json_value(text)


def _words(path: List[String]) -> String:
    var out = String()
    for i in range(len(path)):
        if i > 0:
            out += " "
        out += path[i]
    return out^


def _strings(value: JsonValue) raises -> List[String]:
    var out = List[String]()
    for i in range(value.array_len()):
        out.append(value.element_at(i).as_string())
    return out^


def _scalar_debug(code: Int, choices: List[Choice]) -> String:
    if code == Kind.BOOL:
        return "Bool"
    if code == Kind.I32:
        return "I32"
    if code == Kind.I64:
        return "I64"
    if code == Kind.U32:
        return "U32"
    if code == Kind.U64:
        return "U64"
    if code == Kind.F32:
        return "F32"
    if code == Kind.F64:
        return "F64"
    if code == Kind.SECONDS:
        return "Seconds"
    if code == Kind.FILE:
        return "File"
    if code == Kind.ENUM:
        var out = String("Enum([")
        for i in range(len(choices)):
            if i > 0:
                out += ", "
            out += String('("', choices[i].short, '", "', choices[i].name, '")')
        return String(out, "])")
    return "Text"


def kind_debug(kind: Kind) -> String:
    """`kind` as Rust's `{:?}` writes the table's `Kind`."""
    if kind.code == Kind.PAIR:
        return String(
            "Pair(",
            _scalar_debug(kind.key.value(), List[Choice]()),
            ", ",
            _scalar_debug(kind.value.value(), kind.choices),
            ")",
        )
    return _scalar_debug(kind.code, kind.choices)


def _idempotency(code: Int) -> String:
    if code == Idempotency.NO_SIDE_EFFECTS:
        return "NoSideEffects"
    if code == Idempotency.IDEMPOTENT:
        return "Idempotent"
    return "Unknown"


def _differs(what: String, got: String, want: String) -> String:
    if got == want:
        return String()
    return String(what, ": got ", repr(got), ", want ", repr(want))


def _flag_difference(at: String, flag: Flag, entry: JsonValue) raises -> String:
    """The first way `flag` differs from the golden's `entry`, or empty."""
    var found = _differs(String(at, " name"), flag.name, entry.get("name").as_string())
    if found.byte_length() > 0:
        return found^
    var here = String(at, " ", flag.name)
    found = _differs(String(here, " doc"), flag.doc, entry.get("doc").as_string())
    if found.byte_length() > 0:
        return found^
    found = _differs(String(here, " field"), _words(flag.field), _words(_strings(entry.get("field"))))
    if found.byte_length() > 0:
        return found^
    found = _differs(String(here, " kind"), kind_debug(flag.kind), entry.get("kind").as_string())
    if found.byte_length() > 0:
        return found^
    var oneof = entry.get("oneof")
    if flag.oneof:
        found = _differs(String(here, " oneof"), flag.oneof.value(), oneof.as_string() if oneof.is_string() else String("null"))
    elif not oneof.is_null():
        found = String(here, " oneof: got none, want ", oneof.as_string())
    if found.byte_length() > 0:
        return found^
    if flag.repeated != entry.get("repeated").as_bool():
        return String(here, " repeated differs")
    if flag.required != entry.get("required").as_bool():
        return String(here, " required differs")
    return String()


def _difference(command: Command, entry: JsonValue) raises -> String:
    """The first way `command` differs from the golden's `entry`, or empty."""
    var at = _words(command.path)
    var found = _differs(String(at, " path"), at, _words(_strings(entry.get("path"))))
    if found.byte_length() > 0:
        return found^
    found = _differs(String(at, " rpc"), command.rpc, entry.get("rpc").as_string())
    if found.byte_length() > 0:
        return found^
    found = _differs(String(at, " doc"), command.doc, entry.get("doc").as_string())
    if found.byte_length() > 0:
        return found^
    found = _differs(String(at, " idempotency"), _idempotency(command.idempotency), entry.get("idempotency").as_string())
    if found.byte_length() > 0:
        return found^
    found = _differs(String(at, " request"), command.request, entry.get("request").as_string())
    if found.byte_length() > 0:
        return found^
    found = _differs(String(at, " response"), command.response, entry.get("response").as_string())
    if found.byte_length() > 0:
        return found^
    if command.streaming != entry.get("streaming").as_bool():
        return String(at, " streaming differs")
    var key = entry.get("retry_key")
    if command.retry_key:
        found = _differs(
            String(at, " retry key"),
            _words(command.retry_key.value()),
            _words(_strings(key)) if key.is_array() else String("none"),
        )
    elif not key.is_null():
        found = String(at, " retry key: got none, want ", _words(_strings(key)))
    if found.byte_length() > 0:
        return found^
    var flags = entry.get("flags")
    if len(command.flags) != flags.array_len():
        return String(at, " has ", len(command.flags), " flags, want ", flags.array_len())
    for i in range(len(command.flags)):
        found = _flag_difference(at, command.flags[i], flags.element_at(i))
        if found.byte_length() > 0:
            return found^
    return String()


def test_the_command_table_equals_the_rust_golden() raises:
    var golden = _golden()
    var table = commands()
    assert_equal(golden.array_len(), 14)
    assert_equal(len(table), golden.array_len())
    for i in range(len(table)):
        var found = _difference(table[i], golden.element_at(i))
        if found.byte_length() > 0:
            raise Error(found)


def test_a_changed_entry_differs_from_the_golden() raises:
    var golden = _golden()
    var table = commands()
    assert_equal(_difference(table[0], golden.element_at(0)), "")
    # A command compared with another command's entry differs in its words.
    assert_true(_difference(table[0], golden.element_at(1)).byte_length() > 0)
    # Each part of an entry is compared: its doc, its call, its retry key,
    # and each flag's name, doc, field, kind, oneof, repetition and
    # requirement.
    var doc = table[1].copy()
    doc.doc = String(doc.doc, "!")
    assert_true(_difference(doc, golden.element_at(1)).byte_length() > 0)
    var rpc = table[1].copy()
    rpc.rpc = "GetJobs"
    assert_true(_difference(rpc, golden.element_at(1)).byte_length() > 0)
    var request = table[1].copy()
    request.request = "jobscheduler.v1.GetJobsRequest"
    assert_true(_difference(request, golden.element_at(1)).byte_length() > 0)
    var response = table[1].copy()
    response.response = "jobscheduler.v1.GetJobsResponse"
    assert_true(_difference(response, golden.element_at(1)).byte_length() > 0)
    var streaming = table[1].copy()
    streaming.streaming = True
    assert_true(_difference(streaming, golden.element_at(1)).byte_length() > 0)
    var idempotent = table[1].copy()
    idempotent.idempotency = Idempotency.IDEMPOTENT
    assert_true(_difference(idempotent, golden.element_at(1)).byte_length() > 0)
    var keyless = table[0].copy()
    keyless.retry_key = None
    assert_true(_difference(keyless, golden.element_at(0)).byte_length() > 0)
    var keyed = table[1].copy()
    keyed.retry_key = Optional[List[String]](["job_id"])
    assert_true(_difference(keyed, golden.element_at(1)).byte_length() > 0)
    var rekeyed = table[0].copy()
    rekeyed.retry_key = Optional[List[String]](["spec", "image"])
    assert_true(_difference(rekeyed, golden.element_at(0)).byte_length() > 0)
    var fewer = table[1].copy()
    fewer.flags = List[Flag]()
    assert_true(_difference(fewer, golden.element_at(1)).byte_length() > 0)


def test_a_changed_flag_differs_from_the_golden() raises:
    var golden = _golden()
    var table = commands()
    var name = table[1].copy()
    name.flags[0].name = "job"
    assert_true(_difference(name, golden.element_at(1)).byte_length() > 0)
    var doc = table[1].copy()
    doc.flags[0].doc = "The job."
    assert_true(_difference(doc, golden.element_at(1)).byte_length() > 0)
    var field = table[1].copy()
    field.flags[0].field = ["job", "id"]
    assert_true(_difference(field, golden.element_at(1)).byte_length() > 0)
    var kind = table[1].copy()
    kind.flags[0].kind = Kind.scalar(Kind.U64)
    assert_true(_difference(kind, golden.element_at(1)).byte_length() > 0)
    var repeated = table[1].copy()
    repeated.flags[0].repeated = True
    assert_true(_difference(repeated, golden.element_at(1)).byte_length() > 0)
    var required = table[1].copy()
    required.flags[0].required = False
    assert_true(_difference(required, golden.element_at(1)).byte_length() > 0)
    var oneof = table[1].copy()
    oneof.flags[0].oneof = Optional[String]("choice")
    assert_true(_difference(oneof, golden.element_at(1)).byte_length() > 0)
    # A kind is compared as Rust writes it: an enum with its values.
    var states = table[2].copy()
    var at = 0
    for i in range(len(states.flags)):
        if states.flags[i].name == "states":
            at = i
    states.flags[at].kind.choices[1].name = "JOB_STATE_WAITING"
    assert_true(_difference(states, golden.element_at(2)).byte_length() > 0)


def test_a_kind_is_written_as_rust_debug_writes_it() raises:
    assert_equal(kind_debug(Kind.scalar(Kind.BOOL)), "Bool")
    assert_equal(kind_debug(Kind.scalar(Kind.I32)), "I32")
    assert_equal(kind_debug(Kind.scalar(Kind.I64)), "I64")
    assert_equal(kind_debug(Kind.scalar(Kind.U32)), "U32")
    assert_equal(kind_debug(Kind.scalar(Kind.U64)), "U64")
    assert_equal(kind_debug(Kind.scalar(Kind.F32)), "F32")
    assert_equal(kind_debug(Kind.scalar(Kind.F64)), "F64")
    assert_equal(kind_debug(Kind.scalar(Kind.TEXT)), "Text")
    assert_equal(kind_debug(Kind.seconds()), "Seconds")
    assert_equal(kind_debug(Kind.file()), "File")
    var choices: List[Choice] = [Choice("unspecified", "SHADE_UNSPECIFIED"), Choice("dark-grey", "SHADE_DARK_GREY")]
    assert_equal(
        kind_debug(Kind.enumeration(choices.copy())),
        'Enum([("unspecified", "SHADE_UNSPECIFIED"), ("dark-grey", "SHADE_DARK_GREY")])',
    )
    assert_equal(kind_debug(Kind.pair(Kind.TEXT, Kind.TEXT, List[Choice]())), "Pair(Text, Text)")
    assert_equal(
        kind_debug(Kind.pair(Kind.TEXT, Kind.ENUM, choices.copy())),
        'Pair(Text, Enum([("unspecified", "SHADE_UNSPECIFIED"), ("dark-grey", "SHADE_DARK_GREY")]))',
    )


def main() raises:
    test_the_command_table_equals_the_rust_golden()
    test_a_changed_entry_differs_from_the_golden()
    test_a_changed_flag_differs_from_the_golden()
    test_a_kind_is_written_as_rust_debug_writes_it()
