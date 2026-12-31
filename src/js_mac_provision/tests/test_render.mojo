# =============================================================================
# test_render.mojo: the text of the anchor.
#
# Ports the tests of crates/js-mac-provision/src/render.rs, in its order:
# two_endpoints_render_to_this_exact_anchor, no_endpoint_leaves_only_loopback,
# one_uid_renders_a_plain_user,
# the_order_and_repeats_of_the_endpoints_do_not_change_the_text,
# the_metadata_range_is_refused_before_any_pass_and_the_default_comes_last,
# every_rule_is_quick_and_bound_to_the_uid_range,
# no_rule_uses_the_colon_range_that_macos_pf_rejects and
# the_text_ends_with_one_newline.
#
# Tests with no Rust counterpart: the three golden files of the anchor of
# fixture policies (crates/js-mac-provision/tests/golden/anchor-*.pf, which
# the Rust test crates/js-mac-provision/tests/anchor_golden.rs holds to the
# Rust renderer, and BUCK `test_data` stages here), the pf anchor text the
# step J35 names: the_anchor_of_two_endpoints_is_the_golden_file,
# the_anchor_of_no_endpoint_is_the_golden_file and
# the_anchor_of_one_uid_is_the_golden_file.
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from js_mac_provision import AnchorName, Endpoint, LINK_LOCAL, UidRange, render


def _anchor() raises -> AnchorName:
    return AnchorName.new("com.apple/com.komira.js.pool")


def _eps(list: List[String]) raises -> List[Endpoint]:
    var out = List[Endpoint]()
    for i in range(len(list)):
        out.append(Endpoint.parse(list[i]))
    return out^


def _rules(text: String) -> List[String]:
    """The lines of `text` that are not comments."""
    var out = List[String]()
    var start = 0
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == 10:
            var line = String(unsafe_from_utf8=bytes[start:i])
            start = i + 1
            if not line.startswith("#"):
                out.append(line^)
    return out^


def _golden(name: String) raises -> String:
    """The golden file `name`, staged under `golden/` by BUCK."""
    return Path("golden/" + name).read_text()


def test_two_endpoints_render_to_this_exact_anchor() raises:
    """Two endpoints give this anchor, byte for byte: link-local refused, loopback passed, one pass per endpoint
    sorted, IPv6 refused, the rest refused."""
    var text = render(
        UidRange.new(600, 3),
        _eps(["192.0.2.10:443", "198.51.100.7:8443"]),
        _anchor(),
    )
    var golden = String("# js-mac-provision: egress of pool uids 600-602 (anchor com.apple/com.komira.js.pool). Generated; do not edit.\n")
    golden += "block return out quick inet proto { tcp, udp } from any to 169.254.0.0/16 user { 600, 601, 602 }\n"
    golden += "pass out quick on lo0 inet proto { tcp, udp } from 127.0.0.0/8 to 127.0.0.0/8 user { 600, 601, 602 } keep state\n"
    golden += "pass out quick inet proto tcp from any to 192.0.2.10 port 443 user { 600, 601, 602 } keep state\n"
    golden += "pass out quick inet proto tcp from any to 198.51.100.7 port 8443 user { 600, 601, 602 } keep state\n"
    golden += "block return out quick inet6 proto { tcp, udp } from any to any user { 600, 601, 602 }\n"
    golden += "block return out quick proto { tcp, udp } from any to any user { 600, 601, 602 }\n"
    assert_equal(text, golden)


def test_no_endpoint_leaves_only_loopback() raises:
    """With no endpoint the anchor passes loopback and refuses everything else."""
    var text = render(UidRange.new(600, 3), List[Endpoint](), _anchor())
    var golden = String("# js-mac-provision: egress of pool uids 600-602 (anchor com.apple/com.komira.js.pool). Generated; do not edit.\n")
    golden += "block return out quick inet proto { tcp, udp } from any to 169.254.0.0/16 user { 600, 601, 602 }\n"
    golden += "pass out quick on lo0 inet proto { tcp, udp } from 127.0.0.0/8 to 127.0.0.0/8 user { 600, 601, 602 } keep state\n"
    golden += "block return out quick inet6 proto { tcp, udp } from any to any user { 600, 601, 602 }\n"
    golden += "block return out quick proto { tcp, udp } from any to any user { 600, 601, 602 }\n"
    assert_equal(text, golden)


def test_one_uid_renders_a_plain_user() raises:
    """One uid is written as `user 701`, never as a range."""
    var text = render(UidRange.new(701, 1), _eps(["192.0.2.10:443"]), AnchorName.new("a"))
    assert_true(text.find("# js-mac-provision: egress of pool uids 701-701 (anchor a).").or_else(-1) >= 0)
    var rules = _rules(text)
    assert_equal(len(rules), 5)
    for i in range(len(rules)):
        assert_true(rules[i].endswith(" user 701") or rules[i].endswith(" user 701 keep state"), rules[i])
    assert_equal(text.find("701:701").or_else(-1), -1)


