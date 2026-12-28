# =============================================================================
# test_counters.mojo: the per-rule packet counters of an anchor, parsed from `pfctl -a <anchor> -s rules -vv`.
#
# Ports the tests of crates/js-mac-provision/src/counters.rs, in its order:
# the_listing_has_a_counted_entry_per_expanded_rule,
# packets_are_summed_per_uid_and_per_block_rule,
# pass_rules_and_the_ipv6_and_udp_rules_are_not_counted,
# a_uid_list_in_one_rule_names_each_uid,
# a_rule_without_a_user_or_with_a_bare_user_word_names_no_uid,
# the_rise_is_the_difference_and_never_negative, an_empty_listing_is_no_rules,
# a_rule_without_counters_is_an_error, a_counter_line_without_a_rule_is_an_error,
# a_missing_or_non_numeric_field_names_it,
# read_asks_for_the_anchor_s_rules_with_counters and
# read_reports_a_pfctl_that_would_not_start_or_failed.
#
# The listing is the golden file crates/js-mac-provision/tests/golden/pfctl_sr_vv.txt, which BUCK `test_data`
# stages as `golden/pfctl_sr_vv.txt`.
#
# Tests with no Rust counterpart: every_counters_error_writes_its_whole_message,
# a_signal_ended_pfctl_is_a_failed_read_with_no_code and a_rule_counter_writes_its_rule_and_numbers.
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from js_mac_provision import (
    AnchorName,
    CountersError,
    FakePfctl,
    RuleCounters,
    Which,
    block_packets,
    parse,
    read_counters,
    rise,
)

# The shape of a `-vv` listing of the anchor for the uids 4100 and 4101 and one endpoint, with pf's expansion of the
# lists. Written after pf's documented output, not captured.
comptime _LISTING_FILE = "golden/pfctl_sr_vv.txt"


def _listing() raises -> String:
    return Path(_LISTING_FILE).read_text()


def _counted() raises -> List[RuleCounters]:
    return parse(_listing())


def _parse_error(text: String) -> Optional[CountersError]:
    """Why `text` is not a listing, or empty when it is one."""
    try:
        _ = parse(text)
    except e:
        return Optional[CountersError](e^)
    return None


def _read_error(mut pf: FakePfctl, anchor: AnchorName) -> Optional[CountersError]:
    """Why the counters cannot be read, or empty when they can."""
    try:
        _ = read_counters(pf, "/sbin/pfctl", anchor)
    except e:
        return Optional[CountersError](e^)
    return None


def test_the_listing_has_a_counted_entry_per_expanded_rule() raises:
    """The golden listing parses to 18 rules, the first with its text without the `@0` index and its three counters."""
    var rules = _counted()
    assert_equal(len(rules), 18)
    assert_equal(
        rules[0].rule,
        "block return out quick inet proto tcp from any to 169.254.0.0/16 user = 4100",
    )
    assert_equal(rules[0].evaluations, 4)
    assert_equal(rules[0].packets, 3)
    assert_equal(rules[0].bytes, 180)
    assert_equal(rules[1].packets, 0)


def test_packets_are_summed_per_uid_and_per_block_rule() raises:
    """Packets are summed for one uid and one block rule, and a uid the listing does not name has none."""
    var rules = _counted()
    assert_equal(block_packets(rules, 4100, Which.LINK_LOCAL), 3)
    assert_equal(block_packets(rules, 4101, Which.LINK_LOCAL), 0)
    assert_equal(block_packets(rules, 4100, Which.CATCH_ALL), 0)
    assert_equal(block_packets(rules, 4101, Which.CATCH_ALL), 2)
    assert_equal(block_packets(rules, 4200, Which.CATCH_ALL), 0)


def test_pass_rules_and_the_ipv6_and_udp_rules_are_not_counted() raises:
    """With 7 packets on every rule, only the TCP block rules count: the link-local one and the one TCP catch-all
    rule of the uid answer, and no pass, IPv6 or UDP rule adds to them."""
    var rules = _counted()
    for i in range(len(rules)):
        rules[i].packets = 7
    # Only the two TCP catch-all rules (one per uid) answer for the catch-all.
    assert_equal(block_packets(rules, 4100, Which.CATCH_ALL), 7)
    assert_equal(block_packets(rules, 4100, Which.LINK_LOCAL), 7)


