# =============================================================================
# test_profile_order.mojo: the order of the sections of a profile, the mount
# rules, the floor and what a narrowing adds.
#
# Ports these tests of crates/js-mac-pool/tests/profile.rs, in its order:
# every_profile_denies_mounting_right_before_the_process_info_lines,
# a_narrowing_keeps_local_mounts_and_its_denies_get_mount_denies,
# the_mount_denies_follow_the_mount_grant, the_floor_is_last_in_every_profile,
# a_narrowing_with_no_level_keeps_the_level,
# a_narrowing_adds_denies_and_protections_without_repeating_existing_ones,
# a_request_over_the_cap_gets_the_cap and
# dropping_the_user_folder_grant_leaves_the_run_directory_and_dev.
#
# Differences from the Rust tests: Rust's `str::matches(..).count()` is
# `count_of`, and the nets of a loop are listed by `every_net`.
#
# Tests with no Rust counterpart: the_floor_text_is_the_ten_lines_of_the_floor.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import Narrowing, Net, Policy, Profile
from js_mac_pool.testing import (
    FLOOR_TEXT,
    bare_layout,
    caps,
    count_of,
    golden,
    layout,
    lines_of,
    path,
    ports,
    position_of,
    text_of,
    u16s,
)


def _every_net() raises -> List[Net]:
    var nets = List[Net]()
    nets.append(Net.off())
    nets.append(Net.with_ports(ports(u16s(1))))
    nets.append(Net.loopback())
    nets.append(Net.loopback_unix())
    nets.append(Net.remote(ports(u16s(443))))
    nets.append(Net.on())
    return nets^


def test_every_profile_denies_mounting_right_before_the_process_info_lines() raises:
    var deny = "(deny file-mount)\n(deny process-info* (target others))\n"
    var nets = _every_net()
    assert_false("file-mount" in FLOOR_TEXT)
    for n in range(len(nets)):
        for pass_ in range(2):
            var local = pass_ == 1
            var policy = Policy.base(layout(), caps(nets[n].copy()))
            if local:
                policy = policy.with_local_mounts()
            var text = text_of(policy)
            var name = String(nets[n])
            assert_equal(count_of(text, "(deny file-mount)\n"), 1, name)
            var want = 1
            if local:
                want = 6
            assert_equal(count_of(text, "file-mount"), want, name)
            if local:
                var from_at = text.find("(deny file-mount)\n").or_else(-1)
                var to_at = text.find("(deny process-info*").or_else(-1)
                var between = lines_of(String(text[byte=from_at:to_at]))
                assert_true(between[0] == "(deny file-mount)", name)
                assert_true(between[1].startswith("(allow"), name)
                for i in range(len(between)):
                    assert_true("file-mount" in between[i], name + ": " + between[i])
            else:
                assert_true(deny in text, name)


def test_a_narrowing_keeps_local_mounts_and_its_denies_get_mount_denies() raises:
    var after_narrowing = Narrowing()
    after_narrowing.net = Optional[Net](Net.off())
    after_narrowing.deny_read.append(path("/Volumes/work/secret"))
    after_narrowing.protect.append(path("/Volumes/work/other"))
    var before_narrowing = Narrowing()
    before_narrowing.net = Optional[Net](Net.off())
    before_narrowing.deny_read.append(path("/Volumes/work/secret"))
    before_narrowing.protect.append(path("/Volumes/work/other"))
    var after = Policy.base(layout(), caps(Net.loopback_unix())).with_local_mounts().narrowed(after_narrowing^)
    var before = Policy.base(layout(), caps(Net.loopback_unix())).narrowed(before_narrowing^).with_local_mounts()
    assert_true(after == before)
    assert_true(after.net() == Net.off())
    var text = text_of(after)
    var rules = List[String]()
    rules.append('(allow file-mount (subpath (param "RUN")))')
    rules.append('(deny file-mount (literal (param "RUN")))')
    rules.append('(deny file-mount (subpath (param "RD_0")))')
    rules.append('(deny file-mount (subpath (param "RD_1")))')
    rules.append('(deny file-mount (subpath (param "RD_2")))')
    rules.append('(deny file-mount (subpath (param "IN_0")))')
    rules.append('(deny file-mount (subpath (param "IN_1")))')
    for i in range(len(rules)):
        assert_equal(count_of(text, rules[i]), 1, rules[i] + ":\n" + text)


