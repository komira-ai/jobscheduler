# =============================================================================
# test_fixtures_account.mojo: the fixture files of the launch, the firewall
# rulesets, the ssh keys and the host preparation: what they carry and what
# they must not carry.
#
# The port of ruleset_and_key_fixtures_carry_the_documented_fields and the
# launch part of launch_and_terminate_fixtures_carry_the_documented_fields
# (crates/js-provider-lambdalabs/tests/http/fixtures.rs), and of the directory
# checks of tests/fixtures_parse/directory.rs for the files this step adds
# (the_readme_has_a_row_for_every_fixture, fixtures_carry_only_placeholder_
# values), as test_fixtures.mojo does for the other twenty-two. A test cannot
# list a directory of staged files, so the names are written here. The one
# odd string the files may carry is the private-key canary of
# ssh_key_generated.json, which is not a key, and no other file may carry any
# part of a private key.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

comptime _DIR: String = "src/js_provider_lambdalabs/tests/fixtures/"
# The one account id the fixtures may carry.
comptime _ACCOUNT_ID = "123456789012"
# The one access key id the fixtures may carry.
comptime _ACCESS_KEY_ID = "AKIAIOSFODNN7EXAMPLE"


def _names() -> List[String]:
    """The fixture files this step adds, which the BUCK file stages."""
    return [
        "firewall_ruleset.json",
        "firewall_rulesets.json",
        "host_prep_default.txt",
        "host_prep_small_disk.txt",
        "launch.json",
        "ssh_key_generated.json",
        "ssh_keys.json",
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


def test_the_readme_has_a_row_for_every_new_fixture() raises:
    """The README of the fixtures names each file this step adds, as a whole
    name."""
    var missing = _unnamed(_names(), [_read("README.md")])
    assert_equal(len(missing), 0, _join(missing))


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


def test_the_new_fixtures_carry_only_placeholder_values() raises:
    """No new fixture holds an address outside the documentation ranges (the
    `0.0.0.0/0` source of a firewall rule apart), a twelve-digit number that is
    not the example account, or an access key id other than the example
    one."""
    var faults = List[String]()
    for name in _names():
        for fault in _placeholder_faults(_read(name)):
            faults.append(name + ": " + fault)
    assert_equal(len(faults), 0, _join(faults))


def test_the_placeholder_check_reports_what_is_not_a_placeholder() raises:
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
    assert_equal(len(_placeholder_faults("192.0.2.1 0.0.0.0/0 123456789012 000000000001 AKIAIOSFODNN7EXAMPLE")), 0)


def test_only_the_generated_key_fixture_holds_a_private_half_and_it_is_a_canary() raises:
    """The made key's private half is the canary string, not a key; no other
    new fixture carries a private key header or the canary."""
    var generated = _json("ssh_key_generated.json").get("data").get("private_key").as_string()
    assert_true(generated.find("PRIVATE-CANARY").or_else(-1) >= 0)
    for name in _names():
        if name == "ssh_key_generated.json":
            continue
        assert_equal(_read(name).find("PRIVATE KEY").or_else(-1), -1, name)
        assert_equal(_read(name).find("PRIVATE-CANARY").or_else(-1), -1, name)


def _require(object: JsonValue, keys: List[String], what: String) raises:
    for key in keys:
        assert_true(object.has(key), what + " lacks the required field " + key)


def test_ruleset_and_key_fixtures_carry_the_documented_fields() raises:
    """Every ruleset, made or listed, carries id, name, region, rules, created
    and instance_ids; every key carries id, name and public key; the made key
    carries its private half too."""
    var ruleset_keys: List[String] = ["id", "name", "region", "rules", "created", "instance_ids"]
    var listed = _json("firewall_rulesets.json").get("data")
    assert_true(listed.is_array())
    assert_equal(listed.array_len(), 2)
    for i in range(listed.array_len()):
        _require(listed.element_at(i), ruleset_keys, "ruleset")
    _require(_json("firewall_ruleset.json").get("data"), ruleset_keys, "ruleset")
    var key_keys: List[String] = ["id", "name", "public_key"]
    var keys = _json("ssh_keys.json").get("data")
    assert_true(keys.is_array())
    assert_equal(keys.array_len(), 2)
    for i in range(keys.array_len()):
        _require(keys.element_at(i), key_keys, "ssh key")
    _require(_json("ssh_key_generated.json").get("data"), ["id", "name", "public_key", "private_key"], "generated ssh key")


def test_launch_fixture_carries_the_documented_fields() raises:
    """The launch answer holds a list of instance ids, each 32 lower-case hex
    digits."""
    var ids = _json("launch.json").get("data").get("instance_ids")
    assert_true(ids.is_array())
    assert_equal(ids.array_len(), 1)
    var id = ids.element_at(0).as_string()
    assert_equal(id.byte_length(), 32)
    for b in id.as_bytes():
        assert_true((b >= UInt8(ord("0")) and b <= UInt8(ord("9"))) or (b >= UInt8(ord("a")) and b <= UInt8(ord("f"))), id)


def main() raises:
    test_the_readme_has_a_row_for_every_new_fixture()
    test_the_new_fixtures_carry_only_placeholder_values()
    test_the_placeholder_check_reports_what_is_not_a_placeholder()
    test_only_the_generated_key_fixture_holds_a_private_half_and_it_is_a_canary()
    test_ruleset_and_key_fixtures_carry_the_documented_fields()
    test_launch_fixture_carries_the_documented_fields()
    print("test_fixtures_account: PASS")
