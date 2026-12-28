# =============================================================================
# test_host_id.mojo: `--host-id-from-facts` (js_agent_host.host_id).
#
# Ports crates/js-agent/tests/agent/host_id_facts.rs: the id is the `host_id`
# of the facts file with unknown fields ignored, the id of `--host-id` is
# taken as given and reads no file, every way a facts file is refused says the
# flag, the file and the reason by exact text, and a flags file may carry the
# facts flag. The files are FakeFiles of js_agent_host.fake, so no real file
# is read.
#
# Differences from the Rust tests, each tested here: the reason of a file that
# is not JSON is komira json's (the tests check the part before it and that a
# reason is there), a member named twice reads as its last value (serde's map
# does too), and `schema` reads as `as_u64` does (a string, 1.0, 1e0, -1 and a
# number past u64 are "not an integer").
#
# Catches: a reader that refuses the extra fields of a newer hostkeeper, a
# default that reads a facts file nobody named, a refusal that is missing or
# does not name the file, an owner or mode rule that trusts another user's or
# a group-writable file, the schema read loosely (a string or a float taken
# for 1), a first duplicate member read instead of the last, the checks run in
# another order, and a bad id taken whole.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_agent_host.fake import FakeFiles
from js_agent_host.flags_file import expand_with
from js_agent_host.host_id import FactsError, SCHEMA, host_id_of
from js_agent_host.seams import FileFacts

comptime FACTS = "/var/lib/hostkeeper/facts.json"
comptime EUID: UInt32 = 1000
comptime HEAD = "--host-id-from-facts /var/lib/hostkeeper/facts.json: "
comptime GOOD = "{\"schema\":1,\"host_id\":\"web-04\"}"


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _file(text: String) -> FileFacts:
    """A facts file as the reader seam gives it: regular, mode 0644, owned by
    root."""
    return FileFacts(True, 0o644, UInt32(0), _bytes(text))


def _files(var facts: FileFacts) -> FakeFiles:
    """The files with `FACTS` of the given facts."""
    return FakeFiles().with_facts(FACTS, facts^)


def _error(from_facts: Optional[String], files: FakeFiles) -> Optional[FactsError]:
    """The refusal of the host id, or nothing."""
    try:
        _ = host_id_of(Optional[String](), from_facts, EUID, files)
    except e:
        return Optional[FactsError](e^)
    return None


def _refused(facts: FileFacts) -> String:
    """The text with which the facts file `facts` is refused; `accepted` when
    its id is taken."""
    var e = _error(Optional[String](String(FACTS)), _files(facts.copy()))
    if e:
        return e.value().message.copy()
    return String("accepted")


def _reason(text: String) -> String:
    """The text with which a regular root-owned facts file of `text` is
    refused."""
    return _refused(_file(text))


def _resolved(text: String) raises -> String:
    """The id of a regular root-owned facts file of `text`."""
    var got = host_id_of(Optional[String](), Optional[String](String(FACTS)), EUID, _files(_file(text)))
    return got.value().copy()


def _repeat(ch: String, n: Int) -> String:
    """`ch` `n` times."""
    var out = String()
    for _ in range(n):
        out += ch
    return out^


# ---- the id ----------------------------------------------------------------------


def test_the_id_is_the_host_id_of_the_file_and_unknown_fields_are_ignored() raises:
    """The id is the file's `host_id`; fields this agent does not know, at the
    top and inside `labels`, are ignored.

    Catches: a reader that refuses the extra fields of a newer hostkeeper."""
    var text = "{\"schema\":1,\"host_id\":\"web-04\",\"host_group\":\"web\",\"platform\":\"linux-x86_64\",\"labels\":{\"a\":\"b\"},\"later\":[1,2]}"
    assert_equal(_resolved(text), "web-04")


def test_a_file_owned_by_the_agents_own_user_is_as_good_as_roots() raises:
    """A facts file of the agent's user, mode 0600, gives its id like root's.

    Catches: an owner rule that trusts root alone."""
    var own = FileFacts(True, 0o600, EUID, _bytes(GOOD))
    var got = host_id_of(Optional[String](), Optional[String](String(FACTS)), EUID, _files(own^))
    assert_equal(got.value(), "web-04")


