# How the server's answer to a hello or a heartbeat reads, ported from crates/js-agent/src/
# session/verdict.rs, refused_body.rs and the texts of session/note.rs, reason.rs and fatal.rs:
# which statuses and codes end the agent, which say the session is lost and which are retried;
# what of a refusal body is kept (each member held to the wire's rules, never repeated as it came);
# and the operator's lines, word for word.
#
# Catches: a retried refusal that only the operator can resolve (the agent would hammer the server
# for ever), a fatal answer for a refusal a deploy settles (a host would leave its pool for good), a
# session-mismatch read as a plain failure (the agent would never say hello again), a server's text
# printed as it came, and a line that differs from the Rust agent's.

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue

from js_agent_core.verdict import (
    Fatal,
    Note,
    Reason,
    Verdict,
    code_of,
    field_of,
    reason_of,
    supported_of,
    verdict,
)
from js_wire import ProtocolRange
from js_wire.codec import parse_document


def _body(text: String) raises -> Optional[JsonValue]:
    return parse_document(text)


def test_each_status_and_code_reads_as_rust_reads_it() raises:
    assert_true(verdict(200, "") == Verdict.Done)
    assert_true(verdict(409, "stale-epoch") == Verdict.Conflict)
    assert_true(verdict(409, "host-live") == Verdict.Conflict)
    assert_true(verdict(403, "session-mismatch") == Verdict.Conflict)
    assert_true(verdict(401, "anything") == Verdict.Fatal)
    assert_true(verdict(400, "unsupported-protocol") == Verdict.Fatal)
    var operator: List[String] = [
        "unknown-pool",
        "host-bound",
        "host-listed",
        "shape-not-accepted",
        "host-contract",
        "execution-mismatch",
        "certificate-host-mismatch",
    ]
    for code in operator:
        assert_true(verdict(403, code) == Verdict.Fatal, code)
        assert_true(verdict(400, code) == Verdict.Retry, code)
    var retried: List[Int] = [400, 403, 404, 408, 413, 422, 429, 500, 502, 503]
    for status in retried:
        assert_true(verdict(status, "pool-full") == Verdict.Retry, String(status))
    assert_true(verdict(400, "invalid-heartbeat") == Verdict.Retry)
    assert_false(Verdict.Done != Verdict.Done)


def test_the_code_of_a_refusal_is_kept_only_when_it_is_a_plain_code() raises:
    assert_equal(code_of(_body('{"error":"pool-full"}')), "pool-full")
    assert_equal(code_of(None), "unreadable")
    assert_equal(code_of(_body("[1]")), "unreadable")
    assert_equal(code_of(_body("{}")), "unreadable")
    assert_equal(code_of(_body('{"error":7}')), "unreadable")
    assert_equal(code_of(_body('{"error":"two words"}')), "unreadable")


def test_the_majors_the_capability_and_the_condition_are_held_to_the_wire() raises:
    var body = _body(
        '{"error":"unsupported-protocol","supported":{"min":2,"max":3},"field":"runtime","reason":"no-runtime"}'
    )
    var supported = supported_of(body, "unsupported-protocol")
    assert_true(Bool(supported))
    assert_equal(supported.value().min, UInt32(2))
    assert_equal(supported.value().max, UInt32(3))
    assert_equal(field_of(body, "host-contract").value(), "runtime")
    assert_equal(reason_of(body, "shape-not-accepted").value(), "no-runtime")
    var bad = _body('{"supported":{"min":3,"max":2},"field":"a b","reason":"c d"}')
    assert_false(Bool(supported_of(bad, "unsupported-protocol")))
    assert_false(Bool(field_of(bad, "host-contract")))
    assert_false(Bool(reason_of(bad, "shape-not-accepted")))
    assert_false(Bool(supported_of(_body('{"supported":"many"}'), "unsupported-protocol")))
    assert_false(Bool(supported_of(_body("{}"), "unsupported-protocol")))
    assert_false(Bool(supported_of(None, "unsupported-protocol")))
    assert_false(Bool(supported_of(body, "two words")), "a code that is not plain keeps nothing")
    assert_false(Bool(field_of(None, "host-contract")))


def test_the_fatal_line_is_the_rust_agents() raises:
    var full = Fatal(
        String("hello"),
        403,
        String("host-contract"),
        Optional[ProtocolRange](ProtocolRange(2, 3)),
        Optional[String]("runtime"),
        Optional[String]("no-runtime"),
    )
    assert_equal(
        String(full),
        "the server refused the hello with status 403 (host-contract, reason no-runtime; it speaks majors 2 to 3;"
        " the capability at fault is runtime); not retrying",
    )
    var bare = Fatal(String("heartbeat"), 401, String("unreadable"), None, None, None)
    assert_equal(String(bare), "the server refused the heartbeat with status 401 (unreadable); not retrying")
    assert_true(full == full.copy())
    assert_true(full != bare)


def test_the_notes_and_reasons_are_the_rust_agents() raises:
    assert_equal(String(Note.registered(9, 5000)), "registered, epoch 9, heartbeat every 5000ms")
    assert_equal(String(Note.lost(String("stale-epoch"))), "the server lost the session (stale-epoch)")
    assert_equal(
        String(Note.retrying(String("hello"), Reason.of_status(503, String("overloaded")))),
        "hello failed: status 503 (overloaded)",
    )
    assert_equal(
        String(Note.retrying(String("heartbeat"), Reason.unusable(String("invalid-reply")))),
        "heartbeat failed: unusable message (invalid-reply)",
    )
    assert_equal(
        String(Note.retrying(String("hello"), Reason.unreachable(String("cannot talk to x")))),
        "hello failed: cannot talk to x",
    )
    assert_equal(String(Note.ignored(2)), "ignoring 2 command(s): this agent runs no jobs")
    assert_equal(String(Note.busy()), "the job worker is busy: an answer was dropped and will be sent again")
    assert_equal(String(Note.draining(True)), "draining: the server was told")
    assert_equal(String(Note.draining(False)), "draining: the server could not be told")
    assert_true(Note.busy().is_busy())
    assert_true(Note.registered(1, 1).is_registered())
    assert_true(Note.busy() != Note.draining(True))
    assert_true(Reason.unreachable(String("x")).is_unreachable())
    assert_true(Reason.of_status(500, String("x")).is_status())
    assert_true(Reason.unusable(String("x")).is_unusable())
    assert_true(Reason.unusable(String("x")) != Reason.unusable(String("y")))


def main() raises:
    test_each_status_and_code_reads_as_rust_reads_it()
    test_the_code_of_a_refusal_is_kept_only_when_it_is_a_plain_code()
    test_the_majors_the_capability_and_the_condition_are_held_to_the_wire()
    test_the_fatal_line_is_the_rust_agents()
    test_the_notes_and_reasons_are_the_rust_agents()
    print("test_verdict: PASS")
