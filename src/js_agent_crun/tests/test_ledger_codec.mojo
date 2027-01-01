# =============================================================================
# test_ledger_codec.mojo: the form of a sidecar: the bytes written for an
# entry, what the reader accepts and refuses, the scan that tells a torn
# sidecar from a broken one, the bytes of a file read, and the texts the
# reports carry.
#
# These tests have no Rust counterpart by name; they pin the byte form of
# crates/js-agent/src/crun/ledger.rs that the Rust tests (ledger_tests.rs) and
# the shared fixtures (test_ledger_fixtures.mojo) leave open: the serde
# `deny_unknown_fields` and duplicate-member refusals, the `is_eof` the torn
# rule asks of serde_json, the `{:?}` of a name in a refusal, and `body_of`.
#
# Differences from the Rust tests: the texts after `it is not a sidecar: ` are
# this package's wording (Rust's carry serde's ` at line L column C`), so the
# tests assert the words of the refusals that are ours and the prefix of the
# ones that are komira's.
#
# Catches: a member written that a Rust agent refuses (unknown, twice, or out
# of form), an unknown or duplicate member read as good, a label written twice
# that is refused (a map takes the last), a number read that serde refuses (a
# fraction, a negative, a value past its type), a sidecar of a form that is not
# read taken as one, a name that is not the file's taken as its own, a JSON text
# cut short read as broken (its lease kept for ever) or a broken one as cut (its
# lease removed), a file read that is a link, a directory or longer than it
# may be, and a refusal whose name is not quoted as Rust quotes it.
# =============================================================================

from std.os import listdir, mkdir, remove, rmdir, symlink
from std.os.path import isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.posix_io import RawWriteFd

from js_types import TextMap

from js_agent_crun.ledger_read import (
    ReadError,
    ReadErrorKind,
    body_of,
    debug_quote,
    decode_entry,
    is_cut,
    is_leaf,
    parse_sidecar,
    torn_entry,
)
from js_agent_crun.ledger_types import Booked, Entry, MAX_BYTES, Phase, Reason, Supervisor
from js_agent_crun.names import container_name

comptime NAME = "js-9c3f6a8a5ba885b0-r1"
comptime _HEAD = '{"version":2,"agent":"agent-a","run_id":"r1","name":"js-9c3f6a8a5ba885b0-r1","labels":{"jobscheduler.dev/agent":"agent-a"}'


def _remove_tree(path: String):
    """Removes `path` and everything under it; what cannot be removed is
    left."""
    try:
        if islink(path) or not isdir(path):
            remove(path)
            return
        var names = listdir(path)
        for i in range(len(names)):
            _remove_tree(path + "/" + names[i])
        rmdir(path)
    except:
        pass


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _put(path: String, body: List[UInt8]) raises:
    """Makes the file `path` hold `body`."""
    var file = RawWriteFd.open_truncate(path)
    if len(body) > 0:
        file.write_bytes(Span(body))
    file.close()


def _doc(rest: String) -> String:
    """A sidecar of agent-a's run r1 with the members `rest` after its labels."""
    return String(_HEAD) + rest + "}"


def _refused(text: String) -> String:
    """Why `decode_entry` refuses `text`, or `accepted`."""
    try:
        _ = decode_entry(_bytes(text))
    except e:
        if e.kind != ReadErrorKind.NOT_A_SIDECAR:
            return "wrong kind"
        return e.message.copy()
    return "accepted"


def _cut(text: String) -> Bool:
    """Whether `text` is a proper prefix of a JSON value."""
    var body = _bytes(text)
    return is_cut(body, len(body))


def _entry_json(entry: Entry) -> String:
    var bytes = entry.to_json()
    return String(unsafe_from_utf8=Span(bytes))


