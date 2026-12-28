# =============================================================================
# test_previous_release.mojo: the bodies two earlier releases sent, read with
# this package's types. The port of the current-type halves of
# crates/js-agent-wire/tests/previous_release.rs (release v0.1.135) and
# tests/previous_release_v0_1_208.rs (release v0.1.208), on the same files,
# which BUCK stages in the test's directory (test_data).
#
# Each decoded body is compared with the file as JSON values (member order
# and white space aside), as the Rust tests compare `serde_json::Value`s.
# =============================================================================

from std.collections import Dict
from std.testing import assert_equal, assert_false, assert_true

from json import JSON_ARRAY, JSON_OBJECT, JsonValue
from js_wire import (
    PER_JOB_CAPABILITY,
    START_FENCE_CAPABILITY,
    Ack,
    Heartbeat,
    HeartbeatReply,
    HeldState,
    Hello,
    Outcome,
)
from js_wire.codec import parse_document


def _read(path: String) raises -> String:
    var text: String
    with open(path, "r") as f:
        text = f.read()
    return text


def _same(
    actual: JsonValue, expected: JsonValue, path: String, overrides: Dict[String, String]
) raises:
    """`actual` equals `expected` as a JSON value, where the value at a path
    named in `overrides` is the JSON text it maps to instead. An object's
    members compare by name; an array's by position."""
    if path in overrides:
        var replaced = String(overrides[path])
        _same(actual, parse_document(replaced), path + "!", Dict[String, String]())
        return
    assert_equal(actual.kind, expected.kind, path)
    if expected.kind == JSON_OBJECT:
        assert_equal(len(actual.obj_keys), len(expected.obj_keys), path)
        for i in range(len(expected.obj_keys)):
            var key = expected.obj_keys[i]
            var found = -1
            for j in range(len(actual.obj_keys)):
                if actual.obj_keys[j] == key:
                    found = j
            assert_true(found >= 0, path + "." + key + " is missing")
            _same(actual.children[found], expected.children[i], path + "." + key, overrides)
    elif expected.kind == JSON_ARRAY:
        assert_equal(len(actual.children), len(expected.children), path)
        for i in range(len(expected.children)):
            _same(actual.children[i], expected.children[i], path + "." + String(i), overrides)
    else:
        assert_equal(actual.text, expected.text, path)
        assert_equal(actual.bool_val, expected.bool_val, path)


def _same_text(encoded: String, file_text: String, overrides: Dict[String, String]) raises:
    _same(parse_document(encoded), parse_document(file_text), "$", overrides)


def test_previous_agent_wire_is_still_accepted_by_the_new_wire_types() raises:
    """The v0.1.135 hello and heartbeat decode, pass their checks and encode
    back to the same JSON, with the new lists empty and no `per-job`; its
    reply's `start`, `stop` and `cancel` read as unknown commands, none
    refused, and its `UNKNOWN_LEASE` acknowledgement as `Unknown`, and the
    reply encodes as the file with exactly those changes. Catches a new field
    without a default, which would make a deployed agent's heartbeat or a
    deployed server's reply unreadable, and a retired command still acted on."""
    var hello_text = _read("v0.1.135/hello.json")
    var hello = Hello.decode(hello_text)
    hello.validate()
    assert_false(hello.capabilities.contains(PER_JOB_CAPABILITY))
    _same_text(hello.encode(), hello_text, Dict[String, String]())

    var beat_text = _read("v0.1.135/heartbeat.json")
    var beat = Heartbeat.decode(beat_text)
    beat.validate()
    assert_equal(len(beat.jobs), 0)
    assert_equal(len(beat.retired_jobs), 0)
    assert_equal(beat.held[0].run_id, "run-1")
    assert_true(beat.results[0].outcome == Outcome.TimedOut)
    _same_text(beat.encode(), beat_text, Dict[String, String]())

    var reply_text = _read("v0.1.135/reply.json")
    var reply = HeartbeatReply.decode(reply_text)
    var checked = reply.validate()
    assert_equal(len(checked.refused), 0)
    assert_equal(len(checked.commands), 3)
    assert_false(Bool(checked.acks))
    assert_false(Bool(checked.job_acks))
    assert_false(Bool(checked.retired_acks))
    for command in reply.commands:
        assert_true(command.is_unknown())
    assert_equal(len(reply.result_acks), 1)
    assert_equal(reply.result_acks[0].run_id, "r1")
    assert_true(reply.result_acks[0].ack == Ack.Unknown)
    assert_equal(len(reply.job_acks), 0)
    assert_equal(len(reply.retired_acks), 0)
    var overrides = Dict[String, String]()
    overrides["$.commands.0"] = '{"type":"unknown"}'
    overrides["$.commands.1"] = '{"type":"unknown"}'
    overrides["$.commands.2"] = '{"type":"unknown"}'
    overrides["$.result_acks.0.ack"] = '"UNKNOWN"'
    _same_text(reply.encode(), reply_text, overrides)


