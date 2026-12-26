# =============================================================================
# test_dispatch.mojo: the dispatch poll, its acknowledgements and its reply:
# the wire forms, the defaults, what each validate refuses, and the shared
# fixtures.
#
# The port of crates/js-agent-wire/src/dispatch_tests.rs and of the dispatch
# parts of crates/js-agent-wire/tests/golden.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.codec import DecodeError
from js_wire.dispatch import (
    DISPATCH_CAPABILITY,
    DISPATCH_PATH,
    DispatchAck,
    DispatchKind,
    DispatchPoll,
    DispatchReply,
    Dispatched,
)
from js_wire.error import Rule, ValidationError
from js_wire.hello import Welcome
from js_wire.limits import MAX_COMMANDS
from js_wire.refusal import IMAGE_DIGEST_REQUIRED, INVALID_DISPATCH, INVALID_REPLY
from js_wire.start import JobStartSpec

comptime DIGEST = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

comptime POLL_FIXTURE = '{"host_id":"mac-01","epoch":9,"session":"session-0001","acks":[{"kind":"start","allocation_id":"0123456789abcdef0123456789abcdef"},{"kind":"stop","allocation_id":"fedcba9876543210fedcba9876543210"}]}'
comptime POLL_MINIMAL_FIXTURE = '{"host_id":"mac-01","epoch":1,"session":""}'
comptime REPLY_FIXTURE = '{"messages":[{"kind":"start","job_id":"job-3","allocation_id":"00112233445566778899aabbccddeeff","start":{"job_id":"job-3","allocation_id":"00112233445566778899aabbccddeeff","command":["/bin/sh","-c","true"],"booked":{"cpu_millis":1000,"memory_bytes":1073741824},"wall_ms":30000,"fuse_device":true,"layers":[{"type":"host_path","path":"/opt/layers/root"}]}},{"kind":"stop","job_id":"job-1","allocation_id":"0123456789abcdef0123456789abcdef"}]}'
comptime REPLY_MINIMAL_FIXTURE = '{"messages":[]}'


def _start_json(job: String, allocation: String, image: String = "ubuntu:24.04@" + DIGEST, wall: String = "60000", extra: String = "") -> String:
    return (
        '{"job_id":"'
        + job
        + '","allocation_id":"'
        + allocation
        + '","image":"'
        + image
        + '","command":["make"],"booked":{"cpu_millis":1000,"memory_bytes":1073741824},"wall_ms":'
        + wall
        + extra
        + "}"
    )


def _spec(job: String, allocation: String) raises -> JobStartSpec:
    return JobStartSpec.decode(_start_json(job, allocation))


def _poll(var acks: List[DispatchAck] = List[DispatchAck]()) -> DispatchPoll:
    return DispatchPoll("host-1", 3, "s3cret", acks^)


def _ack(kind: DispatchKind, allocation: String) -> DispatchAck:
    return DispatchAck(kind, allocation)


def _acks(first: DispatchAck, second: DispatchAck) -> List[DispatchAck]:
    var out = List[DispatchAck]()
    out.append(first.copy())
    out.append(second.copy())
    return out^


def _reply_of(var one: Dispatched, count: Int) -> DispatchReply:
    var messages = List[Dispatched]()
    for _ in range(count):
        messages.append(one.copy())
    return DispatchReply(messages^)


def _expect_poll(
    poll: DispatchPoll, field: String, rule: Rule, code: StaticString
) raises:
    try:
        poll.validate()
    except e:
        assert_equal(e.field, field)
        assert_true(e.rule == rule)
        assert_equal(e.code, code)
        return
    raise Error("the poll was accepted")


def _expect_message(
    message: Dispatched, field: String, rule: Rule, code: StaticString = INVALID_REPLY
) raises:
    try:
        message.validate()
    except e:
        assert_equal(e.field, field)
        assert_true(e.rule == rule)
        assert_equal(e.code, code)
        return
    raise Error("the message was accepted")


def _declined(text: String) -> Bool:
    try:
        _ = DispatchReply.decode(text)
    except _e:
        return True
    return False


def test_constants() raises:
    """The capability name and the poll route are the wire's spellings."""
    assert_equal(DISPATCH_CAPABILITY, "dispatch-poll")
    assert_equal(DISPATCH_PATH, "/v1/agent/dispatch")