def test_a_file_owned_by_another_user_is_refused() raises:
    """A facts file of uid 4242 read by euid 1000 is refused naming the uid;
    uid 1001 and 999 (either side of the agent's own) are refused too.

    Catches: an owner check missing, so another user's file names the host."""
    assert_equal(
        _refused(FileFacts(True, 0o644, UInt32(4242), _bytes(GOOD))),
        HEAD + "owned by uid 4242, not root or the agent's user",
    )
    assert_equal(
        _refused(FileFacts(True, 0o644, UInt32(1001), _bytes(GOOD))),
        HEAD + "owned by uid 1001, not root or the agent's user",
    )
    assert_equal(
        _refused(FileFacts(True, 0o644, UInt32(999), _bytes(GOOD))),
        HEAD + "owned by uid 999, not root or the agent's user",
    )


def test_without_the_facts_flag_the_override_is_the_host_id_flag_or_none() raises:
    """With neither flag there is no override (the machine-id default applies),
    and `--host-id` is the override as given; neither reads a file (the files
    are empty and would fail).

    Catches: a default that reads a facts file nobody named."""
    var none = host_id_of(Optional[String](), Optional[String](), EUID, FakeFiles())
    assert_false(Bool(none))
    var named = host_id_of(Optional[String](String("node-5")), Optional[String](), EUID, FakeFiles())
    assert_equal(named.value(), "node-5")


def test_the_schema_this_agent_reads_is_one() raises:
    """The schema constant is 1.

    Catches: a schema constant moved without the texts."""
    assert_equal(Int(SCHEMA), 1)


# ---- the file as a file ------------------------------------------------------------


def test_a_missing_file_is_refused_with_the_reason_of_the_read() raises:
    """A path the reader cannot give is refused with the flag, the path and
    the reader's reason.

    Catches: a read failure that does not name the file."""
    var e = _error(Optional[String](String(FACTS)), FakeFiles())
    assert_equal(
        e.value().message,
        HEAD + "cannot be read: No such file or directory (os error 2)",
    )


def test_a_file_that_is_not_regular_is_refused() raises:
    """A directory or a pipe is not a regular file.

    Catches: a non-regular file read."""
    assert_equal(
        _refused(FileFacts(False, 0o644, UInt32(0), _bytes(GOOD))),
        HEAD + "not a regular file",
    )


def test_a_file_group_or_others_can_write_is_refused_with_its_mode() raises:
    """Modes 0664 and 0602 are refused naming the mode in four octal digits;
    0666 and 0620 too; 0640, 0604 and 0600 are accepted.

    Catches: one write bit missed, and a mode printed without its padding."""
    assert_equal(
        _refused(FileFacts(True, 0o664, UInt32(0), _bytes(GOOD))),
        HEAD + "writable by group or others (mode 0664)",
    )
    assert_equal(
        _refused(FileFacts(True, 0o602, UInt32(0), _bytes(GOOD))),
        HEAD + "writable by group or others (mode 0602)",
    )
    assert_equal(
        _refused(FileFacts(True, 0o666, UInt32(0), _bytes(GOOD))),
        HEAD + "writable by group or others (mode 0666)",
    )
    assert_equal(
        _refused(FileFacts(True, 0o620, UInt32(0), _bytes(GOOD))),
        HEAD + "writable by group or others (mode 0620)",
    )
    assert_equal(_refused(FileFacts(True, 0o640, UInt32(0), _bytes(GOOD))), "accepted")
    assert_equal(_refused(FileFacts(True, 0o604, UInt32(0), _bytes(GOOD))), "accepted")
    assert_equal(_refused(FileFacts(True, 0o600, UInt32(0), _bytes(GOOD))), "accepted")


