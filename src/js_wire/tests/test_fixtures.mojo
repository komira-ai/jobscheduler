# =============================================================================
# test_fixtures.mojo: the shared fixtures of crates/js-agent-wire/tests/fixtures/
# wire, read here as the Rust test `golden.rs` reads them
# (`shared_fixtures_decode_check_and_encode_to_their_own_bytes` and
# `the_shared_fixture_directories_hold_the_listed_files`): every message of the
# agent wire, both ways (agent to server and server to agent), decodes, passes
# its own check, and encodes to the file's bytes again.
#
# BUCK stages the directory in the test's directory as fixtures/wire
# (test_data), so the Rust encoder and this one are held to the same files.
# =============================================================================

from std.os import listdir
from std.testing import assert_equal, assert_false, assert_true

from js_wire import (
    DispatchPoll,
    DispatchReply,
    Heartbeat,
    HeartbeatReply,
    Hello,
    HelloReply,
    JobSpec,
)

comptime DIR = "fixtures/wire/"


def _listed() -> List[String]:
    """Every fixture, by its path under fixtures/wire, as the Rust test lists
    them in `FIXTURES`."""
    return [
        "agent/dispatch_poll.json",
        "agent/dispatch_poll_minimal.json",
        "agent/heartbeat.json",
        "agent/heartbeat_exclusive_refused.json",
        "agent/heartbeat_minimal.json",
        "agent/hello.json",
        "agent/hello_minimal.json",
        "agent/hello_native.json",
        "server/dispatch_reply.json",
        "server/dispatch_reply_minimal.json",
        "server/heartbeat_reply.json",
        "server/heartbeat_reply_minimal.json",
        "server/hello_reply_refused.json",
        "server/hello_reply_refused_minimal.json",
        "server/hello_reply_welcome.json",
        "server/hello_reply_welcome_minimal.json",
        "server/job_spec.json",
        "server/job_spec_native.json",
        "server/job_spec_run.json",
    ]


def _read(name: String, mut seen: List[String]) raises -> String:
    """The text of the fixture `name`, which must be listed and read once."""
    var listed = False
    for entry in _listed():
        if entry == name:
            listed = True
    assert_true(listed, name + " is not listed")
    for entry in seen:
        assert_false(entry == name, name + " is read twice")
    seen.append(name)
    var text: String
    with open(DIR + name, "r") as f:
        text = f.read()
    return text


def _same(name: String, encoded: String, text: String) raises:
    assert_equal(encoded + "\n", text, name + " is not the encoding of its own decode")


def _hello(name: String, mut seen: List[String]) raises:
    var text = _read(name, seen)
    var hello = Hello.decode(text)
    hello.validate()
    _same(name, hello.encode(), text)


def _heartbeat(name: String, mut seen: List[String]) raises:
    """A heartbeat validates, and its load holds nothing `vet` would drop."""
    var text = _read(name, seen)
    var beat = Heartbeat.decode(text)
    beat.validate()
    if beat.load:
        var load = beat.load.value().copy()
        var before = load.encode()
        load.vet()
        assert_equal(load.encode(), before, name + ": vet drops part of the load")
    _same(name, beat.encode(), text)


def _poll(name: String, mut seen: List[String]) raises:
    var text = _read(name, seen)
    var poll = DispatchPoll.decode(text)
    poll.validate()
    _same(name, poll.encode(), text)


def _hello_reply(name: String, mut seen: List[String]) raises:
    var text = _read(name, seen)
    var reply = HelloReply.decode(text)
    reply.validate()
    _same(name, reply.encode(), text)


def _reply(name: String, mut seen: List[String]) raises:
    """A heartbeat reply admits every command, refuses none, gives every
    verdict as passed, and each job start's log sink passes its check."""
    var text = _read(name, seen)
    var reply = HeartbeatReply.decode(text)
    var checked = reply.validate()
    assert_equal(len(checked.commands), len(reply.commands), name)
    assert_equal(len(checked.refused), 0, name)
    assert_false(Bool(checked.acks), name + ": acks")
    assert_false(Bool(checked.exclusive), name + ": exclusive")
    assert_false(Bool(checked.job_acks), name + ": job_acks")
    assert_false(Bool(checked.retired_acks), name + ": retired_acks")
    assert_false(Bool(checked.unknown_jobs), name + ": unknown_jobs")
    assert_false(Bool(checked.log_grant), name + ": log_grant")
    assert_false(Bool(checked.host_taint), name + ": host_taint")
    for command in reply.commands:
        if command.is_job_start():
            _ = command.start.value().log_sink_checked()
    _same(name, reply.encode(), text)


def _dispatch_reply(name: String, mut seen: List[String]) raises:
    var text = _read(name, seen)
    var reply = DispatchReply.decode(text)
    reply.validate()
    for message in reply.messages:
        message.validate()
    _same(name, reply.encode(), text)


def _job_spec(name: String, mut seen: List[String]) raises:
    var text = _read(name, seen)
    var spec = JobSpec.decode(text)
    spec.validate()
    spec.require_pinned()
    _same(name, spec.encode(), text)


def test_shared_fixtures_decode_check_and_encode_to_their_own_bytes() raises:
    """Every message of the agent wire, both ways, decodes from its file,
    passes the check its type has, and encodes to the file's bytes again; each
    listed fixture is read once. The Rust test asserts the same of the same
    files, so it catches a member written in another order or spelling than
    Rust writes it, a skipped member written or a written member skipped, a
    default read differently, and a check that refuses what Rust accepts."""
    var seen = List[String]()
    _hello("agent/hello.json", seen)
    _hello("agent/hello_minimal.json", seen)
    _hello("agent/hello_native.json", seen)
    _heartbeat("agent/heartbeat.json", seen)
    _heartbeat("agent/heartbeat_exclusive_refused.json", seen)
    _heartbeat("agent/heartbeat_minimal.json", seen)
    _poll("agent/dispatch_poll.json", seen)
    _poll("agent/dispatch_poll_minimal.json", seen)
    _hello_reply("server/hello_reply_welcome.json", seen)
    _hello_reply("server/hello_reply_welcome_minimal.json", seen)
    _hello_reply("server/hello_reply_refused.json", seen)
    _hello_reply("server/hello_reply_refused_minimal.json", seen)
    _reply("server/heartbeat_reply.json", seen)
    _reply("server/heartbeat_reply_minimal.json", seen)
    _dispatch_reply("server/dispatch_reply.json", seen)
    _dispatch_reply("server/dispatch_reply_minimal.json", seen)
    _job_spec("server/job_spec.json", seen)
    _job_spec("server/job_spec_run.json", seen)
    _job_spec("server/job_spec_native.json", seen)
    assert_equal(len(seen), len(_listed()), "every listed fixture is read")


def _sorted(var names: List[String]) -> List[String]:
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            names.swap_elements(j, j - 1)
            j -= 1
    return names^


def test_the_shared_fixture_directories_hold_the_listed_files() raises:
    """The two staged directories hold exactly the listed files. It catches a
    fixture added to a directory (and so to the Rust test) but not read here,
    and a listed name whose file is gone."""
    var listed = List[String]()
    for dir in ["agent", "server"]:
        for name in _sorted(listdir(DIR + dir)):
            listed.append(String(dir) + "/" + name)
    var expected = _listed()
    assert_equal(len(listed), len(expected))
    for i in range(len(expected)):
        assert_equal(listed[i], expected[i])


def main() raises:
    test_shared_fixtures_decode_check_and_encode_to_their_own_bytes()
    test_the_shared_fixture_directories_hold_the_listed_files()
    print("test_fixtures: PASS")
