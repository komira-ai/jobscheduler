# =============================================================================
# test_profile_golden.mojo: the generated profile of the open read model, byte
# for byte against the golden files of the Rust crate, and its parameters and
# argument vector.
#
# Ports these tests of crates/js-mac-pool/tests/profile.rs, in its order:
# the_off_profile_matches_its_golden,
# the_ports_profile_lists_single_loopback_ports_in_order,
# the_loopback_profile_matches_its_golden,
# the_loopback_unix_profile_matches_its_golden, local_mounts_match_their_golden,
# the_on_profile_has_no_network_rule,
# a_profile_without_the_user_folder_grant_or_lists_matches_its_golden,
# a_layout_that_knows_no_user_folder_entry_grants_nothing_there,
# every_path_is_a_named_parameter_in_a_fixed_order,
# the_argv_is_sandbox_exec_parameters_profile_program_and_arguments,
# a_profile_with_two_mounts_matches_its_golden and
# a_layout_without_mounts_renders_no_mount_rule.
#
# The golden files are the Rust crate's (crates/js-mac-pool/tests/goldens/*.sb,
# which the Rust tests hold to the Rust builder); BUCK stages them under `golden/`.
#
# Tests with no Rust counterpart: a_profile_ends_with_one_newline and
# a_profile_of_every_golden_level_is_a_value.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import AbsPath, Narrowing, Net, Policy, Profile, SANDBOX_EXEC
from js_mac_pool.testing import bare_layout, caps, golden, layout, mounted, path, ports, text_of, u16s


def _param_list(profile: Profile) -> List[String]:
    """The parameters of `profile` as `NAME=value` texts."""
    var out = List[String]()
    for i in range(len(profile.params())):
        out.append(profile.params()[i].name + "=" + profile.params()[i].value)
    return out^


def test_the_off_profile_matches_its_golden() raises:
    var policy = Policy.base(layout(), caps(Net.off()))
    assert_equal(text_of(policy), golden("open_off.sb"))


def test_the_ports_profile_lists_single_loopback_ports_in_order() raises:
    var policy = Policy.base(layout(), caps(Net.with_ports(ports(u16s(8080, 80, 8080)))))
    assert_equal(text_of(policy), golden("open_ports.sb"))


def test_the_loopback_profile_matches_its_golden() raises:
    var policy = Policy.base(layout(), caps(Net.loopback()))
    assert_equal(text_of(policy), golden("open_loopback.sb"))


def test_the_loopback_unix_profile_matches_its_golden() raises:
    var policy = Policy.base(layout(), caps(Net.loopback_unix()))
    assert_equal(text_of(policy), golden("open_loopback_unix.sb"))


def test_local_mounts_match_their_golden() raises:
    var policy = Policy.base(layout(), caps(Net.off())).with_local_mounts()
    assert_equal(text_of(policy), golden("open_off_local_mounts.sb"))


def test_the_on_profile_has_no_network_rule() raises:
    var policy = Policy.base(layout(), caps(Net.on()))
    assert_equal(text_of(policy), golden("open_on.sb"))


def test_a_profile_without_the_user_folder_grant_or_lists_matches_its_golden() raises:
    var policy = Policy.base(bare_layout(), caps(Net.off()))
    var narrowing = Narrowing()
    narrowing.drop_uid_entry = True
    var narrowed = policy.narrowed(narrowing^)
    assert_equal(text_of(narrowed), golden("open_off_bare.sb"))


def test_a_layout_that_knows_no_user_folder_entry_grants_nothing_there() raises:
    var bare = bare_layout()
    bare.uid_entry = Optional[AbsPath]()
    var policy = Policy.base(bare^, caps(Net.off()))
    assert_equal(text_of(policy), golden("open_off_bare.sb"))


