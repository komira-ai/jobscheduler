# =============================================================================
# test_fixtures.mojo: the fixture files of the API answers this package reads:
# what the README says of them and what they must not carry.
#
# The port of the five tests of crates/js-provider-ec2/tests/fixtures_parse/
# hygiene.rs (fixtures_are_all_listed_in_the_readme, an_unnamed_fixture_is_
# reported, fixtures_carry_only_placeholder_values, a_stray_value_is_reported)
# over the files the BUCK file stages, and a new test that holds the README the
# other way (every file the README names under `api/` is staged). A test cannot
# list a directory of staged files, so the names of the staged files are written
# here, and every one of them is held against the README, which is staged too.
# The Rust test fixtures_are_all_named_by_a_test, which reads the sources of the
# test files, is not ported: a Mojo test cannot read the test sources, and a
# fixture that no test reads is not staged for any test (the BUCK `test_data`
# keys name the test each file is staged for). The signed identity documents are
# staged for test_identity.mojo and, as in the Rust test, not read here.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

comptime _DIR: String = "src/js_provider_ec2/tests/fixtures/"
# The one account id the fixtures may carry.
comptime _ACCOUNT_ID = "123456789012"
# The one access key id the fixtures may carry.
comptime _ACCESS_KEY_ID = "AKIAIOSFODNN7EXAMPLE"


def _names() -> List[String]:
    """The fixture files the BUCK file stages for the tests of this package, by
    their path under tests/fixtures."""
    return [
        "api/describe_capacity_block_offerings.xml",
        "api/describe_instance_type_offerings.xml",
        "api/describe_instance_types_page1.xml",
        "api/describe_instance_types_page2.xml",
        "api/describe_instances_by_ids.xml",
        "api/describe_instances_by_tags_page1.xml",
        "api/describe_instances_by_tags_page2.xml",
        "api/describe_instances_empty.xml",
        "api/describe_spot_price_history.xml",
        "api/error_auth_failure.xml",
        "api/error_blocked.xml",
        "api/error_instance_limit_exceeded.xml",
        "api/error_insufficient_free_addresses_in_subnet.xml",
        "api/error_insufficient_instance_capacity.xml",
        "api/error_internal_error.xml",
        "api/error_invalid_ami_id_not_found.xml",
        "api/error_invalid_instance_id_not_found.xml",
        "api/error_invalid_parameter_value.xml",
        "api/error_max_spot_instance_count_exceeded.xml",
        "api/error_opt_in_required.xml",
        "api/error_pricing_access_denied_exception.json",
        "api/error_pricing_internal_error_exception.json",
        "api/error_pricing_throttling_exception.json",
        "api/error_quotas_access_denied_exception.json",
        "api/error_quotas_no_such_resource_exception.json",
        "api/error_quotas_too_many_requests_exception.json",
        "api/error_request_limit_exceeded.xml",
        "api/error_service_unavailable.xml",
        "api/error_spot_max_price_too_low.xml",
        "api/error_unauthorized_operation.xml",
        "api/error_unavailable.xml",
        "api/error_unsupported.xml",
        "api/error_vcpu_limit_exceeded.xml",
        "api/get_products_page1.json",
        "api/get_products_page2.json",
        "api/get_service_quota_p_on_demand.json",
        "api/get_service_quota_p_spot.json",
        "api/get_service_quota_standard_on_demand.json",
        "api/get_service_quota_standard_spot.json",
        "api/run_instances.xml",
        "api/terminate_instances.xml",
    ]


def _join(items: List[String]) -> String:
    var out = String("")
    for item in items:
        out += item + "; "
    return out^