def test_a_file_over_the_size_cap_is_refused_and_the_cap_is_inclusive() raises:
    """65537 bytes are refused as larger than 65536; exactly 65536 bytes of
    blanks pass the size rule and are refused as not JSON.

    Catches: a cap off by one in either direction."""
    assert_equal(
        _refused(FileFacts(True, 0o644, UInt32(0), _bytes(_repeat(" ", 65537)))),
        HEAD + "larger than 65536 bytes",
    )
    var at_cap = _refused(FileFacts(True, 0o644, UInt32(0), _bytes(_repeat(" ", 65536))))
    assert_true(at_cap.startswith(HEAD + "not JSON: "))


def test_a_file_that_is_not_utf8_is_refused() raises:
    """Bytes 0xFF 0xFE are refused as not UTF-8, before any JSON is read.

    Catches: bytes parsed as text without a check."""
    var raw = List[UInt8]()
    raw.append(UInt8(0xFF))
    raw.append(UInt8(0xFE))
    assert_equal(_refused(FileFacts(True, 0o644, UInt32(0), raw^)), HEAD + "not UTF-8")


def test_the_checks_on_the_file_run_in_rust_order() raises:
    """A file that breaks several rules is refused by the first of: not
    regular, writable, owner, size, UTF-8.

    Catches: checks reordered, so a text names another cause than the first."""
    var big_bad = List[UInt8]()
    for _ in range(65537):
        big_bad.append(UInt8(0xFF))
    assert_equal(
        _refused(FileFacts(False, 0o666, UInt32(4242), big_bad.copy())),
        HEAD + "not a regular file",
    )
    assert_equal(
        _refused(FileFacts(True, 0o666, UInt32(4242), big_bad.copy())),
        HEAD + "writable by group or others (mode 0666)",
    )
    assert_equal(
        _refused(FileFacts(True, 0o600, UInt32(4242), big_bad.copy())),
        HEAD + "owned by uid 4242, not root or the agent's user",
    )
    assert_equal(
        _refused(FileFacts(True, 0o600, UInt32(0), big_bad.copy())),
        HEAD + "larger than 65536 bytes",
    )
    var small_bad = List[UInt8]()
    small_bad.append(UInt8(0xFF))
    assert_equal(_refused(FileFacts(True, 0o600, UInt32(0), small_bad^)), HEAD + "not UTF-8")


# ---- the JSON ----------------------------------------------------------------------


def test_text_that_is_not_json_is_refused_with_a_reason() raises:
    """`host_id=web`, an empty file, a cut object and trailing text are each
    refused as `not JSON:` with a reason after it.

    Catches: bad JSON that is taken as an empty facts file, or that names no
    reason."""
    var texts: List[String] = ["host_id=web", "", "{\"schema\":1", String(GOOD) + " x", "{'a':1}", "{\"a\":1,}"]
    for text in texts:
        var why = _reason(text)
        assert_true(why.startswith(HEAD + "not JSON: "), why)
        assert_true(why.byte_length() > (HEAD + "not JSON: ").byte_length(), why)


def test_json_that_is_not_an_object_is_refused() raises:
    """An array, a string, a number, `null` and a boolean are not a JSON object.

    Catches: a top level that is not checked, read as an object anyway."""
    var texts: List[String] = ["[]", "\"web\"", "7", "null", "true", "[{\"schema\":1}]"]
    for text in texts:
        assert_equal(_reason(text), HEAD + "not a JSON object", text)


def test_a_schema_that_is_missing_or_not_an_integer_is_refused() raises:
    """No schema, `\"1\"`, 1.0, 1e0, -1, `null`, `true`, an array, and 2^64 are
    each `schema missing or not an integer`.

    Catches: a schema read loosely (a string or a float taken for 1), or a
    negative or overflowing one taken for a number."""
    var want = HEAD + "schema missing or not an integer"
    var texts: List[String] = [
        "{}",
        "{\"host_id\":\"a\"}",
        "{\"schema\":\"1\",\"host_id\":\"a\"}",
        "{\"schema\":1.0,\"host_id\":\"a\"}",
        "{\"schema\":1e0,\"host_id\":\"a\"}",
        "{\"schema\":-1,\"host_id\":\"a\"}",
        "{\"schema\":null,\"host_id\":\"a\"}",
        "{\"schema\":true,\"host_id\":\"a\"}",
        "{\"schema\":[1],\"host_id\":\"a\"}",
        "{\"schema\":18446744073709551616,\"host_id\":\"a\"}",
    ]
    for text in texts:
        assert_equal(_reason(text), want, text)