def test_a_poll_reads_back_as_written_and_hides_its_session() raises:
    """A poll writes its fields in order, reads back as written, leaves an
    empty ack list out, and its debug text prints the session as `..`."""
    var sent = _poll(_acks(_ack(DispatchKind.Start, "a1"), _ack(DispatchKind.Stop, "a1")))
    var text = sent.encode()
    assert_equal(
        text,
        '{"host_id":"host-1","epoch":3,"session":"s3cret","acks":[{"kind":"start","allocation_id":"a1"},{"kind":"stop","allocation_id":"a1"}]}',
    )
    var back = DispatchPoll.decode(text)
    assert_equal(back.encode(), text)
    assert_equal(back.host_id, "host-1")
    assert_equal(back.epoch, 3)
    assert_equal(back.session, "s3cret")
    assert_true(back.acks[0] == _ack(DispatchKind.Start, "a1"))
    assert_true(back.acks[1] != _ack(DispatchKind.Start, "a1"))
    assert_equal(_poll().encode(), '{"host_id":"host-1","epoch":3,"session":"s3cret"}')
    assert_equal(
        String(sent),
        'DispatchPoll { host_id: "host-1", epoch: 3, session: "..", acks: [DispatchAck { kind: Start, allocation_id: "a1" }, DispatchAck { kind: Stop, allocation_id: "a1" }] }',
    )
    assert_equal(
        String(_poll()),
        'DispatchPoll { host_id: "host-1", epoch: 3, session: "..", acks: [] }',
    )


def test_debug_text_escapes() raises:
    """The debug text of an id escapes quotes, backslashes and control
    characters as Rust's `{:?}` does."""
    var ack = _ack(DispatchKind.Unknown, 'a"\\\n\r\t\x01\x1f\x7f')
    assert_equal(
        String(ack),
        'DispatchAck { kind: Unknown, allocation_id: "a\\"\\\\\\n\\r\\t\\u{1}\\u{1f}\\u{7f}" }',
    )


def test_a_poll_without_a_session_or_with_an_unknown_kind_still_decodes() raises:
    """A poll with no session reads an empty one, and an ack of an unknown kind
    reads as `Unknown` instead of failing the poll."""
    var read = DispatchPoll.decode('{"host_id":"host-1","epoch":1,"acks":[{"kind":"pause","allocation_id":"a"}]}')
    assert_equal(read.session, "")
    assert_equal(len(read.acks), 1)
    assert_true(read.acks[0] == _ack(DispatchKind.Unknown, "a"))
    assert_equal(read.acks[0].kind.name(), "unknown")
    assert_equal(read.encode(), '{"host_id":"host-1","epoch":1,"session":"","acks":[{"kind":"unknown","allocation_id":"a"}]}')


def test_a_poll_is_validated_field_by_field() raises:
    """A poll with no acks, or with no session, is accepted; a bad host id,
    session, ack id, an unknown kind, a repeated ack and an over-long list are
    each refused under their field, rule and code."""
    _poll().validate()
    var unsessioned = _poll()
    unsessioned.session = String()
    unsessioned.validate()
    var bad_host = _poll()
    bad_host.host_id = "Host_1"
    _expect_poll(bad_host, "host_id", Rule.BadChars, INVALID_DISPATCH)
    var bad_session = _poll()
    bad_session.session = "-x"
    _expect_poll(bad_session, "session", Rule.BadChars, INVALID_DISPATCH)
    var unknown = List[DispatchAck]()
    unknown.append(_ack(DispatchKind.Unknown, "a1"))
    _expect_poll(_poll(unknown^), "acks.kind", Rule.Inconsistent, INVALID_DISPATCH)
    var bad_id = List[DispatchAck]()
    bad_id.append(_ack(DispatchKind.Start, "a/1"))
    _expect_poll(_poll(bad_id^), "acks.allocation_id", Rule.BadChars, INVALID_DISPATCH)
    _expect_poll(
        _poll(_acks(_ack(DispatchKind.Stop, "a1"), _ack(DispatchKind.Stop, "a1"))),
        "acks",
        Rule.Duplicate,
        INVALID_DISPATCH,
    )
    # The same allocation under another kind is not a repeat.
    _poll(_acks(_ack(DispatchKind.Start, "a1"), _ack(DispatchKind.Stop, "a1"))).validate()
    var many = List[DispatchAck]()
    for n in range(MAX_COMMANDS + 1):
        many.append(_ack(DispatchKind.Start, "a" + String(n)))
    _expect_poll(_poll(many^), "acks", Rule.TooMany, INVALID_DISPATCH)
    var most = List[DispatchAck]()
    for n in range(MAX_COMMANDS):
        most.append(_ack(DispatchKind.Start, "a" + String(n)))
    _poll(most^).validate()


