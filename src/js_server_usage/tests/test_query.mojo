# =============================================================================
# test_query.mojo: how the usage read routes read a request and shape an answer.
#
# The port of the tests of crates/js-lease-server/src/usage_api.rs
# a_host_segment_is_an_id_and_not_a_path_trick, a_minute_is_plain_digits_that_fit,
# the_query_takes_from_and_to_once_each_and_never_echoes,
# the_default_window_is_the_last_sixty_minutes,
# a_page_holds_1440_rows_and_next_is_the_first_row_left_out,
# a_key_body_has_a_null_curve_until_there_is_one,
# a_memory_only_curve_has_null_cores,
# a_key_segment_is_a_key_and_not_a_path_trick and the_tail_of_a_path_is_raw, and of
# the tests a_bad_request_renders_its_reason and
# a_coded_error_renders_its_status_and_code_alone of crates/js-lease-server/src/wire.rs,
# with new tests of `quote`.
#
# Differences from the Rust tests: a body is compared as the text it writes
# (serde_json's compact form, the fields in the order of the Rust structs) where
# Rust compares `serde_json::Value`s, and an error's text is compared whole where
# Rust looks for "400" and "bad-request" and no "SECRET" in its Debug text.
#
# Catches: `.` and `..` (or a capital, an escape, a leading dash) reaching a store
# key; `+5` and ` 5` accepted by a standard parser, and an overflow read as a small
# number; a query parser that accepts a repeat or ignores a name it does not know,
# and an error text that echoes the value; a window of 59 or 61 minutes and one that
# underflows near the epoch; an off-by-one that drops or repeats the row at the page
# boundary; a renamed field, a curve that is an empty list when it is absent, minutes
# that do not count from zero, a stale flag read at the wrong day, and a memory-only
# curve served with cores of 0; a decoded path.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import HostId
from js_types.sched.usage import MinutePoint
from js_usage import Fit, KeyProfile, NodeMinute, ProfileKey, STALE_DAYS

from js_server_usage.query import (
    ApiError,
    KEYS,
    NODES,
    PAGE_ROWS,
    QueryRange,
    RowView,
    Window,
    host_id,
    key_body,
    key_id,
    number,
    page,
    parse_query,
    quote,
    tail,
    window,
)


def test_a_host_segment_is_an_id_and_not_a_path_trick() raises:
    var longest = String("a") * 63
    var over = String("a") * 64
    for good in _strs("h1", "burst-1", "a.b", ".a", "a..", longest):
        assert_true(Bool(host_id(good)), msg=good)
    for bad in _strs("", ".", "..", "...", "H1", "a/b", "a%2eb", "%2e", "a b", over):
        assert_false(Bool(host_id(bad)), msg=bad)


def test_a_minute_is_plain_digits_that_fit() raises:
    assert_equal(number("0").value(), UInt64(0))
    assert_equal(number("0007").value(), UInt64(7))
    assert_equal(number("18446744073709551615").value(), UInt64.MAX)
    for bad in _strs("", "+5", "-5", " 5", "5 ", "5a", "1.5", "18446744073709551616"):
        assert_false(Bool(number(bad)), msg=bad)