# Catches: a member written that a Rust agent refuses, out of order, or a member that is none written.
def test_an_entry_is_written_in_the_compact_form_serde_gives_it() raises:
    var made = Entry.new("agent-a", "r1", NAME, _map_of("k", "v"))
    assert_equal(
        _entry_json(made),
        '{"version":2,"agent":"agent-a","run_id":"r1","name":"js-9c3f6a8a5ba885b0-r1","labels":{"jobscheduler.dev/agent":"agent-a","k":"v"},"state":"starting"}',
    )
    made.booked = Optional[Booked](Booked(1500, 1073741824, Optional[UInt64](), List[UInt32](), 1))
    made.supervisor = Optional[Supervisor](Supervisor(42, 777))
    made.image_digest = Optional[String]("a\"b")
    assert_equal(
        _entry_json(made),
        '{"version":2,"agent":"agent-a","run_id":"r1","name":"js-9c3f6a8a5ba885b0-r1","labels":{"jobscheduler.dev/agent":"agent-a","k":"v"},"state":"starting","booked":{"cpu_millis":1500,"memory_bytes":1073741824,"gpus":[],"slot":1},"image_digest":"a\\"b","supervisor":{"pid":42,"start":777}}',
    )
    var old = Entry(1, "agent-a", "r1", NAME, _map_of("jobscheduler.dev/agent", "agent-a"))
    assert_equal(
        _entry_json(old),
        '{"version":1,"agent":"agent-a","run_id":"r1","name":"js-9c3f6a8a5ba885b0-r1","labels":{"jobscheduler.dev/agent":"agent-a"}}',
    )


def _map_of(key: String, value: String) -> TextMap:
    """A map of the one pair."""
    var map = TextMap()
    _ = map.insert(key.copy(), value.copy())
    return map^


# Catches: a reader that needs one key order, refuses a label named twice, or refuses a null optional member.
def test_an_entry_is_read_in_either_key_order_and_a_label_named_twice_takes_the_last() raises:
    var sorted_keys = _bytes(
        '{"agent":"agent-a","labels":{"jobscheduler.dev/agent":"agent-a"},"name":"js-9c3f6a8a5ba885b0-r1","run_id":"r1","version":1}'
    )
    var entry = decode_entry(sorted_keys)
    assert_equal(entry.version, UInt32(1))
    assert_false(Bool(entry.state))
    var twice = decode_entry(_bytes(String(_HEAD).replace('"agent-a"}', '"agent-a","k":"one","k":"two"}') + "}"))
    assert_equal(twice.labels.get("k").value(), "two")
    var nulls = decode_entry(_bytes(_doc(',"state":null,"booked":null,"wall_ms":null,"lease_dir":null')))
    assert_true(not nulls.state and not nulls.booked and not nulls.wall_ms and not nulls.lease_dir)
    var booked = decode_entry(_bytes(_doc(',"booked":{"cpu_millis":1,"memory_bytes":2,"slot":3}')))
    assert_true(booked.booked.value() == Booked(1, 2, Optional[UInt64](), List[UInt32](), 3), "disk and gpus default")
    var full = decode_entry(_bytes(_doc(',"booked":{"cpu_millis":1,"memory_bytes":18446744073709551615,"disk_bytes":5,"gpus":[4294967295],"slot":3}')))
    assert_equal(full.booked.value().memory_bytes, UInt64.MAX)
    assert_equal(full.booked.value().gpus[0], UInt32(4294967295))