def test_a_uid_list_in_one_rule_names_each_uid() raises:
    """A `user { 4100 4101, 4102 }` clause names each uid it lists, and `user 4100` names one."""
    var rules = parse(
        "@0 block return out quick proto { tcp udp } all user { 4100 4101, 4102 }\n"
        + "  [ Evaluations: 1 Packets: 5 Bytes: 1 States: 0 ]\n"
    )
    assert_equal(block_packets(rules, 4101, Which.CATCH_ALL), 5)
    assert_equal(block_packets(rules, 4102, Which.CATCH_ALL), 5)
    assert_equal(block_packets(rules, 4103, Which.CATCH_ALL), 0)
    # `user` without the equals sign.
    var plain = parse(
        "@0 block return out quick proto tcp all user 4100\n  [ Evaluations: 1 Packets: 2 Bytes: 1 States: 0 ]\n"
    )
    assert_equal(block_packets(plain, 4100, Which.CATCH_ALL), 2)


def test_a_rule_without_a_user_or_with_a_bare_user_word_names_no_uid() raises:
    """A rule with no `user` clause, or `user` with nothing after it, names no uid."""
    var rules = parse(
        "@0 block return out quick proto tcp all\n  [ Evaluations: 1 Packets: 9 Bytes: 1 States: 0 ]\n"
        + "@1 block return out quick proto tcp all user\n  [ Evaluations: 1 Packets: 9 Bytes: 1 States: 0 ]\n"
    )
    assert_equal(block_packets(rules, 0, Which.CATCH_ALL), 0)


def test_the_rise_is_the_difference_and_never_negative() raises:
    """The rise is how many more packets matched, and 0 when fewer did."""
    var before = _counted()
    var after = _counted()
    after[0].packets += 4
    assert_equal(rise(before, after, 4100, Which.LINK_LOCAL), 4)
    assert_equal(rise(before, after, 4100, Which.CATCH_ALL), 0)
    assert_equal(rise(after, before, 4100, Which.LINK_LOCAL), 0)


def test_an_empty_listing_is_no_rules() raises:
    """An empty listing, and the notice pf prints with no rules, are no rules."""
    assert_equal(len(parse("")), 0)
    assert_equal(len(parse("No ALTQ support in kernel\n")), 0)


def test_a_rule_without_counters_is_an_error() raises:
    """A rule line followed by another rule line, or by the end, is `NO_COUNTERS` and names the rule."""
    var two = "@0 block all\n@1 pass all\n  [ Evaluations: 1 Packets: 0 Bytes: 0 States: 0 ]\n"
    assert_true(_parse_error(two).value().copy() == CountersError.no_counters("block all"))
    assert_true(_parse_error("@0 block all\n").value().copy() == CountersError.no_counters("block all"))


def test_a_counter_line_without_a_rule_is_an_error() raises:
    """A counter line before any rule line is `ORPHAN` and names the line."""
    var line = "[ Evaluations: 1 Packets: 0 Bytes: 0 States: 0 ]"
    assert_true(_parse_error(line).value().copy() == CountersError.orphan(line))
    # A second counter line after one rule has no rule of its own either.
    var twice = "@0 block all\n" + line + "\n" + line + "\n"
    assert_true(_parse_error(twice).value().copy() == CountersError.orphan(line))


def test_a_missing_or_non_numeric_field_names_it() raises:
    """A counter line without `Bytes:`, with `Packets: many`, or cut after `Bytes:` is `BAD_FIELD` and names the
    field."""
    var no_bytes = "@0 block all\n  [ Evaluations: 1 Packets: 0 States: 0 ]\n"
    var err = _parse_error(no_bytes).value().copy()
    assert_equal(err.kind, CountersError.BAD_FIELD)
    assert_equal(err.field, "Bytes:")
    var junk = "@0 block all\n  [ Evaluations: 1 Packets: many Bytes: 0 States: 0 ]\n"
    err = _parse_error(junk).value().copy()
    assert_equal(err.kind, CountersError.BAD_FIELD)
    assert_equal(err.field, "Packets:")
    var cut = "@0 block all\n  [ Evaluations: 1 Packets: 0 Bytes:"
    err = _parse_error(cut).value().copy()
    assert_equal(err.kind, CountersError.BAD_FIELD)
    assert_equal(err.field, "Bytes:")
    # A number past 64 bits is not a number.
    var huge = "@0 block all\n  [ Evaluations: 99999999999999999999 Packets: 0 Bytes: 0 States: 0 ]\n"
    err = _parse_error(huge).value().copy()
    assert_equal(err.field, "Evaluations:")


