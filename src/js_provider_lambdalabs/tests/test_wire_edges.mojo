# =============================================================================
# test_wire_edges.mojo: answers of the documented shape with one part wrong,
# and the dates the instance list carries.
#
# Every body here is read by the functions of `wire` the client calls; a body
# that is not the documented shape is `ApiError.Malformed` with the line and
# column of the end of the body, and a date that is not RFC 3339 is none.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_lambdalabs import ApiError
from js_provider_lambdalabs.wire import (
    instances,
    keys,
    offers,
    one_instance,
    rfc3339_millis,
    terminated,
)

comptime _ID = "a1b2c3d4e5f60718293a4b5c6d7e8f90"


def _offer(name: String, extra: String = "", vcpus: String = "1") -> String:
    return (
        '{"instance_type":{"name":"'
        + name
        + '","price_cents_per_hour":1,"specs":{"vcpus":'
        + vcpus
        + ',"memory_gib":1,"storage_gib":1,"gpus":1}}'
        + extra
        + "}"
    )


def _instance(extra: String = "") -> String:
    return (
        '{"id":"' + _ID + '","status":"active","region":{"name":"r"},"instance_type":{"name":"t"}' + extra + "}"
    )


def _is_malformed_instances(body: String) -> Bool:
    try:
        _ = instances(body)
    except e:
        return e.kind == ApiError.MALFORMED
    return False


def test_an_offer_with_a_part_of_the_wrong_kind_is_malformed() raises:
    """A region list that is not a list, and a count above what its field
    holds, make the instance types malformed."""
    var bad_regions = '{"data":{"a":' + _offer("a", ',"regions_with_capacity_available":5') + "}}"
    var too_many = '{"data":{"a":' + _offer("a", "", "4294967296") + "}}"
    var bodies = [bad_regions, too_many]
    for body in bodies:
        var malformed = False
        try:
            _ = offers(body)
        except e:
            malformed = e.kind == ApiError.MALFORMED
        assert_true(malformed, body)
    var largest = '{"data":{"a":' + _offer("a", "", "4294967295") + "}}"
    assert_equal(offers(largest)[0].vcpus, 4294967295)


def test_offers_are_ordered_by_name_whatever_the_order_of_their_keys() raises:
    """A map keyed `a` then `b` whose offers are named `z` then `y` lists `y`
    first: the names order the offers, the keys only break a tie."""
    var body = '{"data":{"a":' + _offer("z") + ',"b":' + _offer("y") + "}}"
    var found = offers(body)
    assert_equal(len(found), 2)
    assert_equal(found[0].name, "y")
    assert_equal(found[1].name, "z")


def test_an_instance_with_tags_that_are_not_a_list_is_malformed() raises:
    """`tags` that is a number is malformed; `tags` that is null is no tags."""
    assert_true(_is_malformed_instances('{"data":[' + _instance(',"tags":5') + "]}"))
    assert_equal(len(instances('{"data":[' + _instance(',"tags":null') + "]}")), 1)


def test_a_member_named_twice_is_malformed() raises:
    """A body that names `data` twice is not read as either."""
    assert_true(_is_malformed_instances('{"data":[],"data":[]}'))


def test_the_position_of_a_malformed_answer_counts_lines_and_bytes() raises:
    """A shape error in a body of two lines is placed at the end of the second
    line."""
    var failed = False
    var text = String()
    try:
        _ = one_instance('{\n"data":5}')
    except e:
        failed = e.kind == ApiError.MALFORMED
        text = e.text
    assert_true(failed)
    assert_equal(text, "unexpected answer shape (line 2, column 9)")


def test_a_terminate_answer_whose_list_is_not_a_list_is_malformed() raises:
    """`terminated_instances` that is a number is malformed."""
    var failed = False
    try:
        _ = terminated('{"data":{"terminated_instances":5}}')
    except e:
        failed = e.kind == ApiError.MALFORMED
    assert_true(failed)


def test_a_key_list_that_is_not_a_list_is_malformed() raises:
    """`data` that is an object where the keys should be a list is
    malformed."""
    var failed = False
    try:
        _ = keys('{"data":{}}')
    except e:
        failed = e.kind == ApiError.MALFORMED
    assert_true(failed)


def test_a_leap_day_is_a_day_only_in_a_leap_year() raises:
    """The 29th of February is a date in 2028 and in 2400 and none in 2027 and
    in 2100."""
    assert_equal(rfc3339_millis("2028-02-29T00:00:00Z").value(), Int64(1835395200000))
    assert_equal(rfc3339_millis("2400-02-29T12:00:00Z").value(), Int64(13574606400000))
    assert_false(Bool(rfc3339_millis("2027-02-29T00:00:00Z")))
    assert_false(Bool(rfc3339_millis("2100-02-29T00:00:00Z")))
    assert_false(Bool(rfc3339_millis("2026-11-31T00:00:00Z")))


def test_a_date_time_carries_its_offset_and_a_fraction_kept_to_the_millisecond() raises:
    """A numeric offset moves the instant, the fraction keeps three digits
    and a lone `z` or `t` is read."""
    assert_equal(rfc3339_millis("2026-12-29T10:00:00Z").value(), Int64(1798538400000))
    assert_equal(rfc3339_millis("2026-12-29T10:00:00+05:30").value(), Int64(1798518600000))
    assert_equal(rfc3339_millis("2026-12-29T10:00:00-01:00").value(), Int64(1798542000000))
    assert_equal(rfc3339_millis("2026-12-29t10:00:00z").value(), Int64(1798538400000))
    assert_equal(rfc3339_millis("2026-12-29T10:00:00.5Z").value(), Int64(1798538400500))
    assert_equal(rfc3339_millis("2026-12-29T10:00:00.12Z").value(), Int64(1798538400120))
    assert_equal(rfc3339_millis("2026-12-29T10:00:00.123456Z").value(), Int64(1798538400123))


def test_a_text_that_is_not_a_date_time_is_none() raises:
    """A text that is not digits, has the wrong separators, no zone, a zone
    that is not whole, an empty fraction or trailing text is none."""
    var texts: List[String] = [
        "not a time at all",
        "2026x12-29T10:00:00Z",
        "2026-12-29X10:00:00Z",
        "2026-12-29T10:00:00",
        "2026-12-29T10:00:00.Z",
        "2026-12-29T10:00:00Zjunk",
        "2026-12-29T10:00:00+5:30",
        "2026-12-29T10:00:00+05-30",
        "2026-12-29T10:00:00+24:00",
        "2026-12-29T10:00:00+05",
        "2026-12-29T24:00:00Z",
        "2026-13-29T10:00:00Z",
        "",
    ]
    for text in texts:
        assert_false(Bool(rfc3339_millis(text)), text)


def main() raises:
    test_an_offer_with_a_part_of_the_wrong_kind_is_malformed()
    test_offers_are_ordered_by_name_whatever_the_order_of_their_keys()
    test_an_instance_with_tags_that_are_not_a_list_is_malformed()
    test_a_member_named_twice_is_malformed()
    test_the_position_of_a_malformed_answer_counts_lines_and_bytes()
    test_a_terminate_answer_whose_list_is_not_a_list_is_malformed()
    test_a_key_list_that_is_not_a_list_is_malformed()
    test_a_leap_day_is_a_day_only_in_a_leap_year()
    test_a_date_time_carries_its_offset_and_a_fraction_kept_to_the_millisecond()
    test_a_text_that_is_not_a_date_time_is_none()
    print("test_wire_edges: PASS")