def test_a_schema_that_is_an_integer_other_than_one_is_refused_naming_it() raises:
    """Schemas 2, 0 and 4294967296 are refused saying which was found.

    Catches: a schema that is not 1 accepted, and the number lost from the
    text."""
    var found: List[String] = ["2", "0", "4294967296"]
    for n in found:
        assert_equal(
            _reason("{\"schema\":" + n + ",\"host_id\":\"a\"}"),
            HEAD + "schema " + n + ", this agent reads 1",
        )


def test_the_schema_is_judged_before_the_host_id() raises:
    """An unknown schema with no host id says the schema; a missing schema with
    a host id says the schema is missing.

    Catches: the two fields checked in the other order."""
    assert_equal(_reason("{\"schema\":2}"), HEAD + "schema 2, this agent reads 1")
    assert_equal(_reason("{\"host_id\":\"a\"}"), HEAD + "schema missing or not an integer")


def test_a_missing_host_id_is_refused() raises:
    """A file of schema 1 with no `host_id` is refused as such.

    Catches: a missing id that falls back to the machine id."""
    assert_equal(_reason("{\"schema\":1}"), HEAD + "host_id missing")
    assert_equal(_reason("{\"schema\":1,\"host\":\"a\"}"), HEAD + "host_id missing")


def test_a_host_id_that_is_not_a_string_is_refused() raises:
    """A number, `null`, a boolean, an array and an object are not a string.

    Catches: an id read from a value that is not text."""
    var texts: List[String] = [
        "{\"schema\":1,\"host_id\":7}",
        "{\"schema\":1,\"host_id\":null}",
        "{\"schema\":1,\"host_id\":true}",
        "{\"schema\":1,\"host_id\":[\"a\"]}",
        "{\"schema\":1,\"host_id\":{\"a\":1}}",
    ]
    for text in texts:
        assert_equal(_reason(text), HEAD + "host_id is not a string", text)


def test_a_host_id_the_wire_refuses_is_refused_with_its_reason() raises:
    """`Web 04` and the empty id are refused in the words of the id type; so
    is one of 64 characters; one of 63 is taken.

    Catches: an id taken whole without the id rule, or a reason that is lost."""
    var rule = " must be 1 to 63 characters of [a-z0-9._-]"
    assert_equal(
        _reason("{\"schema\":1,\"host_id\":\"Web 04\"}"),
        HEAD + "host_id: host id \"Web 04\"" + rule,
    )
    assert_equal(
        _reason("{\"schema\":1,\"host_id\":\"\"}"),
        HEAD + "host_id: host id \"\"" + rule,
    )
    var long64 = _repeat("a", 64)
    assert_equal(
        _reason("{\"schema\":1,\"host_id\":\"" + long64 + "\"}"),
        HEAD + "host_id: host id \"" + long64 + "\"" + rule,
    )
    var long63 = _repeat("a", 63)
    assert_equal(_resolved("{\"schema\":1,\"host_id\":\"" + long63 + "\"}"), long63)


def test_a_member_named_twice_reads_as_its_last_value() raises:
    """Of a repeated member the last value counts, as serde's map has it: a
    second host id wins, a second schema wins, and a bad first value is
    forgotten.

    Catches: a reader that takes the first member of the object."""
    assert_equal(_resolved("{\"schema\":1,\"host_id\":\"a\",\"host_id\":\"b\"}"), "b")
    assert_equal(_resolved("{\"schema\":2,\"schema\":1,\"host_id\":\"a\"}"), "a")
    assert_equal(
        _reason("{\"schema\":1,\"schema\":2,\"host_id\":\"a\"}"),
        HEAD + "schema 2, this agent reads 1",
    )
    assert_equal(_resolved("{\"schema\":1,\"host_id\":7,\"host_id\":\"ok\"}"), "ok")
    assert_equal(
        _reason("{\"schema\":1,\"host_id\":\"ok\",\"host_id\":7}"),
        HEAD + "host_id is not a string",
    )