def _strs(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _refused(query: String) raises -> String:
    """The body of the 400 a query is answered with, or empty when it is read."""
    try:
        _ = parse_query(Optional[String](query))
    except e:
        assert_equal(e.status, 400)
        return e.body_json()
    return String()


def test_the_query_takes_from_and_to_once_each_and_never_echoes() raises:
    assert_true(parse_query(Optional[String]()) == QueryRange(Optional[UInt64](), Optional[UInt64]()))
    assert_true(parse_query(Optional[String]("")) == QueryRange(Optional[UInt64](), Optional[UInt64]()))
    assert_true(parse_query(Optional[String]("from=5")) == QueryRange(Optional[UInt64](5), Optional[UInt64]()))
    assert_true(
        parse_query(Optional[String]("to=9&from=5&"))
        == QueryRange(Optional[UInt64](5), Optional[UInt64](9))
    )
    var wanted = (
        '{"error":"bad-request","reason":"the query takes from=<minute> and'
        ' to=<minute>, once each"}'
    )
    for bad in _strs(
        "from",
        "from=",
        "from=x",
        "from=1&from=2",
        "to=1&to=2",
        "limit=5",
        "=5",
        "from=-1",
        "from=SECRET-TEXT",
        "SECRET-TEXT=1",
    ):
        assert_equal(_refused(bad), wanted, msg=bad)


def test_the_default_window_is_the_last_sixty_minutes() raises:
    assert_true(window(QueryRange(Optional[UInt64](), Optional[UInt64]()), 1000) == Window(941, 1000))
    assert_true(window(QueryRange(Optional[UInt64](), Optional[UInt64](500)), 1000) == Window(441, 500))
    assert_true(window(QueryRange(Optional[UInt64](990), Optional[UInt64]()), 1000) == Window(990, 1000))
    assert_true(
        window(QueryRange(Optional[UInt64](7), Optional[UInt64](7)), 1000)
        == Window(7, 7)
    )
    assert_true(window(QueryRange(Optional[UInt64](), Optional[UInt64]()), 10) == Window(0, 10))
    var refused = False
    try:
        _ = window(QueryRange(Optional[UInt64](8), Optional[UInt64](7)), 1000)
    except e:
        refused = True
        assert_equal(
            e.body_json(), '{"error":"bad-request","reason":"to is before from"}'
        )
    assert_true(refused)


def _rows(n: Int) -> List[NodeMinute]:
    var out = List[NodeMinute]()
    for i in range(n):
        out.append(
            NodeMinute(minute=UInt64(100 + i), cpu_millis=1, ws_max_bytes=2, leases=3)
        )
    return out^


def test_a_page_holds_1440_rows_and_next_is_the_first_row_left_out() raises:
    var host = HostId.new("h1")
    var few = page(host, Window(0, 9), _rows(3))
    assert_equal(len(few.rows), 3)
    assert_false(Bool(few.next))
    assert_equal(
        few.rows[0].json(), '{"minute":100,"cpu_millis":1,"ws_bytes":2,"leases":3}'
    )
    assert_true(few.rows[0] == RowView(100, 1, 2, 3))
    var full = page(host, Window(0, 9), _rows(PAGE_ROWS))
    assert_equal(len(full.rows), PAGE_ROWS)
    assert_false(Bool(full.next))
    var more = page(host, Window(0, 9), _rows(PAGE_ROWS + 1))
    assert_equal(len(more.rows), PAGE_ROWS)
    assert_equal(more.next.value(), UInt64(100 + PAGE_ROWS))
    assert_equal(more.host, "h1")
    assert_equal(more.from_minute, UInt64(0))
    assert_equal(more.to_minute, UInt64(9))
    assert_equal(
        few.json(),
        '{"host":"h1","from":0,"to":9,"rows":['
        '{"minute":100,"cpu_millis":1,"ws_bytes":2,"leases":3},'
        '{"minute":101,"cpu_millis":1,"ws_bytes":2,"leases":3},'
        '{"minute":102,"cpu_millis":1,"ws_bytes":2,"leases":3}],"next":null}',
    )
    assert_true(more.json().endswith(',"next":1540}'))


def _point(cores_milli: UInt32, working_set_bytes: UInt64) -> MinutePoint:
    return MinutePoint(cores_milli=cores_milli, working_set_bytes=working_set_bytes)


def test_a_key_body_has_a_null_curve_until_there_is_one() raises:
    var key = ProfileKey.parse("act.build")
    var none = KeyProfile(runs=2, fit=Optional[Fit](), last_used_day=9, bytes=100)
    assert_equal(
        key_body(key, none, 9).json(),
        '{"key":"act.build","runs":2,"curve":null,"last_used_day":9,"stale":false}',
    )
    var points = List[MinutePoint]()
    points.append(_point(1500, 4096))
    points.append(_point(2000, 8192))
    var some = KeyProfile(
        runs=3,
        fit=Optional[Fit](
            Fit(points=points^, cores_learned=True, runs=3, wall_minutes_p90=2)
        ),
        last_used_day=9,
        bytes=100,
    )
    var curve = (
        '"curve":[{"minute":0,"cores_milli":1500,"ws_bytes":4096},'
        '{"minute":1,"cores_milli":2000,"ws_bytes":8192}]'
    )
    assert_equal(
        key_body(key, some, 9).json(),
        '{"key":"act.build","runs":3,' + curve + ',"last_used_day":9,"stale":false}',
    )
    assert_equal(
        key_body(key, some, 9 + STALE_DAYS + 1).json(),
        '{"key":"act.build","runs":3,' + curve + ',"last_used_day":9,"stale":true}',
    )


def test_a_memory_only_curve_has_null_cores() raises:
    var key = ProfileKey.parse("act.build")
    var points = List[MinutePoint]()
    points.append(_point(0, 4096))
    points.append(_point(0, 8192))
    var memory_only = KeyProfile(
        runs=3,
        fit=Optional[Fit](
            Fit(points=points^, cores_learned=False, runs=3, wall_minutes_p90=2)
        ),
        last_used_day=9,
        bytes=100,
    )
    assert_equal(
        key_body(key, memory_only, 9).json(),
        '{"key":"act.build","runs":3,"curve":[{"minute":0,"cores_milli":null,"ws_bytes":4096},'
        '{"minute":1,"cores_milli":null,"ws_bytes":8192}],"last_used_day":9,"stale":false}',
    )


def test_a_key_segment_is_a_key_and_not_a_path_trick() raises:
    var longest = String("a") * 128
    var over = String("a") * 129
    for good in _strs("a", "0", "act.build", "a..", "d1_0-9", longest):
        assert_true(Bool(key_id(good)), msg=good)
    for bad in _strs(
        "", ".", "..", ".a", "-a", "_a", "A", "a/b", "%2e", "a%2e", "é", over
    ):
        assert_false(Bool(key_id(bad)), msg=bad)


def test_the_tail_of_a_path_is_raw() raises:
    assert_equal(tail("/v1/usage/nodes/a%2e", NODES), "a%2e")
    assert_equal(tail("/v1/usage/keys/act.build", KEYS), "act.build")
    assert_equal(tail("/v1/usage/nodes/", NODES), "")
    assert_equal(tail("/v1/usage", NODES), "")


def test_a_bad_request_renders_its_reason() raises:
    var err = ApiError.bad_request("to is before from")
    assert_equal(err.status, 400)
    assert_equal(
        err.body_json(), '{"error":"bad-request","reason":"to is before from"}'
    )
    assert_equal(
        String(err), '400 {"error":"bad-request","reason":"to is before from"}'
    )


def test_a_coded_error_renders_its_status_and_code_alone() raises:
    var err = ApiError.coded(409, "busy")
    assert_equal(err.status, 409)
    assert_equal(err.body_json(), '{"error":"busy"}')
    assert_true(err == ApiError.coded(409, "busy"))
    assert_true(err != ApiError.coded(409, "other"))
    assert_true(err != ApiError.bad_request("busy"))
    assert_equal(ApiError.coded(404, "not-found").body_json(), '{"error":"not-found"}')


def test_a_json_string_escapes_what_must_be_escaped() raises:
    assert_equal(quote("plain"), '"plain"')
    assert_equal(quote('a"b\\c'), '"a\\"b\\\\c"')
    assert_equal(quote("tab\there"), '"tab\\u0009here"')
    assert_equal(quote(chr(31)), '"\\u001f"')
    assert_equal(quote("é"), '"é"')


def test_a_range_equals_another_only_when_both_ends_agree() raises:
    var from_only = QueryRange(Optional[UInt64](5), Optional[UInt64]())
    var both = QueryRange(Optional[UInt64](5), Optional[UInt64](9))
    assert_true(from_only == QueryRange(Optional[UInt64](5), Optional[UInt64]()))
    assert_true(both == QueryRange(Optional[UInt64](5), Optional[UInt64](9)))
    assert_false(from_only == both)
    assert_false(both == QueryRange(Optional[UInt64](6), Optional[UInt64](9)))
    assert_false(both == QueryRange(Optional[UInt64](5), Optional[UInt64](8)))
    assert_false(from_only == QueryRange(Optional[UInt64](), Optional[UInt64]()))


def test_an_error_equals_another_only_when_status_code_and_reason_agree() raises:
    var bad = ApiError.bad_request("why")
    assert_true(bad == ApiError.bad_request("why"))
    assert_false(bad == ApiError.bad_request("other"))
    assert_false(bad == ApiError.coded(400, "bad-request"))
    assert_false(ApiError.coded(400, "bad-request") == bad)
    assert_false(bad == ApiError.coded(404, "bad-request"))
    assert_false(bad == ApiError(400, "other", Optional[String]("why")))
    assert_true(ApiError.coded(404, "x") == ApiError.coded(404, "x"))


def main() raises:
    test_a_host_segment_is_an_id_and_not_a_path_trick()
    test_a_minute_is_plain_digits_that_fit()
    test_the_query_takes_from_and_to_once_each_and_never_echoes()
    test_the_default_window_is_the_last_sixty_minutes()
    test_a_page_holds_1440_rows_and_next_is_the_first_row_left_out()
    test_a_key_body_has_a_null_curve_until_there_is_one()
    test_a_memory_only_curve_has_null_cores()
    test_a_key_segment_is_a_key_and_not_a_path_trick()
    test_the_tail_of_a_path_is_raw()
    test_a_bad_request_renders_its_reason()
    test_a_coded_error_renders_its_status_and_code_alone()
    test_a_json_string_escapes_what_must_be_escaped()
    test_a_range_equals_another_only_when_both_ends_agree()
    test_an_error_equals_another_only_when_status_code_and_reason_agree()
    print("test_query: PASS")