def _read(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


# ------------------------------------------------------------------- README


def _is_name_byte(b: UInt8) -> Bool:
    return (
        (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
        or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
        or b == UInt8(ord("_"))
        or b == UInt8(ord("-"))
    )


def _mentions(text: String, name: String) -> Bool:
    """Whether `text` names the file `name` as a whole name, not as the end of a
    longer one."""
    var bytes = text.as_bytes()
    var at = text.find(name).or_else(-1)
    while at >= 0:
        if at == 0 or not _is_name_byte(bytes[at - 1]):
            return True
        at = text.find(name, at + 1).or_else(-1)
    return False


def _bare(path: String) -> String:
    var at = path.rfind("/").or_else(-1)
    if at < 0:
        return path
    return String(path[byte = at + 1 :])


def _unnamed(fixtures: List[String], texts: List[String]) -> List[String]:
    """The fixtures that none of `texts` names, by the path or by the bare file
    name."""
    var out = List[String]()
    for path in fixtures:
        var found = False
        for text in texts:
            if _mentions(text, path) or _mentions(text, _bare(path)):
                found = True
        if not found:
            out.append(path)
    return out^


def test_fixtures_are_all_listed_in_the_readme() raises:
    """The README of the fixtures names every staged fixture file, so a fixture
    has a row that says where it comes from. It catches a fixture with no
    provenance row."""
    var fixtures = _names()
    assert_true(len(fixtures) > 40, String(len(fixtures)))
    var missing = _unnamed(fixtures, [_read("README.md")])
    assert_equal(len(missing), 0, _join(missing))


def test_an_unnamed_fixture_is_reported() raises:
    """A fixture no text names is reported, once by path and once by bare name,
    and the end of a longer file name is not taken for the name. It catches a
    check that passes everything."""
    var fixtures: List[String] = ["api/read_by_a_test.xml", "api/never_read.xml", "other/ad.xml"]
    var texts: List[String] = [
        'fixture("read_by_a_test.xml") and fixture("broad.xml")',
        'include_str!("../fixtures/other/ad.xml")',
    ]
    var found = _unnamed(fixtures, texts)
    assert_equal(len(found), 1)
    assert_equal(found[0], "api/never_read.xml")
    var longer = _unnamed(["api/ad.xml"], ['fixture("broad.xml")'])
    assert_equal(len(longer), 1)
    assert_equal(longer[0], "api/ad.xml")
    assert_equal(len(_unnamed(["api/ad.xml"], List[String]())), 1)


def test_the_readme_rows_name_staged_files() raises:
    """Every file the README names under `api/` is one of the staged fixtures,
    so a row of the README cannot outlive its file. It catches a README that
    lists a file that is gone."""
    var readme = _read("README.md")
    var staged = _names()
    var named = 0
    var at = readme.find("`api/").or_else(-1)
    while at >= 0:
        var start = at + 1
        var end = readme.find("`", start).or_else(-1)
        assert_true(end > start)
        var path = String(readme[byte=start:end])
        if path != "api/":
            named += 1
            assert_true(path in staged, "the README names " + path + ", which is not staged")
        at = readme.find("`api/", end).or_else(-1)
    assert_equal(named, len(staged))


# -------------------------------------------------------------- placeholders


def _is_digit(b: UInt8) -> Bool:
    return b >= UInt8(ord("0")) and b <= UInt8(ord("9"))


def _is_upper(b: UInt8) -> Bool:
    return b >= UInt8(ord("A")) and b <= UInt8(ord("Z"))


def _joins(b: UInt8) -> Bool:
    """Whether a byte next to a number makes it part of a longer word."""
    return _is_digit(b) or _is_upper(b) or (b >= UInt8(ord("a")) and b <= UInt8(ord("z"))) or b == UInt8(ord("-")) or b == UInt8(ord("."))


def _octet(part: String) -> Int:
    """The value of a part of one to three digits that fits a byte, else -1."""
    if part.byte_length() == 0 or part.byte_length() > 3:
        return -1
    var value = 0
    for b in part.as_bytes():
        if not _is_digit(b):
            return -1
        value = value * 10 + Int(b - UInt8(ord("0")))
    if value > 255:
        return -1
    return value


def _documentation(a: Int, b: Int, c: Int) -> Bool:
    """Whether a.b.c.* lies in 192.0.2.0/24, 198.51.100.0/24 or 203.0.113.0/24."""
    return (a == 192 and b == 0 and c == 2) or (a == 198 and b == 51 and c == 100) or (a == 203 and b == 0 and c == 113)


def _address_fault(run: String, mut faults: List[String]):
    """Adds a fault when `run`, a run of digits and dots, is an IPv4 address
    outside the documentation ranges."""
    var bytes = run.as_bytes()
    var start = 0
    var end = len(bytes)
    while start < end and bytes[start] == UInt8(ord(".")):
        start += 1
    while end > start and bytes[end - 1] == UInt8(ord(".")):
        end -= 1
    var parts = List[String]()
    var current = List[UInt8]()
    for i in range(start, end):
        if bytes[i] == UInt8(ord(".")):
            parts.append(String(unsafe_from_utf8=Span(current)))
            current = List[UInt8]()
        else:
            current.append(bytes[i])
    parts.append(String(unsafe_from_utf8=Span(current)))
    if len(parts) != 4:
        return
    var octets = List[Int]()
    for part in parts:
        var value = _octet(part)
        if value >= 0:
            octets.append(value)
    if len(octets) != 4:
        return
    var address = parts[0] + "." + parts[1] + "." + parts[2] + "." + parts[3]
    if not _documentation(octets[0], octets[1], octets[2]):
        faults.append("address " + address + " is outside the documentation ranges")


def _placeholder_faults(text: String) -> List[String]:
    """What in `text` is not a placeholder: an IPv4 address outside the
    documentation ranges, a twelve-digit number standing alone that is not the
    account id, and an AWS access key id that is not the example one."""
    var faults = List[String]()
    var bytes = text.as_bytes()
    var n = len(bytes)
    var i = 0
    while i < n:
        if _is_digit(bytes[i]) or bytes[i] == UInt8(ord(".")):
            var j = i
            while j < n and (_is_digit(bytes[j]) or bytes[j] == UInt8(ord("."))):
                j += 1
            _address_fault(String(unsafe_from_utf8=bytes[i:j]), faults)
            i = j
        else:
            i += 1
    var start = 0
    while start < n:
        if not _is_digit(bytes[start]):
            start += 1
            continue
        var end = start
        while end < n and _is_digit(bytes[end]):
            end += 1
        var alone = not (start > 0 and _joins(bytes[start - 1])) and not (end < n and _joins(bytes[end]))
        var number = String(unsafe_from_utf8=bytes[start:end])
        if alone and number.byte_length() == 12 and number != _ACCOUNT_ID:
            faults.append("number " + number + " looks like an account id")
        start = end
    var prefixes: List[String] = ["AKIA", "ASIA"]
    for prefix in prefixes:
        var at = text.find(prefix).or_else(-1)
        while at >= 0:
            var key_end = at
            while (
                key_end < n
                and key_end - at < 20
                and (_is_digit(bytes[key_end]) or _is_upper(bytes[key_end]))
            ):
                key_end += 1
            var key = String(unsafe_from_utf8=bytes[at:key_end])
            if key.byte_length() == 20 and key != _ACCESS_KEY_ID:
                faults.append(key + " looks like an access key id")
            at = text.find(prefix, at + 1).or_else(-1)
    return faults^


def test_fixtures_carry_only_placeholder_values() raises:
    """No staged fixture holds an IPv4 address outside the documentation ranges,
    a twelve-digit number other than the placeholder account, or an access key
    id other than the placeholder. It catches a real address, account or key
    pasted in from a capture."""
    var faults = List[String]()
    for name in _names():
        for fault in _placeholder_faults(_read(name)):
            faults.append(name + ": " + fault)
    assert_equal(len(faults), 0, _join(faults))


def test_a_stray_value_is_reported() raises:
    """The check reports an address outside the documentation ranges, a
    twelve-digit account and two access key ids, in that order, and passes the
    placeholders themselves, instance ids of seventeen digits, the zero request
    id and a price with many decimals. It catches a check that finds nothing."""
    var one = _placeholder_faults("<ip>10.1.2.3</ip>")
    assert_equal(len(one), 1)
    assert_equal(one[0], "address 10.1.2.3 is outside the documentation ranges")
    var two = _placeholder_faults("<ip>192.0.3.7</ip>")
    assert_equal(len(two), 1)
    assert_equal(two[0], "address 192.0.3.7 is outside the documentation ranges")
    var account = _placeholder_faults("owner 210987654321 end")
    assert_equal(len(account), 1)
    assert_equal(account[0], "number 210987654321 looks like an account id")
    var keys = _placeholder_faults("key AKIAABCDEFGHIJKLMNOP and ASIAABCDEFGHIJKLMNOP")
    assert_equal(len(keys), 2)
    assert_equal(keys[0], "AKIAABCDEFGHIJKLMNOP looks like an access key id")
    assert_equal(keys[1], "ASIAABCDEFGHIJKLMNOP looks like an access key id")
    var clean = String(
        "192.0.2.5 198.51.100.9 203.0.113.250 arn:aws:iam::123456789012:user/x "
        "AKIAIOSFODNN7EXAMPLE i-00000000000000001 0.123456789012345 "
        "00000000-0000-0000-0000-000000000000 1794483000 2026-11-05T01:01:01Z"
    )
    assert_equal(len(_placeholder_faults(clean)), 0)


def main() raises:
    test_fixtures_are_all_listed_in_the_readme()
    test_an_unnamed_fixture_is_reported()
    test_the_readme_rows_name_staged_files()
    test_fixtures_carry_only_placeholder_values()
    test_a_stray_value_is_reported()
    print("test_fixtures: PASS")