# Catches: an unknown or duplicate member read as good, or a missing required member accepted.
def test_an_entry_the_struct_does_not_describe_is_refused() raises:
    var prefix = "it is not a sidecar: "
    assert_equal(_refused(_doc(',"version":2')), prefix + "duplicate field `version`")
    assert_equal(
        _refused(_doc(',"extra":1')),
        prefix
        + "unknown field `extra`, expected one of `version`, `agent`, `run_id`, `name`, `labels`, `state`, `allocation`,"
        " `booked`, `started_wall_ms`, `wall_ms`, `lease_dir`, `cgroup`, `scratch`, `exit_record`, `image_digest`,"
        " `supervisor`",
    )
    assert_equal(
        _refused(_doc(',"booked":{"cpu_millis":1,"memory_bytes":2,"slot":3,"x":1}')),
        prefix + "unknown field `x`, expected one of `cpu_millis`, `memory_bytes`, `disk_bytes`, `gpus`, `slot`",
    )
    assert_equal(
        _refused(_doc(',"supervisor":{"pid":1,"start":2,"x":1}')),
        prefix + "unknown field `x`, expected one of `pid`, `start`",
    )
    assert_equal(
        _refused(_doc(',"supervisor":{"pid":1,"pid":2,"start":2}')),
        prefix + "duplicate field `pid`",
    )
    assert_equal(_refused('{"version":2}'), prefix + "missing field `agent`")
    assert_equal(_refused(_doc(',"supervisor":{"pid":1}')), prefix + "missing field `start`")
    assert_equal(_refused("[1]"), prefix + "invalid type: expected a sidecar as an object")
    assert_true(_refused("not json").startswith(prefix + "JsonError:"))
    assert_true(_refused("").startswith(prefix))
    assert_true(_refused(String(_HEAD) + "} x").startswith(prefix))


# Catches: a number read that serde refuses (a fraction, a negative, past its type), or a wrong type accepted.
def test_a_member_of_the_wrong_type_or_range_is_refused() raises:
    var prefix = "it is not a sidecar: "
    assert_equal(_refused(_doc(',"started_wall_ms":1.5')), prefix + "invalid type for `started_wall_ms`: expected an integer")
    assert_equal(_refused(_doc(',"started_wall_ms":1e2')), prefix + "invalid type for `started_wall_ms`: expected an integer")
    assert_equal(_refused(_doc(',"started_wall_ms":-1')), prefix + "invalid value for `started_wall_ms`: out of range")
    assert_equal(_refused(_doc(',"started_wall_ms":"1"')), prefix + "invalid type for `started_wall_ms`: expected an integer")
    assert_equal(_refused(_doc(',"supervisor":{"pid":4294967296,"start":1}')), prefix + "invalid value for `pid`: out of range")
    assert_equal(_refused(_doc(',"wall_ms":18446744073709551616')), prefix + "invalid value for `wall_ms`: out of range")
    assert_equal(_refused(_doc(',"allocation":5')), prefix + "invalid type for `allocation`: expected a string")
    assert_equal(_refused(_doc(',"state":"paused"')), prefix + "unknown variant `paused`, expected `starting` or `running`")
    assert_equal(_refused(_doc(',"state":1')), prefix + "invalid type for `state`: expected a string")
    assert_equal(_refused(_doc(',"booked":{"cpu_millis":1,"memory_bytes":2,"gpus":null,"slot":3}')), prefix + "invalid type for `gpus`: expected a sequence")
    assert_equal(_refused(_doc(',"booked":{"cpu_millis":1,"memory_bytes":2,"gpus":[1.5],"slot":3}')), prefix + "invalid type for `gpus`: expected an integer")
    assert_equal(_refused(_doc(',"booked":{"cpu_millis":1,"memory_bytes":2,"gpus":5,"slot":3}')), prefix + "invalid type for `gpus`: expected a sequence")
    assert_equal(_refused(String(_HEAD).replace('"agent-a"}', '"agent-a","k":1}') + "}"), prefix + "invalid type for the label `k`: expected a string")
    assert_true(_refused(String(_HEAD).replace('"labels":{"jobscheduler.dev/agent":"agent-a"}', '"labels":null') + "}").startswith(prefix))


