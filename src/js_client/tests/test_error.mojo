# =============================================================================
# test_error.mojo: how a failed call is classified, as a pure function of the
# server's base, the secret, whether the request was written, and the status
# or the text komira's gRPC client raised. The port of the unit tests of
# `jobs/error.rs` of the Rust crate js-client, with the classification of
# komira's error texts.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_client import (
    CODE_ABORTED,
    CODE_ALREADY_EXISTS,
    CODE_CANCELLED,
    CODE_DATA_LOSS,
    CODE_DEADLINE_EXCEEDED,
    CODE_FAILED_PRECONDITION,
    CODE_INTERNAL,
    CODE_INVALID_ARGUMENT,
    CODE_NOT_FOUND,
    CODE_OK,
    CODE_OUT_OF_RANGE,
    CODE_PERMISSION_DENIED,
    CODE_RESOURCE_EXHAUSTED,
    CODE_UNAUTHENTICATED,
    CODE_UNAVAILABLE,
    CODE_UNIMPLEMENTED,
    CODE_UNKNOWN,
    JobError,
    classify,
    classify_failure,
    clean,
    code_name,
    timed_out,
)

comptime _BASE = "https://jobs.example"


def _kind_text(error: JobError) -> String:
    """The kind of `error` and its parts, as one line."""
    if error.kind == JobError.FLAG:
        return "Flag(" + error.flag + ", " + error.text + ")"
    if error.kind == JobError.UNREACHED:
        return "Unreached(" + error.text + ")"
    if error.kind == JobError.TOKEN:
        return "Token(" + code_name(error.code) + ")"
    if error.kind == JobError.REJECTED:
        return "Rejected(" + code_name(error.code) + ", " + error.text + ")"
    return "MayHaveActed(" + error.text + ")"


def test_every_status_code_has_its_kebab_case_name() raises:
    """The seventeen gRPC codes are named as the Rust client names tonic's
    `Code`: kebab case of the variant; a number that is no code reads
    `unknown`."""
    var names: List[String] = [
        "ok",
        "cancelled",
        "unknown",
        "invalid-argument",
        "deadline-exceeded",
        "not-found",
        "already-exists",
        "permission-denied",
        "resource-exhausted",
        "failed-precondition",
        "aborted",
        "out-of-range",
        "unimplemented",
        "internal",
        "unavailable",
        "data-loss",
        "unauthenticated",
    ]
    for code in range(len(names)):
        assert_equal(code_name(code), names[code])
    assert_equal(code_name(CODE_OK), "ok")
    assert_equal(code_name(CODE_ABORTED), "aborted")
    assert_equal(code_name(CODE_OUT_OF_RANGE), "out-of-range")
    assert_equal(code_name(CODE_UNIMPLEMENTED), "unimplemented")
    assert_equal(code_name(17), "unknown")
    assert_equal(code_name(-1), "unknown")


def test_statuses_classify_by_the_write_and_the_code() raises:
    """A token refusal is a token refusal before or after the write, anything
    else before the write is unreached, the codes of a lost answer after it
    may have acted, and every other code after it is a refusal with the
    message as its reason (control characters dropped)."""
    var base = String(_BASE)
    assert_equal(
        _kind_text(classify(base, "tok-1", False, CODE_UNAUTHENTICATED, "why" + chr(7))),
        "Token(unauthenticated)",
    )
    assert_equal(
        _kind_text(classify(base, "tok-1", True, CODE_PERMISSION_DENIED, "why" + chr(7))),
        "Token(permission-denied)",
    )
    assert_equal(
        _kind_text(classify(base, "tok-1", False, CODE_NOT_FOUND, "why" + chr(7))),
        "Unreached(cannot reach https://jobs.example: why)",
    )
    var lost: List[Int] = [
        CODE_UNKNOWN,
        CODE_INTERNAL,
        CODE_UNAVAILABLE,
        CODE_DEADLINE_EXCEEDED,
        CODE_CANCELLED,
        CODE_DATA_LOSS,
    ]
    for i in range(len(lost)):
        assert_equal(
            _kind_text(classify(base, "tok-1", True, lost[i], "why" + chr(7))),
            "MayHaveActed(no answer from https://jobs.example after the request was sent: why)",
            code_name(lost[i]),
        )
    var definite: List[Int] = [
        CODE_INVALID_ARGUMENT,
        CODE_NOT_FOUND,
        CODE_FAILED_PRECONDITION,
        CODE_ALREADY_EXISTS,
        CODE_RESOURCE_EXHAUSTED,
        CODE_OUT_OF_RANGE,
        CODE_UNIMPLEMENTED,
        CODE_ABORTED,
    ]
    for i in range(len(definite)):
        assert_equal(
            _kind_text(classify(base, "tok-1", True, definite[i], "why")),
            "Rejected(" + code_name(definite[i]) + ", why)",
        )


