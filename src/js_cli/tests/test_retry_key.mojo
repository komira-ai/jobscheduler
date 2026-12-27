# =============================================================================
# test_retry_key.mojo: the id of a retry key: `draw_id` (32 lower-case hex of
# 16 random bytes, a failing source), `text_at` (the id inside a whole
# request, by either name of a field), `resolve_retry_key` (given, in the
# request, drawn, empty refused) and `unanswered` (what a lost answer says).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true
from json import JsonValue, parse_json_value

from js_cli import Failure, RandomSource, RetryKey, SystemRandom, draw_id, resolve_retry_key, text_at, unanswered
from js_job_surface import Command, Flag, Idempotency, Kind


struct FixedRandom(RandomSource):
    """A source that fills with `0x00, 0x01, ...` plus an offset, and counts
    its draws."""

    var offset: Int
    var draws: Int

    def __init__(out self, offset: Int):
        self.offset = offset
        self.draws = 0

    def fill(mut self, mut bytes: List[UInt8]) raises:
        self.draws += 1
        for k in range(len(bytes)):
            bytes[k] = UInt8(k + self.offset)


struct BrokenRandom(RandomSource):
    """A source that cannot draw."""

    def __init__(out self):
        pass

    def fill(mut self, mut bytes: List[UInt8]) raises:
        raise Error("unsupported")


def _flag(name: String, field: List[String]) -> Flag:
    return Flag(name.copy(), field.copy(), Kind.scalar(Kind.TEXT), False, False, Optional[String](), "")


def _command(key: Optional[List[String]], idempotency: Int) -> Command:
    var flags: List[Flag] = [
        _flag("spec.image", ["spec", "image"]),
        _flag("id", ["spec", "job_id"]),
    ]
    return Command(
        ["job", "submit"],
        "SubmitJob",
        "",
        idempotency,
        "jobscheduler.v1.SubmitJobRequest",
        "jobscheduler.v1.SubmitJobResponse",
        False,
        key.copy(),
        flags^,
    )


def _keyed() -> Command:
    return _command(Optional[List[String]](["spec", "job_id"]), Idempotency.UNKNOWN)


def _resolve[R: RandomSource](
    command: Command, given: Optional[String], whole: Optional[JsonValue], mut source: R
) -> String:
    """`flag=id drawn=bool`, `none`, or `failure:` and the failure's text."""
    try:
        var key = resolve_retry_key(command, given, whole, source)
        if not key:
            return "none"
        return key.value().flag + "=" + key.value().id + " drawn=" + String(key.value().drawn)
    except f:
        return "failure:" + String(f.exit_status()) + ":" + f.message()


def test_a_drawn_id_is_32_lower_case_hex_characters_of_16_bytes() raises:
    var source = FixedRandom(0x0A)
    assert_equal(draw_id(source), "0a0b0c0d0e0f10111213141516171819")
    assert_equal(source.draws, 1)
    var high = FixedRandom(0xE0)
    assert_equal(draw_id(high), "e0e1e2e3e4e5e6e7e8e9eaebecedeeef")


def test_the_system_source_draws_32_hex_characters_that_differ_between_draws() raises:
    var source = SystemRandom()
    var first = draw_id(source)
    var second = draw_id(source)
    assert_equal(first.byte_length(), 32)
    for c in first.as_bytes():
        assert_true((c >= 0x30 and c <= 0x39) or (c >= 0x61 and c <= 0x66))
    assert_true(first != second)


def test_a_source_that_cannot_draw_is_a_server_failure_with_its_reason() raises:
    var source = BrokenRandom()
    var message = String()
    var status = 0
    try:
        _ = draw_id(source)
    except f:
        message = f.message()
        status = f.exit_status()
    assert_equal(message, "cannot draw a random id: unsupported")
    assert_equal(status, 1)


def test_the_text_at_a_path_is_found_by_the_field_name_or_the_json_name() raises:
    var path: List[String] = ["spec", "job_id"]
    assert_equal(text_at(parse_json_value('{"spec":{"job_id":"a"}}'), path).value(), "a")
    assert_equal(text_at(parse_json_value('{"spec":{"jobId":"b"}}'), path).value(), "b")
    assert_equal(text_at(parse_json_value('{"spec":{"jobId":""}}'), path).value(), "")