# Catches: a form that is not read taken as one, a name that is not the file's taken as its own, or a torn rule that ignores whose name it is.
def test_a_sidecar_of_a_form_or_name_that_is_not_its_own_is_refused() raises:
    var body = _bytes(_doc(""))
    assert_equal(parse_sidecar(NAME, body).version, UInt32(2))
    assert_equal(_parse_refusal(NAME, _doc("").replace('"version":2', '"version":0')), "its form is version 0")
    assert_equal(_parse_refusal(NAME, _doc("").replace('"version":2', '"version":3')), "its form is version 3")
    assert_equal(_parse_refusal("js-9c3f6a8a5ba885b0-r2", _doc("")), 'it names the lease "js-9c3f6a8a5ba885b0-r1", which is not its own name\'s')
    assert_equal(
        _parse_refusal(NAME, _doc("").replace('"name":"js-9c3f6a8a5ba885b0-r1"', '"name":"a\\"b\\n"')),
        'it names the lease "a\\"b\\n", which is not its own name\'s',
    )
    assert_equal(
        _parse_refusal(NAME, _doc("").replace('"agent":"agent-a"', '"agent":"agent-b"')),
        'it names the lease "js-9c3f6a8a5ba885b0-r1", which is not its own name\'s',
    )
    assert_true(Bool(torn_entry("agent-a", NAME, _bytes('{"version":2,"a'))), "cut and this agent's")
    assert_false(Bool(torn_entry("agent-b", NAME, _bytes('{"version":2,"a'))), "another agent's name")
    assert_false(Bool(torn_entry("agent-a", NAME, _bytes("not json"))), "broken, not cut")


def _parse_refusal(stem: String, text: String) -> String:
    """Why `parse_sidecar` refuses `text` as the sidecar of `stem`."""
    try:
        _ = parse_sidecar(stem, _bytes(text))
    except e:
        return e.message.copy()
    return "accepted"


# Catches: a JSON text cut short read as broken (its lease kept for ever) or a broken one as cut (its lease removed).
def test_the_scan_tells_a_text_cut_short_from_one_that_is_broken() raises:
    var cut: List[String] = [
        "",
        "   ",
        "{",
        '{"a"',
        '{"a":',
        '{"a":1,',
        '{"a":"x',
        '{"a":"\\',
        '{"a":tru',
        "[1,",
        "[",
        '["a',
        '[{"a":[1,2',
        "-",
        "1.",
        "1e",
        "1e+",
        '{"a":"\\u12',
        '"\\ud800',
        '"\\ud800\\u',
        "tru",
        "nul",
        "fals",
        '{"a":1',
        '{"a":{"b":[]}',
        " \t\r\n[",
    ]
    for text in cut:
        assert_true(_cut(text), "cut: " + text)
    var broken: List[String] = [
        "not json",
        "{]",
        "{}x",
        '{"a":1}',
        '{"a":1}   ',
        "1",
        "[1,]",
        '{"a":1,}',
        '{"a" 1',
        "[1 2]",
        '"a\nb"',
        '"\\x"',
        "01",
        "truex",
        "nulll",
        '{"a":1}{',
        '"\\ud800x"',
        '"\\udc00"',
        '"\\u12g4"',
        "-x",
        "1.x",
        "1e+x",
        "{1:2}",
        "]",
        chr(0),
    ]
    for text in broken:
        assert_false(_cut(text), "not cut: " + text)
    var ends_in_a_sequence = List[UInt8]()
    ends_in_a_sequence.append(34)
    ends_in_a_sequence.append(0xC3)
    assert_true(is_cut(ends_in_a_sequence, 2), "a string cut inside a character")
    var bad_utf8 = List[UInt8]()
    bad_utf8.append(34)
    bad_utf8.append(0xFF)
    bad_utf8.append(34)
    assert_false(is_cut(bad_utf8, 3), "a string that is not UTF-8")
    var accent = List[UInt8]()
    accent.append(34)
    accent.append(0xC3)
    accent.append(0xA9)
    assert_true(is_cut(accent, 3), "a whole character, and no closing quote")
    accent.append(34)
    assert_false(is_cut(accent, 4), "a whole string is a whole value")
    var deep = String("[") * 127
    assert_true(_cut(deep), "127 containers are read")
    assert_false(_cut(deep + "["), "the 128th is the limit serde has")


# Catches: a name with a separator or a leading dot accepted as a lease's.
def test_a_leaf_is_one_path_component_of_a_lease_names_characters() raises:
    var leaves: List[String] = ["a", "js-9c3f6a8a5ba885b0-r1", "x..", "A_b.c-d", String("a") * 255]
    for name in leaves:
        assert_true(is_leaf(name), name)
    var others: List[String] = ["", ".", "..", ".hidden", "a/b", "../x", "a b", "é", String("a") * 256]
    for name in others:
        assert_false(is_leaf(name), name)