def test_a_token_the_server_repeats_is_replaced() raises:
    """The token, when a server repeats it in a message, is `<token>` in every
    kind of error, by the whole text."""
    assert_equal(
        classify("https://j.example", "tok-1", True, CODE_NOT_FOUND, "no job for tok-1").message(),
        "no job for <token> (not-found)",
    )
    assert_equal(
        classify("https://j.example", "tok-1", True, CODE_INTERNAL, "lost tok-1").message(),
        "no answer from https://j.example after the request was sent: lost <token>",
    )
    assert_equal(
        classify("https://j.example", "tok-1", False, CODE_UNAVAILABLE, "tok-1?").message(),
        "cannot reach https://j.example: <token>?",
    )
    assert_equal(
        classify("https://j.example", "tok-1", True, CODE_UNAUTHENTICATED, "tok-1").message(),
        "the server refused the token (unauthenticated)",
    )


def test_clean_drops_control_characters_and_hides_the_secret() raises:
    """C0 controls, DEL and the C1 controls are dropped, text around them is
    kept, a non-ASCII letter is kept, the secret is replaced wherever it
    occurs, and an empty secret replaces nothing."""
    var e_acute = chr(0xE9)
    assert_equal(clean("a" + chr(27) + "b" + chr(0x7F) + "c" + chr(9) + "d" + chr(10) + "e", ""), "abcde")
    assert_equal(
        clean("caf" + e_acute + " " + chr(0x85) + "x" + chr(0x9F), ""),
        "caf" + e_acute + " x",
    )
    assert_equal(clean("a" + chr(0xA0) + chr(0xC3), ""), "a" + chr(0xA0) + chr(0xC3))
    assert_equal(clean("tok tok-1 tok-1", "tok-1"), "tok <token> <token>")
    assert_equal(clean("to" + chr(0) + "k-1", "tok-1"), "<token>")
    assert_equal(clean("plain", ""), "plain")
    assert_equal(clean("", "tok-1"), "")


def test_a_call_that_ran_out_of_time_is_unreached_before_the_write_and_may_have_acted_after() raises:
    """The limit's whole seconds are in the text, in both kinds."""
    assert_equal(
        timed_out("https://j.example", True, 30).message(),
        "no answer from https://j.example within 30s after the request was sent",
    )
    assert_true(timed_out("https://j.example", True, 30).may_have_acted())
    assert_equal(
        _kind_text(timed_out("https://j.example", False, 30)),
        "Unreached(cannot reach https://j.example within 30s)",
    )
    assert_false(timed_out("https://j.example", False, 30).may_have_acted())


def test_every_error_prints_its_text_and_says_whether_it_may_have_acted() raises:
    """The flag, the unreached server, the refused token, a refusal and a lost
    answer print as Rust prints them, and only the last may have acted; a lost
    answer and an unreached server are worth another try, no other."""
    var errors = List[JobError]()
    errors.append(JobError.flag_error("--server", "is wrong"))
    errors.append(JobError.unreached("down"))
    errors.append(JobError.flag_error("--token-file", "bad"))
    errors.append(JobError.token(CODE_UNAUTHENTICATED))
    errors.append(JobError.rejected(CODE_NOT_FOUND, "no job j-1"))
    errors.append(JobError.may_have_acted_error("lost"))
    var texts: List[String] = [
        "--server: is wrong",
        "down",
        "--token-file: bad",
        "the server refused the token (unauthenticated)",
        "no job j-1 (not-found)",
        "lost",
    ]
    var acted: List[Bool] = [False, False, False, False, False, True]
    var again: List[Bool] = [False, True, False, False, False, True]
    for i in range(len(errors)):
        assert_equal(errors[i].message(), texts[i])
        assert_equal(String(errors[i]), texts[i])
        assert_equal(errors[i].may_have_acted(), acted[i], texts[i])
        assert_equal(errors[i].again(), again[i], texts[i])


