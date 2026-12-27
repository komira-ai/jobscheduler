# =============================================================================
# test_lines.mojo: the lines `js` prints of its own, in text and in JSON.
# =============================================================================

from std.testing import assert_equal

from js_cli import cancelling, drawn, ended, gap


def test_a_drawn_id_is_printed_as_js_group_id_or_as_an_id_object() raises:
    assert_equal(drawn("job", "ab12", False), "js: job id ab12\n")
    assert_equal(drawn("host", "ab12", False), "js: host id ab12\n")
    assert_equal(drawn("job", "ab12", True), '{"id":"ab12"}\n')


def test_an_ended_job_is_printed_as_job_id_outcome_or_as_an_object() raises:
    assert_equal(ended("j-1", "succeeded", False), "job j-1 succeeded\n")
    assert_equal(ended("j-1", "timed-out", True), '{"id":"j-1","outcome":"timed-out"}\n')


def test_a_gap_says_which_bytes_are_not_in_the_log_store() raises:
    assert_equal(
        gap("stdout", UInt64(0), UInt64(4), False),
        "js: stdout bytes 0 to 4 are not in the log store\n",
    )
    assert_equal(
        gap("stderr", UInt64(10), UInt64(5), False),
        "js: stderr bytes 10 to 15 are not in the log store\n",
    )


def test_a_gap_in_json_has_its_keys_in_sorted_order() raises:
    assert_equal(
        gap("stdout", UInt64(3), UInt64(4), True),
        '{"gap":{"length":4,"offset":3,"stream":"stdout"}}\n',
    )


def test_the_end_of_a_gap_stops_at_the_largest_number() raises:
    assert_equal(
        gap("stdout", UInt64.MAX - 1, UInt64(5), False),
        "js: stdout bytes 18446744073709551614 to 18446744073709551615 are not in the log store\n",
    )
    assert_equal(
        gap("stdout", UInt64.MAX - 1, UInt64(1), False),
        "js: stdout bytes 18446744073709551614 to 18446744073709551615 are not in the log store\n",
    )
    assert_equal(
        gap("stdout", UInt64(0), UInt64.MAX, False),
        "js: stdout bytes 0 to 18446744073709551615 are not in the log store\n",
    )


def test_cancelling_says_the_signal_and_the_job() raises:
    assert_equal(
        cancelling("j-9", "SIGINT", False),
        "js: SIGINT: cancelling job j-9 and waiting for it to end; another signal stops the wait\n",
    )
    assert_equal(
        cancelling("j-9", "SIGTERM", True),
        '{"cancelling":"j-9","signal":"SIGTERM"}\n',
    )


def test_a_value_with_a_quote_or_a_control_character_is_escaped_in_json() raises:
    assert_equal(drawn("job", 'a"b', True), '{"id":"a\\"b"}\n')
    assert_equal(ended("j\n1", "x", True), '{"id":"j\\n1","outcome":"x"}\n')


def main() raises:
    test_a_drawn_id_is_printed_as_js_group_id_or_as_an_id_object()
    test_an_ended_job_is_printed_as_job_id_outcome_or_as_an_object()
    test_a_gap_says_which_bytes_are_not_in_the_log_store()
    test_a_gap_in_json_has_its_keys_in_sorted_order()
    test_the_end_of_a_gap_stops_at_the_largest_number()
    test_cancelling_says_the_signal_and_the_job()
    test_a_value_with_a_quote_or_a_control_character_is_escaped_in_json()
