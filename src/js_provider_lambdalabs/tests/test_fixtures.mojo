# =============================================================================
# test_fixtures.mojo: the fixture files this package reads: what they carry and
# what they must not carry.
#
# The port of the honesty tests of crates/js-provider-lambdalabs/tests/
# fixtures_parse/directory.rs (the_readme_has_a_row_for_every_fixture,
# fixtures_carry_only_placeholder_values,
# text_with_a_real_looking_address_account_or_key_is_reported) over the files
# the BUCK file stages, and of crates/js-provider-lambdalabs/tests/http/
# fixtures.rs (instance_fixtures_carry_the_required_fields, the terminate part
# of launch_and_terminate_fixtures_carry_the_documented_fields,
# type_fixtures_carry_the_required_fields_except_the_sparse_row_made_on_purpose,
# error_fixtures_carry_code_and_message). A test cannot list a directory of
# staged files, so the names of the staged files are written here, and the
# README row check holds each of them against the README, which is staged too.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

comptime _DIR: String = "src/js_provider_lambdalabs/tests/fixtures/"
# The one account id the fixtures may carry.
comptime _ACCOUNT_ID = "123456789012"
# The one access key id the fixtures may carry.
comptime _ACCESS_KEY_ID = "AKIAIOSFODNN7EXAMPLE"


def _names() -> List[String]:
    """The fixture files the BUCK file stages for the tests of this package."""
    return [
        "error_account_inactive.json",
        "error_file_system_in_wrong_region.json",
        "error_forbidden.json",
        "error_insufficient_capacity.json",
        "error_internal.json",
        "error_invalid_address.json",
        "error_invalid_api_key.json",
        "error_invalid_parameters.json",
        "error_not_found.json",
        "error_object_does_not_exist.json",
        "error_provider_unavailable.json",
        "error_quota_exceeded.json",
        "error_rate_limited.json",
        "instance.json",
        "instance_types.json",
        "instance_types_documented.json",
        "instances.json",
        "instances_by_owner.json",
        "instances_empty.json",
        "instances_page_token.json",
        "terminate.json",
        "terminate_none.json",
    ]


def _join(items: List[String]) -> String:
    var out = String("")
    for item in items:
        out += item + "; "
    return out^


