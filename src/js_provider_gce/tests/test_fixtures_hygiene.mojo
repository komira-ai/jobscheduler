# =============================================================================
# test_fixtures_hygiene.mojo: checks on the fixture directory itself: no file
# carries a value that is not a placeholder, and every staged file is readable
# text or JSON.
#
# The port of the placeholder checks of crates/js-provider-gce/tests/
# fixtures_parse/hygiene.rs (fixtures_carry_only_placeholder_values and
# values_that_are_not_placeholders_are_reported), with the checker written in
# this file. fixtures_are_all_named_by_a_test and a_fixture_no_test_names_is_
# reported are not ported: the Rust checks that every file under
# tests/fixtures is named by some Rust source, and here the BUCK file is the one
# place that names a fixture (a file no test is staged for is not staged), so the
# property holds by construction. A new case, every_staged_fixture_is_non_empty_
# text_or_json, proves the data is staged.
#
# The files this test stages (its `test_data` in BUCK): the 29 answers of
# tests/fixtures/api, credential/test-key.json and the 17 files of
# tests/fixtures/identity. No file is exempt: the key material and tokens of
# `credential` and `identity` pass the check as they are. The addresses that the
# negative case writes are put together from numbers, so that no such address is
# written in this file.
#
# Catches: a real capture committed unsanitised (an address outside the
# documentation ranges, an account number, an access key id), a checker that
# reports nothing, a checker that reports a placeholder, a number of another
# length or a version number, and a fixture that is missing, empty or not JSON.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import parse_json_value

comptime _DIR: String = "src/js_provider_gce/tests/fixtures/"
comptime _PLACEHOLDER_ACCOUNT = "123456789012"
comptime _PLACEHOLDER_KEY_ID = "AKIAIOSFODNN7EXAMPLE"


def _names() -> List[String]:
    """The staged fixtures, as paths relative to the fixtures directory."""
    var api: List[String] = [
        "accelerator_types_aggregated",
        "billing_skus_page1",
        "billing_skus_page2",
        "error_already_exists_409",
        "error_auth_error_401",
        "error_backend_error_503",
        "error_bad_request_400",
        "error_billing_permission_denied_403",
        "error_billing_resource_exhausted_429",
        "error_forbidden_403",
        "error_internal_error_500",
        "error_invalid_400",
        "error_not_found_404",
        "error_quota_exceeded_403",
        "error_rate_limit_exceeded_403",
        "error_rate_limit_exceeded_429",
        "instances_aggregated_list_empty",
        "instances_aggregated_list_page1",
        "instances_aggregated_list_page2",
        "instances_delete_operation",
        "instances_get_provisioning",
        "instances_insert_operation",
        "machine_types_aggregated_page1",
        "machine_types_aggregated_page2",
        "regions_get_us_central1",
        "zone_operations_get_done",
        "zone_operations_get_done_quota_exceeded",
        "zone_operations_get_done_zone_resource_pool_exhausted",
        "zone_operations_get_running",
    ]
    var out = List[String]()
    for name in api:
        out.append("api/" + name + ".json")
    out.append("credential/test-key.json")
    var tokens: List[String] = [
        "altered-signature",
        "bare-issuer",
        "claims-not-base64",
        "claims-not-json",
        "good",
        "hs256",
        "missing-claim",
        "no-alg",
        "no-compute-engine",
        "no-google",
        "no-issuer",
        "no-kid",
        "other-instance",
        "other-issuer",
        "other-project",
        "unknown-kid",
    ]
    for name in tokens:
        out.append("identity/" + name + ".jwt")
    out.append("identity/modulus.hex")
    return out^