def test_no_text_is_found_where_the_field_is_absent_or_not_a_string() raises:
    var path: List[String] = ["spec", "job_id"]
    assert_false(Bool(text_at(parse_json_value("{}"), path)))
    assert_false(Bool(text_at(parse_json_value('{"spec":{}}'), path)))
    assert_false(Bool(text_at(parse_json_value('{"spec":{"jobId":5}}'), path)))
    assert_false(Bool(text_at(parse_json_value('{"spec":"x"}'), path)))
    assert_false(Bool(text_at(parse_json_value("[]"), path)))


def test_a_command_without_a_retry_key_has_none_and_draws_nothing() raises:
    var source = FixedRandom(0)
    var command = _command(Optional[List[String]](), Idempotency.UNKNOWN)
    assert_equal(_resolve(command, Optional[String](), Optional[JsonValue](), source), "none")
    assert_equal(source.draws, 0)


def test_a_retry_key_whose_flag_is_not_in_the_table_has_none() raises:
    var source = FixedRandom(0)
    var command = _command(Optional[List[String]](["spec", "nothing"]), Idempotency.UNKNOWN)
    assert_equal(_resolve(command, Optional[String]("x"), Optional[JsonValue](), source), "none")


def test_a_given_id_is_sent_as_it_is_and_nothing_is_drawn() raises:
    var source = FixedRandom(0)
    assert_equal(_resolve(_keyed(), Optional[String]("mine-1"), Optional[JsonValue](), source), "id=mine-1 drawn=False")
    assert_equal(source.draws, 0)


def test_an_id_not_given_is_drawn_and_marked_drawn() raises:
    var source = FixedRandom(1)
    assert_equal(
        _resolve(_keyed(), Optional[String](), Optional[JsonValue](), source),
        "id=0102030405060708090a0b0c0d0e0f10 drawn=True",
    )
    assert_equal(source.draws, 1)


def test_an_empty_id_is_refused_by_name_and_nothing_is_drawn() raises:
    var source = FixedRandom(0)
    assert_equal(
        _resolve(_keyed(), Optional[String](""), Optional[JsonValue](), source),
        "failure:2:--id: must not be empty: leave the flag out to have js draw an id",
    )
    assert_equal(source.draws, 0)


def test_an_empty_id_of_the_flag_is_refused_even_when_the_request_has_one() raises:
    var source = FixedRandom(0)
    var whole = Optional[JsonValue](parse_json_value('{"spec":{"jobId":"in-request"}}'))
    assert_equal(
        _resolve(_keyed(), Optional[String](""), whole, source),
        "failure:2:--id: must not be empty: leave the flag out to have js draw an id",
    )


def test_the_id_of_the_whole_request_is_the_key_when_the_flag_is_not_given() raises:
    var source = FixedRandom(0)
    var whole = Optional[JsonValue](parse_json_value('{"spec":{"jobId":"in-request"}}'))
    assert_equal(_resolve(_keyed(), Optional[String](), whole, source), "id=in-request drawn=False")
    assert_equal(source.draws, 0)


def test_the_flag_replaces_the_id_of_the_whole_request() raises:
    var source = FixedRandom(0)
    var whole = Optional[JsonValue](parse_json_value('{"spec":{"jobId":"in-request"}}'))
    assert_equal(_resolve(_keyed(), Optional[String]("flag"), whole, source), "id=flag drawn=False")


def test_an_empty_id_in_the_whole_request_is_no_id_and_one_is_drawn() raises:
    var source = FixedRandom(2)
    var empty = Optional[JsonValue](parse_json_value('{"spec":{"jobId":""}}'))
    assert_equal(
        _resolve(_keyed(), Optional[String](), empty, source),
        "id=02030405060708090a0b0c0d0e0f1011 drawn=True",
    )
    var absent = Optional[JsonValue](parse_json_value('{"spec":{"image":"img"}}'))
    assert_equal(
        _resolve(_keyed(), Optional[String](), absent, source),
        "id=02030405060708090a0b0c0d0e0f1011 drawn=True",
    )


