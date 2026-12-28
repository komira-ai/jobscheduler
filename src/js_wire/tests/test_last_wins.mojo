# =============================================================================
# test_last_wins.mojo: a member repeated inside a value that Rust reads into a
# `serde_json::Value` before its type (a command of a reply, a dispatched
# start, every `log_sink::lenient` member) keeps its last value, as the
# `Value` keeps it, where a member repeated in a plain struct is refused.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire import Dispatched, Heartbeat, HeartbeatReply, HeldJob, JobStartSpec
from js_wire.codec import last_wins, parse_document, text_of


def test_last_wins_keeps_the_last_of_a_repeated_member_at_every_depth() raises:
    """In each object, inside arrays and objects alike, a repeated member
    keeps its last value and the other members are kept. Catches the first
    value kept, or a nested object left with its repeat."""
    var v = last_wins(parse_document('{"a":1,"b":{"c":1,"c":2},"a":[{"d":1,"d":3}],"e":true}'))
    assert_equal(len(v.obj_keys), 3)
    assert_equal(v.obj_keys[0], "b")
    assert_equal(v.obj_keys[1], "a")
    assert_equal(v.obj_keys[2], "e")
    assert_equal(len(v.children[0].obj_keys), 1)
    assert_equal(v.children[0].children[0].text, "2")
    assert_equal(len(v.children[1].children[0].obj_keys), 1)
    assert_equal(v.children[1].children[0].children[0].text, "3")
    assert_true(v.children[2].bool_val)


def test_a_repeated_member_in_a_command_keeps_its_last_value() raises:
    """A job stop whose `job_id` is given twice reads as the stop of the last
    one, as Rust's `commands_or_unknown` reads it, not as an unknown command.
    Catches a stop lost because its element repeats a member."""
    var reply = HeartbeatReply.decode(
        '{"commands":[{"type":"job_stop","job_id":"a","job_id":"b"}],"result_acks":[],"taint_ack":false}'
    )
    assert_true(reply.commands[0].is_job_stop())
    assert_equal(reply.commands[0].job_id, "b")


comptime _START_HEAD = '{"job_id":"job-1","allocation_id":"00112233445566778899aabbccddeeff","command":["make"],"booked":{"cpu_millis":1000,"memory_bytes":1073741824},"wall_ms":30000'
comptime _SINK = '{"endpoint":"https://s3.example.com","region":"region-1","bucket":"example-bucket","prefix":"logs/job-1/","path_style":true}'
comptime _SIZING = '{"class":"root.crates.js-sched","cpu":"class","memory":"over-cap"}'


def test_a_repeated_member_in_a_lenient_start_member_keeps_its_last_value() raises:
    """A job start whose `log_sink` and `sizing` each repeat a member reads
    them as Rust's `log_sink::lenient` does, with the last value, and encodes
    as the start without the repeats. Catches a sink or a sizing read as
    absent because a member repeats."""
    var clean = JobStartSpec.decode(String(_START_HEAD) + ',"log_sink":' + _SINK + ',"sizing":' + _SIZING + "}")
    var repeated = JobStartSpec.decode(
        String(_START_HEAD)
        + ',"log_sink":{"endpoint":"https://other.example.com",'
        + String(String(_SINK)[byte=1:])
        + ',"sizing":{"class":"x",'
        + String(String(_SIZING)[byte=1:])
        + "}"
    )
    assert_true(Bool(repeated.log_sink))
    assert_true(Bool(repeated.sizing))
    assert_equal(repeated.encode(), clean.encode())