def test_a_poll_refuses_a_wrong_shape() raises:
    """A poll that is not an object, lacks a required member, or holds a
    member of the wrong type, or an ack of a non-text kind, does not decode."""
    var bad = List[String]()
    bad.append("[]")
    bad.append('{"epoch":1}')
    bad.append('{"host_id":"h"}')
    bad.append('{"host_id":"h","epoch":1,"acks":[1]}')
    bad.append('{"host_id":"h","epoch":1,"acks":[{"kind":3,"allocation_id":"a"}]}')
    bad.append('{"host_id":"h","epoch":1,"acks":[{"kind":"start"}]}')
    bad.append('{"host_id":"h","epoch":1,"acks":null}')
    for text in bad:
        var failed = False
        try:
            _ = DispatchPoll.decode(text)
        except _e:
            failed = True
        assert_true(failed)


def test_a_start_and_a_stop_read_back_and_name_their_acks() raises:
    """A start and a stop write their ids, a stop writes no start, both read
    back, and each names the acknowledgement of its kind and allocation."""
    var start = Dispatched.start_of(_spec("job-1", "a1"))
    var stop = Dispatched.stop("job-2", "a2")
    var messages = List[Dispatched]()
    messages.append(start.copy())
    messages.append(stop.copy())
    var reply = DispatchReply(messages^)
    var text = reply.encode()
    assert_equal(
        text,
        '{"messages":[{"kind":"start","job_id":"job-1","allocation_id":"a1","start":'
        + _spec("job-1", "a1").encode()
        + '},{"kind":"stop","job_id":"job-2","allocation_id":"a2"}]}',
    )
    var back = DispatchReply.decode(text)
    assert_equal(back.encode(), text)
    assert_true(back.messages[0].start)
    assert_equal(back.messages[0].start.value().allocation_id, "a1")
    assert_true(not back.messages[1].start)
    assert_true(start.ack() == _ack(DispatchKind.Start, "a1"))
    assert_true(stop.ack() == _ack(DispatchKind.Stop, "a2"))
    assert_equal(DispatchReply.decode("{}").encode(), '{"messages":[]}')
    assert_equal(DispatchReply().encode(), '{"messages":[]}')


def test_a_message_this_version_cannot_read_costs_only_itself() raises:
    """A start with an isolation this version does not know reads as absent, an
    unknown kind reads as `Unknown`, the messages beside them still read, and
    the odd ones fail their own validate only."""
    var odd = _start_json("job-1", "a1", extra=',"isolation":"vm-of-the-future"')
    var reply = DispatchReply.decode(
        '{"messages":[{"kind":"start","job_id":"job-1","allocation_id":"a1","start":'
        + odd
        + '},{"kind":"wake","job_id":"job-3","allocation_id":"a3"},{"kind":"stop","job_id":"job-2","allocation_id":"a2"}]}'
    )
    reply.validate()
    assert_true(not reply.messages[0].start)
    _expect_message(reply.messages[0], "start", Rule.Inconsistent)
    assert_true(reply.messages[1].kind == DispatchKind.Unknown)
    _expect_message(reply.messages[1], "kind", Rule.Inconsistent)
    reply.messages[2].validate()


def test_a_start_that_is_null_or_not_an_object_reads_as_absent() raises:
    """A `start` that is `null`, a number or an object without the required
    members reads as absent, so the message fails only its own validate."""
    for raw in ["null", "5", '{"job_id":"x"}']:
        var reply = DispatchReply.decode(
            '{"messages":[{"kind":"start","job_id":"j","allocation_id":"a","start":' + String(raw) + "}]}"
        )
        assert_true(not reply.messages[0].start)
        _expect_message(reply.messages[0], "start", Rule.Inconsistent)


def test_a_message_is_validated_before_the_agent_acts_on_it() raises:
    """A good start passes; bad ids, a start naming another job or allocation,
    an unpinned or invalid start, and a stop that carries a start are each
    refused under their field, rule and code."""
    Dispatched.start_of(_spec("job-1", "a1")).validate()
    Dispatched.stop("job-1", "a1").validate()
    _expect_message(Dispatched.stop("job/1", "a1"), "job_id", Rule.BadChars)
    _expect_message(Dispatched.stop("job-1", "a 1"), "allocation_id", Rule.BadChars)
    for pair in [("job-2", "a1"), ("job-1", "a2")]:
        var other = Dispatched.start_of(_spec("job-1", "a1"))
        other.job_id = String(pair[0])
        other.allocation_id = String(pair[1])
        _expect_message(other, "start", Rule.Inconsistent)
    var unpinned = Dispatched.start_of(JobStartSpec.decode(_start_json("job-1", "a1", image="ubuntu:24.04")))
    _expect_message(unpinned, "image", Rule.NotPinned, IMAGE_DIGEST_REQUIRED)
    var invalid = Dispatched.start_of(JobStartSpec.decode(_start_json("job-1", "a1", wall="0")))
    var refused = False
    try:
        invalid.validate()
    except e:
        refused = True
        assert_true(e.code != INVALID_REPLY)
    assert_true(refused)
    var stop_with_start = Dispatched.start_of(_spec("job-1", "a1"))
    stop_with_start.kind = DispatchKind.Stop
    _expect_message(stop_with_start, "start", Rule.Inconsistent)
    var start_without = Dispatched(DispatchKind.Start, "job-1", "a1")
    _expect_message(start_without, "start", Rule.Inconsistent)