def test_a_source_that_cannot_draw_fails_the_key() raises:
    var source = BrokenRandom()
    assert_equal(
        _resolve(_keyed(), Optional[String](), Optional[JsonValue](), source),
        "failure:1:cannot draw a random id: unsupported",
    )


def _said(command: Command, failure: Failure, key: Optional[RetryKey]) -> String:
    return unanswered(failure, command, key).message()


def test_a_lost_answer_says_whether_the_call_is_safe_to_repeat() raises:
    var none = Optional[RetryKey]()
    var lost = Failure.unanswered("lost")
    assert_equal(
        _said(_command(Optional[List[String]](), Idempotency.UNKNOWN), lost, none),
        "lost; the call may have taken effect",
    )
    assert_equal(
        _said(_command(Optional[List[String]](), Idempotency.NO_SIDE_EFFECTS), lost, none),
        "lost; the call is safe to repeat",
    )
    assert_equal(
        _said(_command(Optional[List[String]](), Idempotency.IDEMPOTENT), lost, none),
        "lost; the call is safe to repeat",
    )


def test_a_lost_answer_with_a_retry_key_says_to_run_the_same_command_with_that_key() raises:
    var key = Optional[RetryKey](RetryKey("thing-id", ["thing_id"], "abc", False))
    var command = _command(Optional[List[String]](["thing_id"]), Idempotency.UNKNOWN)
    assert_equal(
        _said(command, Failure.unanswered("lost"), key),
        "the job may exist; run the same command again with --thing-id abc",
    )
    assert_equal(unanswered(Failure.unanswered("lost"), command, key).exit_status(), 9)
    assert_equal(unanswered(Failure.unanswered("lost"), command, key).json_kind(), "unconfirmed")


def test_a_failure_that_is_not_a_lost_answer_passes_unchanged() raises:
    var key = Optional[RetryKey](RetryKey("id", ["spec", "job_id"], "abc", True))
    var kinds: List[Failure] = [
        Failure.not_sent("down"),
        Failure.usage("u"),
        Failure.refused("r"),
        Failure.server("s"),
    ]
    for k in range(len(kinds)):
        var same = unanswered(kinds[k], _keyed(), key)
        assert_equal(same.kind, kinds[k].kind)
        assert_equal(same.message(), kinds[k].message())
    assert_equal(_said(_keyed(), Failure.not_sent("down"), Optional[RetryKey]()), "down")


def main() raises:
    test_a_drawn_id_is_32_lower_case_hex_characters_of_16_bytes()
    test_the_system_source_draws_32_hex_characters_that_differ_between_draws()
    test_a_source_that_cannot_draw_is_a_server_failure_with_its_reason()
    test_the_text_at_a_path_is_found_by_the_field_name_or_the_json_name()
    test_no_text_is_found_where_the_field_is_absent_or_not_a_string()
    test_a_command_without_a_retry_key_has_none_and_draws_nothing()
    test_a_retry_key_whose_flag_is_not_in_the_table_has_none()
    test_a_given_id_is_sent_as_it_is_and_nothing_is_drawn()
    test_an_id_not_given_is_drawn_and_marked_drawn()
    test_an_empty_id_is_refused_by_name_and_nothing_is_drawn()
    test_an_empty_id_of_the_flag_is_refused_even_when_the_request_has_one()
    test_the_id_of_the_whole_request_is_the_key_when_the_flag_is_not_given()
    test_the_flag_replaces_the_id_of_the_whole_request()
    test_an_empty_id_in_the_whole_request_is_no_id_and_one_is_drawn()
    test_a_source_that_cannot_draw_fails_the_key()
    test_a_lost_answer_says_whether_the_call_is_safe_to_repeat()
    test_a_lost_answer_with_a_retry_key_says_to_run_the_same_command_with_that_key()
    test_a_failure_that_is_not_a_lost_answer_passes_unchanged()