def test_members_of_other_objects_are_not_the_top_level_ones() raises:
    """A `schema` or `host_id` inside `labels` is not read as the file's own,
    and the members may come in any order.

    Catches: a search that finds a nested member."""
    assert_equal(
        _resolved("{\"labels\":{\"schema\":9,\"host_id\":\"nested\"},\"host_id\":\"top\",\"schema\":1}"),
        "top",
    )
    assert_equal(
        _reason("{\"labels\":{\"host_id\":\"nested\"},\"schema\":1}"),
        HEAD + "host_id missing",
    )


def test_white_space_around_the_json_is_allowed() raises:
    """Leading and trailing blanks and a final newline do not matter.

    Catches: a strict reader that refuses a pretty-printed file."""
    assert_equal(_resolved("\n  {\n  \"schema\": 1,\n  \"host_id\": \"web-04\"\n}\n"), "web-04")


# ---- a flags file may carry the facts flag -----------------------------------------


def test_a_flags_file_can_carry_the_facts_flag() raises:
    """A flags file that carries `--host-id-from-facts=PATH` gives the id: the
    expanded words hold the flag and the path it names resolves to the file's
    id.

    Catches: a flag that works on the command line and not from a flags file."""
    var flags = "--server=https://leases.example:7300\n--pool=p\n--host-id-from-facts=/f/facts.json\n"
    var files = FakeFiles().with_facts(
        "/f/flags", FileFacts(True, 0o600, EUID, _bytes(flags))
    ).with_facts(
        "/f/facts.json", _file("{\"schema\":1,\"host_id\":\"mac-build-2\"}")
    )
    var args = List[String]()
    args.append("js-agent")
    args.append("--flags-file")
    args.append("/f/flags")
    var words = expand_with(args, EUID, files)
    assert_equal(len(words), 4)
    var prefix = String("--host-id-from-facts=")
    var path = Optional[String]()
    for i in range(len(words)):
        if words[i].startswith(prefix):
            path = Optional[String](String(unsafe_from_utf8=Span(words[i].as_bytes())[prefix.byte_length() :]))
    assert_equal(path.value(), "/f/facts.json")
    var id = host_id_of(Optional[String](), path, EUID, files)
    assert_equal(id.value(), "mac-build-2")


def main() raises:
    test_the_id_is_the_host_id_of_the_file_and_unknown_fields_are_ignored()
    test_a_file_owned_by_the_agents_own_user_is_as_good_as_roots()
    test_a_file_owned_by_another_user_is_refused()
    test_without_the_facts_flag_the_override_is_the_host_id_flag_or_none()
    test_the_schema_this_agent_reads_is_one()
    test_a_missing_file_is_refused_with_the_reason_of_the_read()
    test_a_file_that_is_not_regular_is_refused()
    test_a_file_group_or_others_can_write_is_refused_with_its_mode()
    test_a_file_over_the_size_cap_is_refused_and_the_cap_is_inclusive()
    test_a_file_that_is_not_utf8_is_refused()
    test_the_checks_on_the_file_run_in_rust_order()
    test_text_that_is_not_json_is_refused_with_a_reason()
    test_json_that_is_not_an_object_is_refused()
    test_a_schema_that_is_missing_or_not_an_integer_is_refused()
    test_a_schema_that_is_an_integer_other_than_one_is_refused_naming_it()
    test_the_schema_is_judged_before_the_host_id()
    test_a_missing_host_id_is_refused()
    test_a_host_id_that_is_not_a_string_is_refused()
    test_a_host_id_the_wire_refuses_is_refused_with_its_reason()
    test_a_member_named_twice_reads_as_its_last_value()
    test_members_of_other_objects_are_not_the_top_level_ones()
    test_white_space_around_the_json_is_allowed()
    test_a_flags_file_can_carry_the_facts_flag()
    print("test_host_id: PASS")