def test_komira_status_texts_are_statuses_after_the_write() raises:
    """A `[grpc:N] message` text is the status N with the message, written;
    the token is hidden in it; a code beyond the seventeen reads unknown; an
    anchor with no digits or no closing bracket is no status."""
    assert_equal(
        _kind_text(classify_failure(_BASE, "tok-1", 30, "[grpc:5] no job j-1")),
        "Rejected(not-found, no job j-1)",
    )
    assert_equal(
        _kind_text(classify_failure(_BASE, "tok-1", 30, "[grpc:5] no job tok-1")),
        "Rejected(not-found, no job <token>)",
    )
    assert_equal(
        _kind_text(classify_failure(_BASE, "tok-1", 30, "[grpc:16] bad")),
        "Token(unauthenticated)",
    )
    assert_equal(
        _kind_text(classify_failure(_BASE, "tok-1", 30, "[grpc:7] bad")),
        "Token(permission-denied)",
    )
    assert_equal(
        _kind_text(classify_failure(_BASE, "tok-1", 30, "[grpc:14] transport down")),
        "MayHaveActed(no answer from https://jobs.example after the request was sent: transport down)",
    )
    assert_equal(
        _kind_text(classify_failure(_BASE, "tok-1", 30, "[grpc:5]")),
        "Rejected(not-found, )",
    )
    assert_equal(
        _kind_text(classify_failure(_BASE, "tok-1", 30, "[grpc:99999999999999999999] odd")),
        "MayHaveActed(no answer from https://jobs.example after the request was sent: odd)",
    )
    assert_equal(
        _kind_text(classify_failure(_BASE, "tok-1", 30, "[grpc:] odd")),
        "MayHaveActed(no answer from https://jobs.example after the request was sent: [grpc:] odd)",
    )
    assert_equal(
        _kind_text(classify_failure(_BASE, "tok-1", 30, "[grpc:5 odd")),
        "MayHaveActed(no answer from https://jobs.example after the request was sent: [grpc:5 odd)",
    )
    assert_equal(
        _kind_text(classify_failure(_BASE, "tok-1", 30, "[grp")),
        "MayHaveActed(no answer from https://jobs.example after the request was sent: [grp)",
    )


def test_a_dial_or_tls_failure_is_unreached() raises:
    """A failure before the request is written (a refused connection, a TLS
    handshake, a trust file, a URL the client refuses, a name that does not
    resolve) is unreached with the text and the base, whatever its status."""
    var texts: List[String] = [
        "TcpStream.connect: connect failed (errno=111)",
        "TlsConnector.connect: handshake failed (s2n_errno=1)",
        "ClientTlsConnector: refusing to dial with no server name",
        "dns: malformed IP literal 'x'",
        "TlsTrust: /x cannot be read: gone",
        "HttpError[URL_INVALID]: empty host",
    ]
    for i in range(len(texts)):
        var error = classify_failure(_BASE, "tok-1", 30, texts[i])
        assert_equal(error.message(), "cannot reach https://jobs.example: " + texts[i])
        assert_false(error.may_have_acted(), texts[i])
        assert_true(error.again(), texts[i])


def test_a_timeout_after_the_dial_names_the_limit() raises:
    """An h2 drive that ran out of time is a lost answer that names the
    limit's seconds."""
    var error = classify_failure(
        _BASE, "tok-1", 20, "HttpError[TIMEOUT]: h2 driver wall-clock deadline exceeded (no progress)"
    )
    assert_equal(
        error.message(),
        "no answer from https://jobs.example within 20s after the request was sent",
    )
    assert_true(error.may_have_acted())


def test_any_other_text_is_a_lost_answer_with_the_token_hidden() raises:
    """A transport break after the dial, or a text no pattern names, may have
    acted; control characters and the token are removed from it."""
    var error = classify_failure(
        _BASE, "tok-1", 30, "HttpError[IO_ERROR]: h2 driver write returned EOF tok-1" + chr(7)
    )
    assert_equal(
        error.message(),
        "no answer from https://jobs.example after the request was sent: HttpError[IO_ERROR]: h2 driver write returned EOF <token>",
    )
    assert_true(error.may_have_acted())
    var other = classify_failure(_BASE, "tok-1", 30, "something else")
    assert_equal(
        other.message(),
        "no answer from https://jobs.example after the request was sent: something else",
    )


def main() raises:
    test_every_status_code_has_its_kebab_case_name()
    test_statuses_classify_by_the_write_and_the_code()
    test_a_token_the_server_repeats_is_replaced()
    test_clean_drops_control_characters_and_hides_the_secret()
    test_a_call_that_ran_out_of_time_is_unreached_before_the_write_and_may_have_acted_after()
    test_every_error_prints_its_text_and_says_whether_it_may_have_acted()
    test_komira_status_texts_are_statuses_after_the_write()
    test_a_dial_or_tls_failure_is_unreached()
    test_a_timeout_after_the_dial_names_the_limit()
    test_any_other_text_is_a_lost_answer_with_the_token_hidden()
    print("test_error: PASS")