def test_a_v0_1_208_per_job_hello_decodes_with_every_field_kept() raises:
    """The hello of a v0.1.208 container agent decodes, passes the checks,
    keeps its capabilities, host, pool and disk, and encodes back to the same
    JSON. Catches a hello field the current types drop or refuse."""
    var text = _read("v0.1.208/hello_per_job.json")
    var hello = Hello.decode(text)
    hello.validate()
    assert_equal(hello.capabilities.get(PER_JOB_CAPABILITY).value(), "true")
    assert_equal(hello.capabilities.get(START_FENCE_CAPABILITY).value(), "true")
    assert_equal(hello.capabilities.get("exec").value(), "container")
    assert_equal(hello.capabilities.get("runtime").value(), "container")
    assert_equal(hello.host_id, "builder-01")
    assert_equal(hello.pool, "builders")
    assert_equal(hello.shape.disk_bytes, UInt64(500) << 30)
    assert_equal(len(hello.held), 0)
    _same_text(hello.encode(), text, Dict[String, String]())


def test_a_v0_1_208_native_hello_decodes_without_per_job_and_keeps_its_held_run() raises:
    """The hello of a v0.1.208 native agent decodes, passes the checks,
    reports neither `per-job` nor `start-fence`, keeps its held run and
    encodes back to the same JSON. Catches a current check that would refuse
    a run-keyed agent's restart hello."""
    var text = _read("v0.1.208/hello_native.json")
    var hello = Hello.decode(text)
    hello.validate()
    assert_false(hello.capabilities.contains(PER_JOB_CAPABILITY))
    assert_false(hello.capabilities.contains(START_FENCE_CAPABILITY))
    assert_equal(hello.capabilities.get("exec").value(), "sandbox-exec")
    assert_equal(len(hello.held), 1)
    assert_equal(hello.held[0].run_id, "run-1")
    assert_true(hello.held[0].state == HeldState.Running)
    _same_text(hello.encode(), text, Dict[String, String]())


def test_a_v0_1_208_heartbeat_with_held_runs_results_and_jobs_decodes_with_every_field_kept() raises:
    """A v0.1.208 heartbeat with held runs, run results, a load, listed jobs
    and a retired job decodes, passes the checks, reads each part as the
    release wrote it and encodes back to the same JSON. Catches a heartbeat
    field the current types drop or refuse: a refused heartbeat is an agent
    the server can no longer hear. It carries no swap facts, and reads with
    none."""
    var text = _read("v0.1.208/heartbeat.json")
    var beat = Heartbeat.decode(text)
    beat.validate()
    assert_equal(len(beat.held), 2)
    assert_equal(beat.held[0].run_id, "run-1")
    assert_true(beat.held[0].state == HeldState.Running)
    assert_equal(beat.held[1].run_id, "run-2")
    assert_true(beat.held[1].state == HeldState.ExitedUnacked)
    assert_equal(len(beat.results), 2)
    assert_equal(beat.results[0].run_id, "run-2")
    assert_equal(beat.results[0].lease_id, "7-3")
    assert_true(beat.results[0].outcome == Outcome.Succeeded)
    assert_equal(beat.results[1].run_id, "run-3")
    assert_equal(beat.results[1].lease_id, "7-4")
    assert_true(beat.results[1].outcome == Outcome.TimedOut)
    assert_equal(beat.results[1].exit_code.value(), Int32(137))
    assert_equal(beat.results[1].detail.value(), "wall limit")
    assert_true(Bool(beat.load))
    assert_equal(beat.disk_gib.value(), UInt64(400))
    assert_equal(len(beat.jobs), 2)
    assert_equal(beat.jobs[1].result.value().job_id, "job-2")
    assert_equal(len(beat.retired_jobs), 1)
    assert_equal(beat.retired_jobs[0], "job-0")
    assert_false(Bool(beat.swap_bytes))
    assert_false(Bool(beat.zswap))
    _same_text(beat.encode(), text, Dict[String, String]())