def test_the_order_and_repeats_of_the_endpoints_do_not_change_the_text() raises:
    """The same endpoints in another order, with repeats, give the same text, sorted by address then port."""
    var uids = UidRange.new(600, 10)
    var a = render(uids, _eps(["198.51.100.7:443", "192.0.2.10:8443", "192.0.2.10:443"]), _anchor())
    var b = render(
        uids,
        _eps(["192.0.2.10:443", "192.0.2.10:443", "192.0.2.10:8443", "198.51.100.7:443"]),
        _anchor(),
    )
    assert_equal(a, b)
    var ports = List[String]()
    var rules = _rules(a)
    for i in range(len(rules)):
        if rules[i].find(" port ").or_else(-1) >= 0:
            ports.append(rules[i])
    assert_equal(len(ports), 3)
    assert_true(ports[0].find("192.0.2.10 port 443").or_else(-1) >= 0)
    assert_true(ports[1].find("192.0.2.10 port 8443").or_else(-1) >= 0)
    assert_true(ports[2].find("198.51.100.7 port 443").or_else(-1) >= 0)


def test_the_metadata_range_is_refused_before_any_pass_and_the_default_comes_last() raises:
    """The link-local block comes before the first pass, and the refusal of everything else is the last rule."""
    var text = render(UidRange.new(600, 3), _eps(["192.0.2.10:443"]), _anchor())
    var rules = _rules(text)
    var first_pass = -1
    var link_local = -1
    for i in range(len(rules)):
        if first_pass < 0 and rules[i].startswith("pass"):
            first_pass = i
        if link_local < 0 and rules[i].find(LINK_LOCAL).or_else(-1) >= 0:
            link_local = i
    assert_true(link_local >= 0)
    assert_true(link_local < first_pass)
    assert_true(rules[link_local].startswith("block return out quick"))
    var last = rules[len(rules) - 1]
    assert_true(last.startswith("block return out quick proto"))
    assert_true(last.find("from any to any").or_else(-1) >= 0)


def test_every_rule_is_quick_and_bound_to_the_uid_range() raises:
    """Every rule is `quick` and names the whole uid list."""
    var text = render(UidRange.new(600, 3), _eps(["192.0.2.10:443"]), _anchor())
    var rules = _rules(text)
    assert_equal(len(rules), 5)
    for i in range(len(rules)):
        assert_true(rules[i].find(" out quick ").or_else(-1) >= 0, rules[i])
        assert_true(rules[i].find(" user { 600, 601, 602 }").or_else(-1) >= 0, rules[i])


def test_no_rule_uses_the_colon_range_that_macos_pf_rejects() raises:
    """No rule writes its uids with a colon, whatever the size of the range."""
    var counts: List[UInt32] = [1, 2, 10]
    for c in range(len(counts)):
        var text = render(UidRange.new(4100, counts[c]), _eps(["192.0.2.10:443"]), _anchor())
        var rules = _rules(text)
        for i in range(len(rules)):
            var at = rules[i].find(" user ").or_else(-1)
            assert_true(at >= 0, rules[i])
            assert_equal(String(rules[i][byte=at:]).find(":").or_else(-1), -1)


def test_the_text_ends_with_one_newline() raises:
    """The text ends with one newline and no blank line."""
    var text = render(UidRange.new(600, 2), List[Endpoint](), _anchor())
    assert_true(text.endswith("{ 600, 601 }\n"))
    assert_false(text.endswith("\n\n"))


def test_the_anchor_of_two_endpoints_is_the_golden_file() raises:
    """The anchor of the pool 600-602 and two endpoints (given out of order) is the golden file the Rust renderer
    is held to."""
    var text = render(
        UidRange.new(600, 3),
        _eps(["198.51.100.7:8443", "192.0.2.10:443"]),
        _anchor(),
    )
    assert_equal(text, _golden("anchor-two-endpoints.pf"))


def test_the_anchor_of_no_endpoint_is_the_golden_file() raises:
    """The anchor of the pool 600-602 and no endpoint is the golden file."""
    var text = render(UidRange.new(600, 3), List[Endpoint](), _anchor())
    assert_equal(text, _golden("anchor-no-endpoint.pf"))


def test_the_anchor_of_one_uid_is_the_golden_file() raises:
    """The anchor of the one uid 701 and one endpoint, under the anchor name `a`, is the golden file."""
    var text = render(UidRange.new(701, 1), _eps(["192.0.2.10:443"]), AnchorName.new("a"))
    assert_equal(text, _golden("anchor-one-uid.pf"))


def main() raises:
    test_two_endpoints_render_to_this_exact_anchor()
    test_no_endpoint_leaves_only_loopback()
    test_one_uid_renders_a_plain_user()
    test_the_order_and_repeats_of_the_endpoints_do_not_change_the_text()
    test_the_metadata_range_is_refused_before_any_pass_and_the_default_comes_last()
    test_every_rule_is_quick_and_bound_to_the_uid_range()
    test_no_rule_uses_the_colon_range_that_macos_pf_rejects()
    test_the_text_ends_with_one_newline()
    test_the_anchor_of_two_endpoints_is_the_golden_file()
    test_the_anchor_of_no_endpoint_is_the_golden_file()
    test_the_anchor_of_one_uid_is_the_golden_file()
    print("test_render: PASS")