# Catches: a refusal whose name is not quoted as Rust quotes it.
def test_a_name_is_quoted_as_rust_quotes_a_string() raises:
    assert_equal(debug_quote("plain"), '"plain"')
    assert_equal(debug_quote(""), '""')
    assert_equal(debug_quote('a"b\\c'), '"a\\"b\\\\c"')
    assert_equal(debug_quote("a\nb\rc\td"), '"a\\nb\\rc\\td"')
    assert_equal(debug_quote("a" + chr(0) + "b"), '"a\\0b"')
    assert_equal(debug_quote(chr(1) + chr(0x1F) + chr(0x7F)), '"\\u{1}\\u{1f}\\u{7f}"')
    assert_equal(debug_quote("it's"), '"it\'s"')


# Catches: a link followed, a directory read, or a file read past 64 KiB.
def test_the_bytes_of_a_file_are_read_only_from_a_regular_file_of_bounded_size() raises:
    var dir = realpath(mkdtemp())
    var exact = List[UInt8](length=MAX_BYTES, fill=UInt8(32))
    _put(dir + "/exact", exact)
    assert_equal(len(body_of(dir + "/exact")), MAX_BYTES)
    var over = List[UInt8](length=MAX_BYTES + 1, fill=UInt8(32))
    _put(dir + "/over", over)
    assert_equal(_body_refusal(dir + "/over"), "it is longer than 65536 bytes")
    _put(dir + "/empty", List[UInt8]())
    assert_equal(len(body_of(dir + "/empty")), 0)
    mkdir(dir + "/dir")
    assert_equal(_body_refusal(dir + "/dir"), "it is not a regular file")
    symlink(dir + "/exact", dir + "/link")
    var link = _body_refusal(dir + "/link")
    assert_true(link.startswith("cannot be opened: "), link)
    assert_true("ELOOP" in link, link)
    var missing = _body_refusal(dir + "/missing")
    assert_true(missing.startswith("cannot be opened: "), missing)
    assert_true("ENOENT" in missing, missing)
    _remove_tree(dir)


def _body_refusal(path: String) -> String:
    """Why `body_of` refuses `path`, or `read`."""
    try:
        _ = body_of(path)
    except e:
        return e.message.copy()
    return "read"


# Catches: a report line whose words change (the lease server's operators read them).
def test_the_reasons_of_a_removal_are_worded_for_the_report() raises:
    assert_equal(String(Reason.old_form()), "its record is of an old form")
    assert_equal(String(Reason.never_ran()), "its container never started")
    assert_equal(String(Reason.inconsistent("a check")), "its record does not hold: a check")
    assert_equal(String(Reason.no_record()), "nothing records it")
    assert_true(Reason.inconsistent("a") != Reason.inconsistent("b"))
    assert_true(Reason.never_ran() == Reason.never_ran())
    assert_equal(String(Phase.STARTING), "starting")
    assert_equal(String(Phase.RUNNING), "running")
    assert_equal(container_name("agent-a", "r1"), NAME)


def main() raises:
    test_an_entry_is_written_in_the_compact_form_serde_gives_it()
    test_an_entry_is_read_in_either_key_order_and_a_label_named_twice_takes_the_last()
    test_an_entry_the_struct_does_not_describe_is_refused()
    test_a_member_of_the_wrong_type_or_range_is_refused()
    test_a_sidecar_of_a_form_or_name_that_is_not_its_own_is_refused()
    test_the_scan_tells_a_text_cut_short_from_one_that_is_broken()
    test_a_leaf_is_one_path_component_of_a_lease_names_characters()
    test_a_name_is_quoted_as_rust_quotes_a_string()
    test_the_bytes_of_a_file_are_read_only_from_a_regular_file_of_bounded_size()
    test_the_reasons_of_a_removal_are_worded_for_the_report()
    print("test_ledger_codec: PASS")