def test_the_mount_denies_follow_the_mount_grant() raises:
    var nets = List[Net]()
    nets.append(Net.off())
    nets.append(Net.loopback_unix())
    nets.append(Net.remote(ports(u16s(443))))
    nets.append(Net.on())
    for n in range(len(nets)):
        var text = text_of(Policy.base(layout(), caps(nets[n].copy())).with_local_mounts())
        var lines = lines_of(text)
        var grant = position_of(lines, '(allow file-mount (subpath (param "RUN")))')
        assert_true(grant >= 0)
        var denies = List[Int]()
        for i in range(len(lines)):
            if lines[i].startswith("(deny file-mount ("):
                denies.append(i)
        assert_equal(len(denies), 4, String(nets[n]) + ":\n" + text)
        for d in range(len(denies)):
            assert_true(denies[d] > grant, String(nets[n]) + ":\n" + text)


def test_the_floor_is_last_in_every_profile() raises:
    var nets = List[Net]()
    nets.append(Net.off())
    nets.append(Net.with_ports(ports(u16s(1))))
    nets.append(Net.with_ports(ports(u16s(1, 2, 3))))
    nets.append(Net.loopback())
    nets.append(Net.loopback_unix())
    nets.append(Net.remote(ports(u16s(443))))
    nets.append(Net.on())
    for n in range(len(nets)):
        for drop in range(2):
            for full in range(2):
                var base = bare_layout()
                if full == 1:
                    base = layout()
                var narrowing = Narrowing()
                narrowing.drop_uid_entry = drop == 1
                narrowing.protect.append(path("/Volumes/work/other"))
                narrowing.deny_read.append(path("/Volumes/work/secret"))
                var policy = Policy.base(base^, caps(nets[n].copy())).narrowed(narrowing^)
                var text = text_of(policy)
                assert_true(text.endswith(FLOOR_TEXT), String(nets[n]) + ":\n" + text)
                assert_equal(count_of(text, "(deny mach-register)"), 1)


def test_a_narrowing_with_no_level_keeps_the_level() raises:
    var policy = Policy.base(layout(), caps(Net.loopback()))
    var same = policy.narrowed(Narrowing())
    assert_true(same == policy)


def test_a_narrowing_adds_denies_and_protections_without_repeating_existing_ones() raises:
    var policy = Policy.base(layout(), caps(Net.off()))
    var narrowing = Narrowing()
    narrowing.protect.append(path("/Volumes/work/slot1/run/in"))
    narrowing.protect.append(path("/Volumes/work/slot1/run/ro"))
    narrowing.deny_read.append(path("/Users/Shared"))
    var narrowed = policy.narrowed(narrowing^)
    var profile = Profile.for_policy(narrowed)
    var names = String()
    for i in range(len(profile.params())):
        if i > 0:
            names += ","
        names += profile.params()[i].name
    assert_equal(names, "RUN,UENTRY,RD_0,RD_1,RD_2,IN_0,IN_1")
    assert_true('(deny file-read* (subpath (param "RD_1")))' in profile.text())


def test_a_request_over_the_cap_gets_the_cap() raises:
    var policy = Policy.base(layout(), caps(Net.loopback()))
    var narrowing = Narrowing()
    narrowing.net = Optional[Net](Net.on())
    var asked = policy.narrowed(narrowing^)
    assert_equal(text_of(asked), golden("open_loopback.sb"))


def test_dropping_the_user_folder_grant_leaves_the_run_directory_and_dev() raises:
    var policy = Policy.base(bare_layout(), caps(Net.off()))
    var narrowing = Narrowing()
    narrowing.drop_uid_entry = True
    var text = text_of(policy.narrowed(narrowing^))
    assert_true(
        '(allow file-write* (subpath (param "RUN")) (literal "/dev/null") (subpath "/dev/fd"))' in text
    )
    assert_false("UENTRY" in text)


def test_the_floor_text_is_the_ten_lines_of_the_floor() raises:
    var lines = lines_of(FLOOR_TEXT)
    assert_equal(len(lines), 10)
    assert_equal(lines[0], "(deny mach-register)")
    assert_equal(lines[9], '(deny network-outbound (literal "/private/var/run/usbmuxd"))')
    assert_true(FLOOR_TEXT.endswith("\n"))


def main() raises:
    test_every_profile_denies_mounting_right_before_the_process_info_lines()
    test_a_narrowing_keeps_local_mounts_and_its_denies_get_mount_denies()
    test_the_mount_denies_follow_the_mount_grant()
    test_the_floor_is_last_in_every_profile()
    test_a_narrowing_with_no_level_keeps_the_level()
    test_a_narrowing_adds_denies_and_protections_without_repeating_existing_ones()
    test_a_request_over_the_cap_gets_the_cap()
    test_dropping_the_user_folder_grant_leaves_the_run_directory_and_dev()
    test_the_floor_text_is_the_ten_lines_of_the_floor()
    print("test_profile_order: PASS")