def test_a_v0_1_208_reply_decodes_with_its_run_commands_unknown() raises:
    """A v0.1.208 server's reply decodes and passes the reply's checks; its
    run `start`, `stop` and `cancel` read as unknown commands and its job
    start and job stop as themselves, in order; `UNKNOWN_LEASE` reads as
    `Unknown`; and it encodes as the file with exactly those changes. Catches
    a retired command or verdict still acted on, and a job command or
    acknowledgement the current types no longer read."""
    var text = _read("v0.1.208/reply.json")
    var reply = HeartbeatReply.decode(text)
    var checked = reply.validate()
    assert_equal(len(checked.refused), 0)
    assert_equal(len(checked.commands), 5)
    assert_false(Bool(checked.acks))
    assert_false(Bool(checked.job_acks))
    assert_false(Bool(checked.retired_acks))
    assert_equal(len(reply.commands), 5)
    for i in range(3):
        assert_true(reply.commands[i].is_unknown())
    assert_true(reply.commands[3].is_job_start())
    assert_equal(reply.commands[3].start.value().job_id, "job-3")
    assert_true(reply.commands[4].is_job_stop())
    assert_equal(reply.commands[4].job_id, "job-1")
    assert_equal(len(reply.result_acks), 2)
    assert_equal(reply.result_acks[0].run_id, "run-2")
    assert_true(reply.result_acks[0].ack == Ack.Accepted)
    assert_equal(reply.result_acks[1].run_id, "run-3")
    assert_true(reply.result_acks[1].ack == Ack.Unknown)
    assert_equal(len(reply.job_acks), 1)
    assert_equal(reply.job_acks[0].job_id, "job-2")
    assert_true(reply.job_acks[0].ack == Ack.Accepted)
    assert_equal(len(reply.retired_acks), 1)
    assert_equal(reply.retired_acks[0], "job-0")
    var overrides = Dict[String, String]()
    overrides["$.commands.0"] = '{"type":"unknown"}'
    overrides["$.commands.1"] = '{"type":"unknown"}'
    overrides["$.commands.2"] = '{"type":"unknown"}'
    overrides["$.result_acks.1.ack"] = '"UNKNOWN"'
    _same_text(reply.encode(), text, overrides)


def test_a_differing_value_is_not_the_same() raises:
    """The comparison above refuses what differs: another number, a member
    missing or added, another array length, another kind. Catches a
    comparison that would pass any two bodies."""
    var none = Dict[String, String]()
    var bodies: List[String] = ['{"a":2}', '{"b":1}', '{"a":1,"b":1}', '{"a":[1]}', '{"a":"1"}', '{"a":true}']
    for body in bodies:
        var refused = False
        try:
            _same_text(body, '{"a":1}', none)
        except:
            refused = True
        assert_true(refused, body)
    _same_text('{"b":[1,{"c":null}],"a":1}', '{"a":1,"b":[1,{"c":null}]}', none)


def main() raises:
    test_previous_agent_wire_is_still_accepted_by_the_new_wire_types()
    test_a_v0_1_208_per_job_hello_decodes_with_every_field_kept()
    test_a_v0_1_208_native_hello_decodes_without_per_job_and_keeps_its_held_run()
    test_a_v0_1_208_heartbeat_with_held_runs_results_and_jobs_decodes_with_every_field_kept()
    test_a_v0_1_208_reply_decodes_with_its_run_commands_unknown()
    test_a_differing_value_is_not_the_same()
    print("test_previous_release: PASS")