def test_a_message_prints_without_its_start() raises:
    """A message's debug text names its kind, ids and whether it holds a start,
    and never prints the start's contents."""
    assert_equal(
        String(Dispatched.stop("j", "a")),
        'Dispatched { kind: Stop, job_id: "j", allocation_id: "a", start: None }',
    )
    assert_equal(
        String(Dispatched.start_of(_spec("j", "a"))),
        'Dispatched { kind: Start, job_id: "j", allocation_id: "a", start: Some(..) }',
    )


def test_a_reply_holds_at_most_the_command_cap() raises:
    """A reply of exactly the cap of messages is accepted, one more is refused
    as too many under `messages`."""
    _reply_of(Dispatched.stop("job-1", "a1"), MAX_COMMANDS).validate()
    try:
        _reply_of(Dispatched.stop("job-1", "a1"), MAX_COMMANDS + 1).validate()
    except e:
        assert_equal(e.field, "messages")
        assert_true(e.rule == Rule.TooMany)
        assert_equal(e.code, INVALID_REPLY)
        return
    raise Error("the reply was accepted")


def test_a_reply_refuses_a_wrong_shape() raises:
    """A reply that is not an object, whose messages are not an array, or whose
    message lacks a member or is of a non-text kind does not decode."""
    assert_true(_declined("[]"))
    assert_true(_declined('{"messages":null}'))
    assert_true(_declined('{"messages":{}}'))
    assert_true(_declined('{"messages":[1]}'))
    assert_true(_declined('{"messages":[{"kind":"stop","allocation_id":"a"}]}'))
    assert_true(_declined('{"messages":[{"kind":"stop","job_id":"j"}]}'))
    assert_true(_declined('{"messages":[{"kind":7,"job_id":"j","allocation_id":"a"}]}'))
    assert_true(_declined('{"messages":[{"job_id":"j","allocation_id":"a"}]}'))


def test_a_welcome_says_dispatch_poll_only_when_true() raises:
    """A welcome without `dispatch_poll` reads as false and writes none back;
    one that says true writes and reads it, and its debug text shows it."""
    var old = '{"protocol":1,"epoch":2,"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"p","session":"s"}'
    var welcome = Welcome.decode(old)
    assert_false(welcome.dispatch_poll)
    assert_equal(welcome.encode(), old)
    var polls = welcome.copy()
    polls.dispatch_poll = True
    var text = polls.encode()
    assert_true('"dispatch_poll":true' in text)
    assert_true(Welcome.decode(text) == polls)
    assert_true("dispatch_poll: true" in String(polls))


def test_shared_fixtures() raises:
    """The four shared fixtures of the dispatch messages decode, pass their
    validate (each message of a reply too) and encode to their own text."""
    var poll = DispatchPoll.decode(POLL_FIXTURE)
    poll.validate()
    assert_equal(poll.encode(), POLL_FIXTURE)
    var minimal = DispatchPoll.decode(POLL_MINIMAL_FIXTURE)
    minimal.validate()
    assert_equal(minimal.encode(), POLL_MINIMAL_FIXTURE)
    var reply = DispatchReply.decode(REPLY_FIXTURE)
    reply.validate()
    for message in reply.messages:
        message.validate()
    assert_equal(reply.encode(), REPLY_FIXTURE)
    var empty = DispatchReply.decode(REPLY_MINIMAL_FIXTURE)
    empty.validate()
    assert_equal(empty.encode(), REPLY_MINIMAL_FIXTURE)


def main() raises:
    test_constants()
    test_a_poll_reads_back_as_written_and_hides_its_session()
    test_debug_text_escapes()
    test_a_poll_without_a_session_or_with_an_unknown_kind_still_decodes()
    test_a_poll_is_validated_field_by_field()
    test_a_poll_refuses_a_wrong_shape()
    test_a_start_and_a_stop_read_back_and_name_their_acks()
    test_a_message_this_version_cannot_read_costs_only_itself()
    test_a_start_that_is_null_or_not_an_object_reads_as_absent()
    test_a_message_is_validated_before_the_agent_acts_on_it()
    test_a_message_prints_without_its_start()
    test_a_reply_holds_at_most_the_command_cap()
    test_a_reply_refuses_a_wrong_shape()
    test_a_welcome_says_dispatch_poll_only_when_true()
    test_shared_fixtures()
    print("test_dispatch: PASS")