def test_every_path_is_a_named_parameter_in_a_fixed_order() raises:
    var policy = Policy.base(layout(), caps(Net.off()))
    var profile = Profile.for_policy(policy)
    var got = _param_list(profile)
    var want = List[String]()
    want.append("RUN=/Volumes/work/slot1/run")
    want.append("UENTRY=/private/var/folders/ab/cdef0123")
    want.append("RD_0=/Library/Keychains/System.keychain")
    want.append("RD_1=/Volumes/work/state")
    want.append("IN_0=/Volumes/work/slot1/run/in")
    assert_true(got == want)


def test_the_argv_is_sandbox_exec_parameters_profile_program_and_arguments() raises:
    var policy = Policy.base(bare_layout(), caps(Net.off()))
    var profile = Profile.for_policy(policy)
    var args = List[String]()
    args.append("-c")
    args.append("echo hi")
    var argv = profile.argv(path("/bin/sh").as_str(), args)
    var want = List[String]()
    want.append(SANDBOX_EXEC)
    want.append("-D")
    want.append("RUN=/Volumes/work/slot1/run")
    want.append("-D")
    want.append("UENTRY=/private/var/folders/ab/cdef0123")
    want.append("-p")
    want.append(profile.text())
    want.append("/bin/sh")
    want.append("-c")
    want.append("echo hi")
    assert_true(argv == want)
    assert_equal(SANDBOX_EXEC, "/usr/bin/sandbox-exec")


def test_a_profile_with_two_mounts_matches_its_golden() raises:
    var policy = Policy.base(mounted(), caps(Net.off()))
    var profile = Profile.for_policy(policy)
    assert_equal(profile.text(), golden("open_off_mounts.sb"))
    var granted = List[String]()
    for i in range(len(profile.params())):
        if profile.params()[i].name.startswith("GR_"):
            granted.append(profile.params()[i].name + "=" + profile.params()[i].value)
    assert_equal(len(granted), 2)
    assert_equal(granted[0], "GR_0=/Volumes/data/in")
    assert_equal(granted[1], "GR_1=/Volumes/data/out")


def test_a_layout_without_mounts_renders_no_mount_rule() raises:
    var policy = Policy.base(layout(), caps(Net.off()))
    var profile = Profile.for_policy(policy)
    assert_false("GR_" in profile.text())
    for i in range(len(profile.params())):
        assert_false(profile.params()[i].name.startswith("GR_"))


def test_a_profile_ends_with_one_newline() raises:
    var text = text_of(Policy.base(layout(), caps(Net.off())))
    assert_true(text.endswith("\n"))
    assert_false(text.endswith("\n\n"))
    assert_true(text.startswith("(version 1)\n(allow default)\n"))


def test_a_profile_of_every_golden_level_is_a_value() raises:
    var a = Profile.for_policy(Policy.base(layout(), caps(Net.off())))
    var b = Profile.for_policy(Policy.base(layout(), caps(Net.off())))
    var c = Profile.for_policy(Policy.base(layout(), caps(Net.on())))
    assert_true(a == b)
    assert_true(a != c)


def main() raises:
    test_the_off_profile_matches_its_golden()
    test_the_ports_profile_lists_single_loopback_ports_in_order()
    test_the_loopback_profile_matches_its_golden()
    test_the_loopback_unix_profile_matches_its_golden()
    test_local_mounts_match_their_golden()
    test_the_on_profile_has_no_network_rule()
    test_a_profile_without_the_user_folder_grant_or_lists_matches_its_golden()
    test_a_layout_that_knows_no_user_folder_entry_grants_nothing_there()
    test_every_path_is_a_named_parameter_in_a_fixed_order()
    test_the_argv_is_sandbox_exec_parameters_profile_program_and_arguments()
    test_a_profile_with_two_mounts_matches_its_golden()
    test_a_layout_without_mounts_renders_no_mount_rule()
    test_a_profile_ends_with_one_newline()
    test_a_profile_of_every_golden_level_is_a_value()
    print("test_profile_golden: PASS")
