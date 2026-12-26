# =============================================================================
# test_failure.mojo: each kind of `Failure`: its exit status, its machine
# kind, its text, and the line `js` prints for it as text and as JSON.
# =============================================================================

from std.testing import assert_equal

from js_cli import (
    EXIT_CONTRACT,
    EXIT_JOB_CANCELLED,
    EXIT_JOB_FAILED,
    EXIT_JOB_LOST,
    EXIT_JOB_NOT_STARTED,
    EXIT_JOB_TIMED_OUT,
    EXIT_OK,
    EXIT_REFUSED,
    EXIT_SERVER,
    EXIT_UNCONFIRMED,
    EXIT_UNDETERMINED,
    EXIT_USAGE,
    SIGNAL_HANGUP,
    SIGNAL_INTERRUPT,
    SIGNAL_TERMINATE,
    Failure,
    failure_line,
    signal_name,
)


def test_the_exit_statuses_are_the_documented_numbers() raises:
    assert_equal(EXIT_OK, 0)
    assert_equal(EXIT_SERVER, 1)
    assert_equal(EXIT_USAGE, 2)
    assert_equal(EXIT_REFUSED, 3)
    assert_equal(EXIT_CONTRACT, 4)
    assert_equal(EXIT_UNCONFIRMED, 9)
    assert_equal(EXIT_JOB_FAILED, 10)
    assert_equal(EXIT_JOB_CANCELLED, 11)
    assert_equal(EXIT_JOB_TIMED_OUT, 12)
    assert_equal(EXIT_JOB_LOST, 13)
    assert_equal(EXIT_JOB_NOT_STARTED, 14)
    assert_equal(EXIT_UNDETERMINED, 15)


def test_a_usage_failure_is_exit_2_kind_usage_with_its_text() raises:
    var f = Failure.usage("--server: is required")
    assert_equal(f.exit_status(), 2)
    assert_equal(f.json_kind(), "usage")
    assert_equal(f.message(), "--server: is required")
    assert_equal(String(f), "--server: is required")


def test_a_flag_failure_names_the_flag_and_why() raises:
    var f = Failure.flag("--token-file", "is required")
    assert_equal(f.kind, Failure.USAGE)
    assert_equal(f.message(), "--token-file: is required")


def test_a_server_failure_is_exit_1_kind_server() raises:
    var f = Failure.server("cannot start the client")
    assert_equal(f.exit_status(), 1)
    assert_equal(f.json_kind(), "server")
    assert_equal(f.message(), "cannot start the client")


def test_a_refusal_is_exit_3_kind_refused_and_says_refused() raises:
    var f = Failure.refused("job not found (not-found)")
    assert_equal(f.exit_status(), 3)
    assert_equal(f.json_kind(), "refused")
    assert_equal(f.message(), "refused: job not found (not-found)")


def test_a_contract_failure_is_exit_4_kind_rejected_and_says_rejected() raises:
    var f = Failure.contract("spec.image is empty (invalid-argument)")
    assert_equal(f.exit_status(), 4)
    assert_equal(f.json_kind(), "rejected")
    assert_equal(f.message(), "rejected: spec.image is empty (invalid-argument)")


def test_a_request_not_sent_is_exit_1_kind_not_sent() raises:
    var f = Failure.not_sent("cannot reach https://h:1: refused")
    assert_equal(f.exit_status(), 1)
    assert_equal(f.json_kind(), "not-sent")
    assert_equal(f.message(), "cannot reach https://h:1: refused")


def test_a_lost_answer_is_exit_9_kind_unconfirmed() raises:
    var f = Failure.unanswered("no answer from https://h:1 within 30s after the request was sent")
    assert_equal(f.exit_status(), 9)
    assert_equal(f.json_kind(), "unconfirmed")
    assert_equal(f.message(), "no answer from https://h:1 within 30s after the request was sent")


def test_an_undetermined_end_is_exit_15_kind_undetermined() raises:
    var f = Failure.undetermined("cannot tell how job j-1 ended: x")
    assert_equal(f.exit_status(), 15)
    assert_equal(f.json_kind(), "undetermined")
    assert_equal(f.message(), "cannot tell how job j-1 ended: x")


def test_a_second_signal_is_exit_128_plus_its_number_kind_interrupted() raises:
    var interrupt = Failure.abandoned(SIGNAL_INTERRUPT, "j-1")
    assert_equal(interrupt.exit_status(), 130)
    assert_equal(interrupt.json_kind(), "interrupted")
    assert_equal(
        interrupt.message(),
        "SIGINT again: stopped waiting; job j-1 may still be running (js job cancel --job-id j-1)",
    )
    assert_equal(Failure.abandoned(SIGNAL_TERMINATE, "j-2").exit_status(), 143)
    assert_equal(Failure.abandoned(SIGNAL_HANGUP, "j-3").exit_status(), 129)
    assert_equal(
        Failure.abandoned(SIGNAL_TERMINATE, "j-2").message(),
        "SIGTERM again: stopped waiting; job j-2 may still be running (js job cancel --job-id j-2)",
    )
    assert_equal(
        Failure.abandoned(SIGNAL_HANGUP, "j-3").message(),
        "SIGHUP again: stopped waiting; job j-3 may still be running (js job cancel --job-id j-3)",
    )


def test_a_signal_is_named_by_its_number() raises:
    assert_equal(signal_name(1), "SIGHUP")
    assert_equal(signal_name(2), "SIGINT")
    assert_equal(signal_name(15), "SIGTERM")
    assert_equal(signal_name(9), "SIG9")


def test_a_failure_line_in_text_starts_with_js_and_ends_with_a_line_end() raises:
    assert_equal(failure_line(Failure.usage("--server: is required"), False), "js: --server: is required\n")
    assert_equal(
        failure_line(Failure.refused("no such job (not-found)"), False),
        "js: refused: no such job (not-found)\n",
    )


def test_a_failure_line_in_json_is_the_object_error_then_message() raises:
    assert_equal(
        failure_line(Failure.usage("--server: is required"), True),
        '{"error":"usage","message":"--server: is required"}\n',
    )
    assert_equal(
        failure_line(Failure.contract("bad"), True),
        '{"error":"rejected","message":"rejected: bad"}\n',
    )
    assert_equal(
        failure_line(Failure.not_sent("a\"b\\c\nd"), True),
        '{"error":"not-sent","message":"a\\"b\\\\c\\nd"}\n',
    )


def test_a_failure_of_a_message_with_a_control_character_escapes_it_in_json() raises:
    assert_equal(
        failure_line(Failure.server("x" + chr(1) + "y"), True),
        '{"error":"server","message":"x\\u0001y"}\n',
    )


def main() raises:
    test_the_exit_statuses_are_the_documented_numbers()
    test_a_usage_failure_is_exit_2_kind_usage_with_its_text()
    test_a_flag_failure_names_the_flag_and_why()
    test_a_server_failure_is_exit_1_kind_server()
    test_a_refusal_is_exit_3_kind_refused_and_says_refused()
    test_a_contract_failure_is_exit_4_kind_rejected_and_says_rejected()
    test_a_request_not_sent_is_exit_1_kind_not_sent()
    test_a_lost_answer_is_exit_9_kind_unconfirmed()
    test_an_undetermined_end_is_exit_15_kind_undetermined()
    test_a_second_signal_is_exit_128_plus_its_number_kind_interrupted()
    test_a_signal_is_named_by_its_number()
    test_a_failure_line_in_text_starts_with_js_and_ends_with_a_line_end()
    test_a_failure_line_in_json_is_the_object_error_then_message()
    test_a_failure_of_a_message_with_a_control_character_escapes_it_in_json()