def test_read_asks_for_the_anchor_s_rules_with_counters() raises:
    """`read` asks `pfctl` for the anchor's rules with counters, naming the program, and parses what it prints."""
    var pf = FakePfctl("/unused")
    pf.counters = _listing()
    var anchor = AnchorName.new("com.apple/js-test")
    var rules = read_counters(pf, "/sbin/pfctl", anchor)
    assert_equal(len(rules), 18)
    assert_equal(len(pf.calls), 1)
    assert_equal(pf.calls[0], "-a com.apple/js-test -s rules -vv")
    assert_equal(pf.programs[0], "/sbin/pfctl")


def test_read_reports_a_pfctl_that_would_not_start_or_failed() raises:
    """A `pfctl` that cannot start is `RUN`, naming why; one that exits 1 is `FAILED` with its code."""
    var anchor = AnchorName.new("com.apple/js-test")
    var absent = FakePfctl("/unused")
    absent.fail_at = 0
    absent.fail_not_started = True
    var run = _read_error(absent, anchor).value().copy()
    assert_equal(run.kind, CountersError.RUN)
    assert_equal(String(run), "could not run pfctl: no pfctl")
    var failing = FakePfctl("/unused")
    failing.fail_at = 0
    var failed = _read_error(failing, anchor).value().copy()
    assert_equal(failed.kind, CountersError.FAILED)
    assert_equal(String(failed), "pfctl -s rules -vv failed (exit Some(1)): pfctl: nope")


def test_a_signal_ended_pfctl_is_a_failed_read_with_no_code() raises:
    """A `pfctl` that a signal ended is a failed read with no exit code, and its message says so."""
    var anchor = AnchorName.new("com.apple/js-test")
    var pf = FakePfctl("/unused")
    pf.fail_at = 0
    pf.fail_signal = True
    var failed = _read_error(pf, anchor).value().copy()
    assert_equal(failed.kind, CountersError.FAILED)
    assert_false(Bool(failed.code))
    assert_equal(String(failed), "pfctl -s rules -vv failed (exit None): pfctl: killed")
    assert_false(failed == CountersError.failed(Optional[Int](1), "pfctl: killed"))
    assert_true(failed == CountersError.failed(Optional[Int](), "pfctl: killed"))
    assert_false(failed == CountersError.failed(Optional[Int](), "other"))


def test_every_counters_error_writes_its_whole_message() raises:
    """Each error of reading the counters writes its message, byte for byte."""
    assert_equal(String(CountersError.run("no pfctl")), "could not run pfctl: no pfctl")
    assert_equal(
        String(CountersError.no_counters("block all")),
        "no counter line after the rule `block all`",
    )
    assert_equal(
        String(CountersError.orphan("[ Evaluations: 1 ]")),
        "a counter line with no rule before it: `[ Evaluations: 1 ]`",
    )
    assert_equal(
        String(CountersError.bad_field("Bytes:", "[ Evaluations: 1 ]")),
        "no number for `Bytes:` in `[ Evaluations: 1 ]`",
    )
    assert_true(CountersError.run("a") != CountersError.run("b"))


def test_a_rule_counter_writes_its_rule_and_numbers() raises:
    """A counted rule writes its rule quoted and its three numbers, and equals one with the same parts."""
    var rule = RuleCounters("block all", 4, 3, 180)
    assert_equal(String(rule), '"block all" (evaluations 4, packets 3, bytes 180)')
    assert_true(rule == RuleCounters("block all", 4, 3, 180))
    assert_true(rule != RuleCounters("block all", 4, 3, 181))
    assert_true(rule != RuleCounters("block all", 5, 3, 180))
    assert_true(rule != RuleCounters("block all", 4, 4, 180))
    assert_true(rule != RuleCounters("pass all", 4, 3, 180))


def main() raises:
    test_the_listing_has_a_counted_entry_per_expanded_rule()
    test_packets_are_summed_per_uid_and_per_block_rule()
    test_pass_rules_and_the_ipv6_and_udp_rules_are_not_counted()
    test_a_uid_list_in_one_rule_names_each_uid()
    test_a_rule_without_a_user_or_with_a_bare_user_word_names_no_uid()
    test_the_rise_is_the_difference_and_never_negative()
    test_an_empty_listing_is_no_rules()
    test_a_rule_without_counters_is_an_error()
    test_a_counter_line_without_a_rule_is_an_error()
    test_a_missing_or_non_numeric_field_names_it()
    test_read_asks_for_the_anchor_s_rules_with_counters()
    test_read_reports_a_pfctl_that_would_not_start_or_failed()
    test_a_signal_ended_pfctl_is_a_failed_read_with_no_code()
    test_every_counters_error_writes_its_whole_message()
    test_a_rule_counter_writes_its_rule_and_numbers()
    print("test_counters: PASS")