def _read(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


def _json(name: String) raises -> JsonValue:
    return parse_json_value(_read(name))


# ------------------------------------------------------------------- README


def _is_word_byte(b: UInt8) -> Bool:
    return (
        (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
        or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
        or b == UInt8(ord("_"))
    )


def _mentions(text: String, name: String) -> Bool:
    """Whether `text` names the file `name` as a whole name, not as the tail of
    a longer one."""
    var bytes = text.as_bytes()
    var at = text.find(name).or_else(-1)
    while at >= 0:
        if at == 0 or not _is_word_byte(bytes[at - 1]):
            return True
        at = text.find(name, at + 1).or_else(-1)
    return False


def _unnamed(names: List[String], texts: List[String]) -> List[String]:
    """The names that none of `texts` mentions."""
    var out = List[String]()
    for name in names:
        var found = False
        for text in texts:
            if _mentions(text, name):
                found = True
        if not found:
            out.append(name)
    return out^


def test_the_readme_has_a_row_for_every_fixture() raises:
    """The README of the fixtures names every staged fixture file."""
    var missing = _unnamed(_names(), [_read("README.md")])
    assert_equal(len(missing), 0, _join(missing))


def test_a_fixture_no_text_names_is_reported() raises:
    """A name is reported when no text mentions it, or only as the tail of a
    longer name."""
    var names: List[String] = ["named.json", "orphan.json"]
    var texts: List[String] = ["pre_named.json and named.json", "x"]
    var found = _unnamed(names, texts)
    assert_equal(len(found), 1)
    assert_equal(found[0], "orphan.json")
    var only_tail = _unnamed(["named.json"], ["xnamed.json"])
    assert_equal(len(only_tail), 1)
    assert_equal(len(_unnamed(["named.json"], List[String]())), 1)


# -------------------------------------------------------------- placeholders


def _is_digit(b: UInt8) -> Bool:
    return b >= UInt8(ord("0")) and b <= UInt8(ord("9"))


def _is_letter(b: UInt8) -> Bool:
    return (b >= UInt8(ord("a")) and b <= UInt8(ord("z"))) or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))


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
    outside the documentation ranges. `0.0.0.0` is the 'any source' network of
    a firewall rule, which names no host."""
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
    if address != "0.0.0.0" and not _documentation(octets[0], octets[1], octets[2]):
        faults.append("address " + address + " is outside the documentation ranges")


def _placeholder_faults(text: String) -> List[String]:
    """What in `text` is not a placeholder: an IPv4 address outside the
    documentation ranges, a twelve-digit number that is not the account id (or
    the counter that ends an instance name, `000000000001`) and an AWS access
    key id that is not the example one."""
    var faults = List[String]()
    var bytes = text.as_bytes()
    var n = len(bytes)
    # Runs of digits and dots: an address is four numbers of at most 255 between dots.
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
    # Maximal runs of digits that no letter touches.
    var start = 0
    while start < n:
        if not _is_digit(bytes[start]):
            start += 1
            continue
        var end = start
        while end < n and _is_digit(bytes[end]):
            end += 1
        var touches = (start > 0 and _is_letter(bytes[start - 1])) or (end < n and _is_letter(bytes[end]))
        var number = String(unsafe_from_utf8=bytes[start:end])
        var allowed = number == _ACCOUNT_ID or number == "000000000001"
        if number.byte_length() == 12 and not touches and not allowed:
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
                and (_is_digit(bytes[key_end]) or (bytes[key_end] >= UInt8(ord("A")) and bytes[key_end] <= UInt8(ord("Z"))))
            ):
                key_end += 1
            var key = String(unsafe_from_utf8=bytes[at:key_end])
            if key.byte_length() == 20 and key != _ACCESS_KEY_ID:
                faults.append(key + " looks like an access key id")
            at = text.find(prefix, at + 1).or_else(-1)
    return faults^


def test_fixtures_carry_only_placeholder_values() raises:
    """No staged fixture holds an address outside the documentation ranges, a
    twelve-digit number that is not the example account, or an access key id
    other than the example one."""
    var faults = List[String]()
    for name in _names():
        for fault in _placeholder_faults(_read(name)):
            faults.append(name + ": " + fault)
    assert_equal(len(faults), 0, _join(faults))


def test_text_with_a_real_looking_address_account_or_key_is_reported() raises:
    """The check reports an address, an account number and two access key ids
    that are not placeholders, in that order, and nothing for the placeholders
    the fixtures use."""
    var bad = (
        "ip 10.0.0.7 and 198.51.101.9, account 210987654321, key AKIAABCDEFGHIJKLMNOP, and ASIAABCDEFGHIJKLMNOP"
    )
    var faults = _placeholder_faults(bad)
    var expected: List[String] = [
        "address 10.0.0.7 is outside the documentation ranges",
        "address 198.51.101.9 is outside the documentation ranges",
        "number 210987654321 looks like an account id",
        "AKIAABCDEFGHIJKLMNOP looks like an access key id",
        "ASIAABCDEFGHIJKLMNOP looks like an access key id",
    ]
    assert_equal(len(faults), len(expected))
    for k in range(len(expected)):
        assert_equal(faults[k], expected[k])
    var good = (
        "192.0.2.1 198.51.100.255 203.0.113.0/24 0.0.0.0/0 123456789012 000000000001 AKIAIOSFODNN7EXAMPLE"
        " js-0123abcd-000000000001 2026-10-20T12:30:45.5Z a1b2c3d4e5f60718293a4b5c6d7e8f90 999.1.1.1 1.2.3"
    )
    assert_equal(len(_placeholder_faults(good)), 0)


# -------------------------------------------------------------------- shapes


def _require(object: JsonValue, keys: List[String], what: String) raises:
    for key in keys:
        assert_true(object.has(key), what + " lacks the required field " + key)


def _instance_keys() -> List[String]:
    """The required fields of an instance in the published API description."""
    return ["id", "status", "ssh_key_names", "file_system_names", "region", "instance_type", "first_healthy", "actions"]


def _type_keys() -> List[String]:
    return ["name", "description", "gpu_description", "price_cents_per_hour", "specs", "architecture"]


def test_instance_fixtures_carry_the_required_fields() raises:
    """Every row of the list fixture, and the one-instance fixture, carries the
    required fields of an instance and of its type; the list has its page
    token member."""
    var list = _json("instances.json")
    assert_true(list.has("page_token"))
    var rows = list.get("data")
    for i in range(rows.array_len()):
        var row = rows.element_at(i)
        _require(row, _instance_keys(), "instance")
        _require(row.get("instance_type"), _type_keys(), "instance type")
    var one = _json("instance.json").get("data")
    _require(one, _instance_keys(), "instance")
    _require(one.get("instance_type"), _type_keys(), "instance type")


def test_terminate_fixtures_carry_the_documented_fields() raises:
    """The terminate fixture lists a terminated instance in full, and the other
    lists nothing."""
    var ended = _json("terminate.json").get("data").get("terminated_instances")
    assert_true(ended.is_array())
    assert_true(ended.array_len() > 0)
    for i in range(ended.array_len()):
        var row = ended.element_at(i)
        _require(row, _instance_keys(), "terminated instance")
        _require(row.get("instance_type"), _type_keys(), "instance type")
    var none = _json("terminate_none.json").get("data").get("terminated_instances")
    assert_true(none.is_array())
    assert_equal(none.array_len(), 0)


def test_type_fixtures_carry_the_required_fields_except_the_sparse_row_made_on_purpose() raises:
    """Every row of the type listing carries its type and, but for the sparse
    row, the regions and the required fields of a type."""
    var types = _json("instance_types.json").get("data")
    assert_true(types.is_object())
    for i in range(types.num_members()):
        var name = types.key_at(i)
        var item = types.get(name)
        assert_true(item.has("instance_type"), name)
        if name != "gpu_odd_arch":
            assert_true(item.has("regions_with_capacity_available"), name)
            _require(item.get("instance_type"), _type_keys(), name)


def test_error_fixtures_carry_code_and_message() raises:
    """Every error fixture carries a code and a message in its error object,
    and the canary words that show a copy of the text."""
    for name in _names():
        if not name.startswith("error_"):
            continue
        var error = _json(name).get("error")
        _require(error, ["code", "message"], name)
        assert_true(_read(name).find("CANARY-MESSAGE-TEXT").or_else(-1) >= 0, name)
        assert_true(_read(name).find("CANARY-SUGGESTION-TEXT").or_else(-1) >= 0, name)


def main() raises:
    test_the_readme_has_a_row_for_every_fixture()
    test_a_fixture_no_text_names_is_reported()
    test_fixtures_carry_only_placeholder_values()
    test_text_with_a_real_looking_address_account_or_key_is_reported()
    test_instance_fixtures_carry_the_required_fields()
    test_terminate_fixtures_carry_the_documented_fields()
    test_type_fixtures_carry_the_required_fields_except_the_sparse_row_made_on_purpose()
    test_error_fixtures_carry_code_and_message()
    print("test_fixtures: PASS")
