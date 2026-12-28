# =============================================================================
# test_hello_fixtures.mojo: the hello of a fixture host equals Rust's.
#
# The shared fixtures of crates/js-agent/tests/fixtures/hello, which the Rust
# test `hello_fixtures.rs` reads too. A `<name>.host.json` gives a host and the
# command line of the agent on it: the platform, the user, the agent version,
# the words after the program name, the files the host reads, the facts of the
# files whose writer is checked, and the programs it runs with their output (or
# their failure). A file or a program the host does not list fails as the fakes
# of the Rust tests fail (`<path>: No such file or directory`, `No such file or
# directory (os error 2)`, `<program>: not found`). This test reads the command
# line (`read_agent_flags`) and makes the hello (`offer`) over fakes built from
# the host, and writes the result as the Rust test does: the first line is the
# compact JSON of the hello, or `refused: <text>`; then one line `warning:
# <text>` for each warning, in order; the file ends with a line break. The text
# must be the bytes of `<name>.expect.txt`.
#
# BUCK stages the directory in the test's directory as fixtures/hello
# (test_data), so the Rust and this offer are held to the same files; the
# directory holds exactly the listed fixtures and the README.
# =============================================================================

from std.os import listdir
from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from js_agent_host.facts import Platform
from js_agent_host.fake import FakeCommands, FakeFiles
from js_agent_host.flags import read_agent_flags
from js_agent_host.host import offer
from js_agent_host.seams import FileFacts

comptime DIR = "fixtures/hello/"


def _names() -> List[String]:
    """Every fixture, by its name, as the Rust test lists them."""
    return [
        "linux_two_a100",
        "linux_limited",
        "linux_machine_id",
        "linux_gpus_raised",
        "linux_detected_key",
        "linux_facts_foreign_owner",
    ]


def _read(name: String) raises -> String:
    """The text of the file `name` of the staged directory."""
    var text = String()
    with open(String(DIR) + name, "r") as f:
        text = f.read()
    return text


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _facts(member: JsonValue) raises -> FileFacts:
    """The facts a host lists for a file: whether it is regular, its mode, its
    owner and its text."""
    return FileFacts(
        member.get("regular").as_bool(),
        Int(member.get("mode").as_int64()),
        UInt32(member.get("uid").as_uint64()),
        _bytes(member.get("text").as_string()),
    )


def _files_of(host: JsonValue) raises -> FakeFiles:
    """The fake files of the host: its `files` and its `facts`."""
    var files = FakeFiles()
    if host.has("files"):
        var listed = host.get("files")
        for i in range(listed.num_members()):
            files = files^.with_file(listed.key_at(i), listed.value_at(i).as_string())
    if host.has("facts"):
        var listed = host.get("facts")
        for i in range(listed.num_members()):
            files = files^.with_facts(listed.key_at(i), _facts(listed.value_at(i)))
    return files^


def _commands_of(host: JsonValue) raises -> FakeCommands:
    """The fake programs of the host: each line (the program and its arguments
    joined by one space) with its output, or its failure."""
    var commands = FakeCommands()
    if host.has("commands"):
        var listed = host.get("commands")
        for i in range(listed.num_members()):
            var answer = listed.value_at(i)
            if answer.has("ok"):
                commands = commands^.with_output(listed.key_at(i), answer.get("ok").as_string())
            else:
                commands = commands^.with_failure(listed.key_at(i), answer.get("err").as_string())
    return commands^


def _rendered(name: String) raises -> String:
    """What the agent makes of the host of the fixture `name`, in the form of
    `<name>.expect.txt`."""
    var host = parse_json_value(_read(name + ".host.json"))
    var platform = Platform(
        host.get("platform").get("os").as_string(),
        host.get("platform").get("arch").as_string(),
    )
    var euid = UInt32(host.get("euid").as_uint64())
    var version = host.get("agent_version").as_string()
    var args = List[String]()
    args.append("js-agent")
    var words = host.get("args")
    for i in range(words.array_len()):
        args.append(words.element_at(i).as_string())
    var files = _files_of(host)
    var commands = _commands_of(host)
    var flags = read_agent_flags(args, euid, files, version)
    try:
        var prepared = offer(flags, platform, commands, files, version, euid)
        var text = prepared.hello.encode() + "\n"
        for warning in prepared.warnings:
            text += "warning: " + warning + "\n"
        return text^
    except e:
        return String("refused: ", e.message, "\n")


def test_each_host_makes_the_hello_of_its_expect_file() raises:
    """For each listed fixture, the command line of the host read and offered over
    the fake machine of the host gives exactly the text of its `.expect.txt`: the
    compact hello and the warnings in order, or the refusal.

    Catches: a hello that differs from the Rust agent's by a member, a figure, an order or a
    word."""
    for name in _names():
        assert_equal(_rendered(name), _read(name + ".expect.txt"), name)


def test_the_foreign_owner_fixture_is_refused_by_name() raises:
    """The host whose facts file is owned by uid 4242 (neither root nor the agent's
    user) is refused, and the refusal names the file and the uid.

    Catches: a facts file of another user being believed."""
    var text = _rendered("linux_facts_foreign_owner")
    assert_true(text.startswith("refused: "), text)
    assert_true("4242" in text, text)


def test_a_detected_key_fixture_is_refused_by_name() raises:
    """The host whose command line sets a detected capability is refused, naming
    the capability, with no hello.

    Catches: a detected capability set by the operator and a hello made anyway, or a refusal
    that does not name the key."""
    var text = _rendered("linux_detected_key")
    assert_true(text.startswith("refused: --capability: "), text)
    assert_true(" is detected and cannot be set" in text, text)


def test_a_fixture_that_is_not_refused_says_hello_first() raises:
    """The fixtures that make a hello start with its JSON object and end with a
    line break, and carry no refusal.

    Catches: an expect file whose first line is not the hello."""
    var names: List[String] = ["linux_two_a100", "linux_limited", "linux_machine_id"]
    for name in names:
        var text = _rendered(name)
        assert_true(text.startswith('{"protocol":{"min":1,"max":1},'), text)
        assert_true(text.endswith("\n"), text)
        assert_false("refused" in text, text)


def _sorted(var names: List[String]) -> List[String]:
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            names.swap_elements(j, j - 1)
            j -= 1
    return names^


def test_the_fixture_directory_holds_the_listed_files() raises:
    """The staged directory holds exactly the files of the listed fixtures (a
    `.host.json` and a `.expect.txt` each) and `README.md`.

    Catches: a fixture added to the directory (and so to the Rust test) but not read here, and a
    listed name whose file is gone."""
    var expected = List[String]()
    expected.append("README.md")
    for name in _names():
        expected.append(name + ".expect.txt")
        expected.append(name + ".host.json")
    var found = _sorted(listdir(String(DIR)))
    var wanted = _sorted(expected^)
    assert_equal(len(found), len(wanted))
    for i in range(len(wanted)):
        assert_equal(found[i], wanted[i])


def main() raises:
    test_each_host_makes_the_hello_of_its_expect_file()
    test_the_foreign_owner_fixture_is_refused_by_name()
    test_a_detected_key_fixture_is_refused_by_name()
    test_a_fixture_that_is_not_refused_says_hello_first()
    test_the_fixture_directory_holds_the_listed_files()
    print("test_hello_fixtures: PASS")