def test_a_repeated_member_in_a_lenient_result_member_keeps_its_last_value() raises:
    """A job result whose `usage`, `cpu_series`, `memory_series` and `logs`
    each repeat a member reads them with the last value, as Rust's lenient
    decoder does. Catches telemetry dropped because a member repeats."""
    var head = '{"job_id":"job-2","state":"exited_unacked","result":{"job_id":"job-2","allocation_id":"00112233445566778899aabbccddeeff","outcome":"succeeded",'
    var clean_text = head + '"usage":{"peak_memory_bytes":2048,"cpu_usage_usec":12000000},"cpu_series":{"granularity_secs":4,"points":[0,120,1600,65535],"run_usec":12000000,"partial":true},"memory_series":{"granularity_secs":8,"points":[0,512,2048,4294967295],"run_usec":24000000,"partial":true,"counts_swap":true},"logs":{"stdout_bytes":10,"stderr_bytes":0,"stdout_dropped":0,"stderr_dropped":0}}}'
    var repeated_text = head + '"usage":{"peak_memory_bytes":1,"peak_memory_bytes":2048,"cpu_usage_usec":12000000},"cpu_series":{"granularity_secs":2,"granularity_secs":4,"points":[0,120,1600,65535],"run_usec":12000000,"partial":true},"memory_series":{"granularity_secs":8,"points":[9],"points":[0,512,2048,4294967295],"run_usec":24000000,"partial":true,"counts_swap":true},"logs":{"stdout_bytes":1,"stdout_bytes":10,"stderr_bytes":0,"stdout_dropped":0,"stderr_dropped":0}}}'
    var clean = HeldJob.from_json(parse_document(clean_text))
    var repeated = HeldJob.from_json(parse_document(repeated_text))
    var result = repeated.result.value().copy()
    assert_true(Bool(result.usage))
    assert_true(Bool(result.cpu_series))
    assert_true(Bool(result.memory_series))
    assert_true(Bool(result.logs))
    var a = List[UInt8]()
    clean.write_json(a)
    var b = List[UInt8]()
    repeated.write_json(b)
    assert_equal(text_of(b), text_of(a))


def test_a_repeated_member_in_a_dispatched_start_keeps_its_last_value() raises:
    """A dispatched start whose body repeats `job_id` reads the body with the
    last value, as Rust's `lenient_start` does, so the start is kept. Catches
    a start read as absent, which the message's check then refuses."""
    var message = Dispatched.from_json(
        parse_document(
            '{"kind":"start","job_id":"job-3","allocation_id":"00112233445566778899aabbccddeeff","start":{"job_id":"x","job_id":"job-3","allocation_id":"00112233445566778899aabbccddeeff","image":"ubuntu:24.04@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","command":["true"],"booked":{"cpu_millis":1000,"memory_bytes":1073741824},"wall_ms":30000}}'
        )
    )
    assert_true(Bool(message.start))
    assert_equal(message.start.value().job_id, "job-3")
    message.validate()


def test_a_repeated_member_in_a_log_grant_or_its_state_keeps_its_last_value() raises:
    """A reply's `log_grant` and a heartbeat's `log_grant_state` that repeat a
    member read with the last value, as `log_sink::lenient` reads them.
    Catches a grant or a state read as absent because a member repeats."""
    var reply = HeartbeatReply.decode(
        '{"commands":[],"result_acks":[],"taint_ack":false,"log_grant":{"access_key_id":"old","access_key_id":"example-key-id","secret_access_key":"example-secret-value","expires_at_ms":123456789}}'
    )
    assert_true(Bool(reply.log_grant))
    assert_equal(reply.log_grant.value().access_key_id, "example-key-id")
    var beat = Heartbeat.decode(
        '{"host_id":"mac-01","epoch":3,"phase":"serving","held":[],"results":[],"log_grant_state":{"stale":false,"stale":true}}'
    )
    assert_true(Bool(beat.log_grant_state))
    assert_true(beat.log_grant_state.value().stale)


def test_a_repeated_member_of_a_plain_struct_is_still_refused() raises:
    """A member repeated where Rust's derive reads it directly (the start's
    own `job_id`, a heartbeat's `epoch`) is still refused. Catches
    `last_wins` applied beyond the lenient members."""
    for text in [
        String(_START_HEAD) + ',"job_id":"job-2"}',
    ]:
        var refused = False
        try:
            _ = JobStartSpec.decode(text)
        except:
            refused = True
        assert_true(refused, text)
    var refused = False
    try:
        _ = Heartbeat.decode('{"host_id":"mac-01","epoch":3,"epoch":4,"phase":"serving","held":[],"results":[]}')
    except:
        refused = True
    assert_true(refused)


def main() raises:
    test_last_wins_keeps_the_last_of_a_repeated_member_at_every_depth()
    test_a_repeated_member_in_a_command_keeps_its_last_value()
    test_a_repeated_member_in_a_lenient_start_member_keeps_its_last_value()
    test_a_repeated_member_in_a_lenient_result_member_keeps_its_last_value()
    test_a_repeated_member_in_a_dispatched_start_keeps_its_last_value()
    test_a_repeated_member_in_a_log_grant_or_its_state_keeps_its_last_value()
    test_a_repeated_member_of_a_plain_struct_is_still_refused()
    print("test_last_wins: PASS")