def _read(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


# --- the checker -------------------------------------------------------------


def _is_digit(byte: UInt8) -> Bool:
    return byte >= UInt8(ord("0")) and byte <= UInt8(ord("9"))


def _is_upper(byte: UInt8) -> Bool:
    return byte >= UInt8(ord("A")) and byte <= UInt8(ord("Z"))


def _octet(text: String) -> Int:
    """The value of a group of one to three digits, or -1 when it is none or
    does not fit eight bits."""
    var bytes = text.as_bytes()
    if len(bytes) == 0 or len(bytes) > 3:
        return -1
    var value = 0
    for byte in bytes:
        if not _is_digit(byte):
            return -1
        value = value * 10 + Int(byte - UInt8(ord("0")))
    if value > 255:
        return -1
    return value


def _documentation(a: Int, b: Int, c: Int) -> Bool:
    return (a == 192 and b == 0 and c == 2) or (a == 198 and b == 51 and c == 100) or (a == 203 and b == 0 and c == 113)


def _foreign_addresses(text: String) -> List[String]:
    """The IPv4 addresses in `text` outside the three documentation ranges
    (192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24), as written."""
    var found = List[String]()
    var bytes = text.as_bytes()
    var n = len(bytes)
    var at = 0
    while at < n:
        while at < n and not _is_digit(bytes[at]):
            at += 1
        if at >= n:
            break
        var end = at
        while end < n and (_is_digit(bytes[end]) or bytes[end] == UInt8(ord("."))):
            end += 1
        var groups = List[String]()
        for part in String(text[byte=at:end]).split("."):
            groups.append(String(part))
        for first in range(len(groups) - 3):
            var a = _octet(groups[first])
            var b = _octet(groups[first + 1])
            var c = _octet(groups[first + 2])
            var d = _octet(groups[first + 3])
            if a < 0 or b < 0 or c < 0 or d < 0:
                continue
            if not _documentation(a, b, c):
                found.append(groups[first] + "." + groups[first + 1] + "." + groups[first + 2] + "." + groups[first + 3])
        at = end
    return found^


def _foreign_account_numbers(text: String) -> List[String]:
    """The numbers of twelve digits in `text` other than the placeholder
    account number."""
    var found = List[String]()
    var bytes = text.as_bytes()
    var n = len(bytes)
    var at = 0
    while at < n:
        if not _is_digit(bytes[at]):
            at += 1
            continue
        var end = at
        while end < n and _is_digit(bytes[end]):
            end += 1
        var run = String(text[byte=at:end])
        if end - at == 12 and run != _PLACEHOLDER_ACCOUNT:
            found.append(run)
        at = end
    return found^


def _foreign_key_ids(text: String) -> List[String]:
    """The access key ids in `text` (`AKIA` or `ASIA` and sixteen capital
    letters or digits) other than the placeholder."""
    var found = List[String]()
    var bytes = text.as_bytes()
    var n = len(bytes)
    var prefixes: List[String] = ["AKIA", "ASIA"]
    for prefix in prefixes:
        var at = 0
        while at + 4 <= n:
            if String(text[byte = at : at + 4]) != prefix:
                at += 1
                continue
            var end = at
            while end < n and end - at < 20 and (_is_upper(bytes[end]) or _is_digit(bytes[end])):
                end += 1
            var id = String(text[byte=at:end])
            if end - at == 20 and id != _PLACEHOLDER_KEY_ID:
                found.append(id)
            at += 4
    return found^


def _foreign_values(text: String) -> List[String]:
    """Everything in `text` that is not a placeholder value, labelled by its
    kind."""
    var found = List[String]()
    for value in _foreign_addresses(text):
        found.append("address " + value)
    for value in _foreign_account_numbers(text):
        found.append("number " + value)
    for value in _foreign_key_ids(text):
        found.append("key id " + value)
    return found^


def _dotted(a: Int, b: Int, c: Int, d: Int) -> String:
    return String(a, ".", b, ".", c, ".", d)


def test_fixtures_carry_only_placeholder_values() raises:
    """No fixture carries an IPv4 address outside the documentation ranges, a
    twelve-digit number other than the placeholder account number, or an access
    key id other than the placeholder, so a real capture cannot be committed
    unsanitised. No file is exempt: the key material and tokens of `credential`
    and `identity` pass it as they are."""
    var offending = List[String]()
    for name in _names():
        for value in _foreign_values(_read(name)):
            offending.append(name + ": " + value)
    var report = String("")
    for line in offending:
        report += line + "\n"
    assert_equal(len(offending), 0, report)


def test_values_that_are_not_placeholders_are_reported() raises:
    """The placeholder check reports an address outside the documentation
    ranges (a private one, a loopback one, one just outside a documentation
    range), a twelve-digit number that is not the placeholder, and an AKIA or
    ASIA key id that is not the placeholder, each as written, in that order."""
    var private = _dotted(10, 0, 0, 1)
    var loopback = _dotted(127, 0, 0, 1)
    var near_a = _dotted(203, 0, 114, 1)
    var near_b = _dotted(192, 0, 3, 5)
    var bad = String(
        "ip ", private, " and ", loopback, " and ", near_a, " and ", near_b,
        " account 111111111111 keys AKIAABCDEFGHIJKLMNOP ASIAABCDEFGHIJKLMNOP",
    )
    var found = _foreign_values(bad)
    var expected = List[String]()
    expected.append("address " + private)
    expected.append("address " + loopback)
    expected.append("address " + near_a)
    expected.append("address " + near_b)
    expected.append("number 111111111111")
    expected.append("key id AKIAABCDEFGHIJKLMNOP")
    expected.append("key id ASIAABCDEFGHIJKLMNOP")
    assert_equal(len(found), len(expected))
    for i in range(len(expected)):
        assert_equal(found[i], expected[i])


def test_the_checker_reports_nothing_for_the_placeholder_set() raises:
    """The check reports none of the placeholders (the three documentation
    ranges, the placeholder account number, the placeholder key id), nor
    numbers of another length, nor a version number, nor a price, nor a key id
    that is too short."""
    var good = String(
        "ip ",
        _dotted(192, 0, 2, 10),
        " ",
        _dotted(198, 51, 100, 7),
        " ",
        _dotted(203, 0, 113, 250),
        " account 123456789012 key AKIAIOSFODNN7EXAMPLE sizes 1234567890123 12345678901 version 1.2.3 ",
        "price 24.0 1.5.7.x AKIASHORT",
    )
    assert_equal(len(_foreign_values(good)), 0, "only placeholders")


def test_every_staged_fixture_is_non_empty_text_or_json() raises:
    """Every staged fixture is there and holds text; the `.json` ones are JSON
    documents, so the data this package stages is the data the tests read."""
    var names = _names()
    assert_equal(len(names), 47)
    for name in names:
        var text = _read(name)
        assert_true(text.byte_length() > 0, name)
        if name.endswith(".json"):
            _ = parse_json_value(text)


def main() raises:
    test_fixtures_carry_only_placeholder_values()
    test_values_that_are_not_placeholders_are_reported()
    test_the_checker_reports_nothing_for_the_placeholder_set()
    test_every_staged_fixture_is_non_empty_text_or_json()
    print("test_fixtures_hygiene: PASS")
