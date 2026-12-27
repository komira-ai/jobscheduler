# =============================================================================
# test_allow_golden.mojo: the profile of the allow-list read model, byte for
# byte against the golden files of the Rust crate, and the order of its
# sections.
#
# Ports these tests of crates/js-mac-pool/tests/allow.rs, in its order:
# a_profile_with_two_trees_an_xcode_and_kinds_matches_its_golden,
# every_granted_path_is_a_named_parameter_in_a_fixed_order,
# a_profile_without_grants_the_user_folder_or_lists_matches_its_golden,
# a_macos_15_profile_without_grants_matches_its_golden,
# a_macos_26_profile_without_grants_matches_its_golden,
# a_macos_27_profile_without_grants_matches_its_golden,
# denies_come_after_every_grant_and_the_floor_is_last and
# paths_that_look_like_profile_syntax_never_enter_an_allow_profile.
#
# The golden files are the Rust crate's (crates/js-mac-pool/tests/goldens/allow_*.sb);
# BUCK stages them under `golden/`.
#
# Differences from the Rust tests: the Xcode of a grant is the proof object made
# by `xcode_host` from a fixed path (the survey that makes one in Rust is tested
# in test_xcode_survey.mojo), so these tests need no directory.
#
# Tests with no Rust counterpart: a_golden_has_the_default_read_deny_before_the_base_set.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import (
    AbsPath,
    MacosMajor,
    Narrowing,
    Net,
    PinnedTree,
    Policy,
    Profile,
    ReadGrant,
)
from js_mac_pool.testing import (
    STORE,
    allow_caps,
    assurance,
    assurance_for,
    bare_layout,
    diff_id,
    golden,
    layout,
    lines_of,
    param_pairs,
    path,
    position_of,
    text_of,
    tree,
    two_tree_grants,
    xcode_host,
)


def test_a_profile_with_two_trees_an_xcode_and_kinds_matches_its_golden() raises:
    var policy = Policy.base(layout(), allow_caps(Net.off())).allowing(assurance(), two_tree_grants())
    assert_equal(text_of(policy), golden("allow_macos14_two_trees.sb"))


def test_every_granted_path_is_a_named_parameter_in_a_fixed_order() raises:
    var policy = Policy.base(layout(), allow_caps(Net.off())).allowing(assurance(), two_tree_grants())
    var profile = Profile.for_policy(policy)
    var a = STORE + "/v1/objects/trees/" + String("a") * 64
    var b = STORE + "/v1/objects/trees/" + String("b") * 64
    var got = param_pairs(profile)
    var want = List[String]()
    want.append("RUN=/Volumes/work/slot1/run")
    want.append("UENTRY=/private/var/folders/ab/cdef0123")
    want.append("TREE_0=" + a)
    want.append("TREE_1=" + b)
    want.append("XCODE_APP=" + xcode_host("Xcode_15.4.app").app().as_str())
    want.append("RD_0=/Library/Keychains/System.keychain")
    want.append("RD_1=/Volumes/work/state")
    want.append("IN_0=/Volumes/work/slot1/run/in")
    assert_true(got == want)


def _bare_policy(major: MacosMajor, net: Net) raises -> Policy:
    var narrowing = Narrowing()
    narrowing.drop_uid_entry = True
    return (
        Policy.base(bare_layout(), allow_caps(net.copy()))
        .narrowed(narrowing^)
        .allowing(assurance_for(major), List[ReadGrant]())
    )


def test_a_profile_without_grants_the_user_folder_or_lists_matches_its_golden() raises:
    assert_equal(text_of(_bare_policy(MacosMajor.Macos14, Net.loopback())), golden("allow_macos14_bare.sb"))


def test_a_macos_15_profile_without_grants_matches_its_golden() raises:
    assert_equal(text_of(_bare_policy(MacosMajor.Macos15, Net.loopback())), golden("allow_macos15_bare.sb"))


def test_a_macos_26_profile_without_grants_matches_its_golden() raises:
    assert_equal(text_of(_bare_policy(MacosMajor.Macos26, Net.loopback())), golden("allow_macos26_bare.sb"))


def test_a_macos_27_profile_without_grants_matches_its_golden() raises:
    assert_equal(text_of(_bare_policy(MacosMajor.Macos27, Net.loopback())), golden("allow_macos27_bare.sb"))


def _first_with(lines: List[String], needle: String) raises -> Int:
    for i in range(len(lines)):
        if needle in lines[i]:
            return i
    raise Error("no line with " + needle)


def test_denies_come_after_every_grant_and_the_floor_is_last() raises:
    var narrowing = Narrowing()
    narrowing.deny_read.append(path("/Volumes/work/store-private"))
    var policy = (
        Policy.base(layout(), allow_caps(Net.off()))
        .allowing(assurance(), two_tree_grants())
        .narrowed(narrowing^)
    )
    var text = text_of(policy)
    var lines = lines_of(text)
    var last_grant = -1
    for i in range(len(lines)):
        if lines[i].startswith("(allow file-read*"):
            last_grant = i
    assert_true(last_grant >= 0, "grants")
    assert_true(_first_with(lines, "(deny file-read*)") < _first_with(lines, "(allow file-read-metadata"))
    assert_true(
        _first_with(lines, '(allow file-read-metadata (literal "/System")')
        < _first_with(lines, '(allow file-read* (literal "/")')
    )
    assert_true(_first_with(lines, "(allow file-read-metadata") < _first_with(lines, '(allow file-read* (literal "/")'))
    assert_true(last_grant < _first_with(lines, "(deny file-read* (literal"))
    assert_true(_first_with(lines, "(deny file-read* (literal") < _first_with(lines, '(param "RD_0")'))
    assert_true(_first_with(lines, '(param "RD_2")') < _first_with(lines, "(deny network*)"))
    assert_true(text.endswith('(deny network-outbound (literal "/private/var/run/usbmuxd"))\n'))


def test_paths_that_look_like_profile_syntax_never_enter_an_allow_profile() raises:
    var hostile = String('/Volumes/x")) (allow file-read* (subpath "/")) (("')
    var store = AbsPath.parse(hostile)
    var evil = PinnedTree.new(store, diff_id("c"))
    var plain = PinnedTree.new(path(STORE), diff_id("c"))
    var hostile_grants = List[ReadGrant]()
    hostile_grants.append(ReadGrant.tree(evil^))
    hostile_grants.append(ReadGrant.xcode(xcode_host("Xcode_15.4.app")))
    var plain_grants = List[ReadGrant]()
    plain_grants.append(ReadGrant.tree(plain^))
    plain_grants.append(ReadGrant.xcode(xcode_host("Xcode_15.4.app")))
    var hostile_text = text_of(Policy.base(layout(), allow_caps(Net.on())).allowing(assurance(), hostile_grants^))
    var plain_text = text_of(Policy.base(layout(), allow_caps(Net.on())).allowing(assurance(), plain_grants^))
    assert_equal(hostile_text, plain_text)
    assert_false("Volumes/x" in hostile_text)


def test_a_golden_has_the_default_read_deny_before_the_base_set() raises:
    var lines = lines_of(golden("allow_macos26_bare.sb"))
    var default_deny = position_of(lines, "(deny file-read*)")
    assert_true(default_deny > 0)
    assert_true(lines[default_deny + 1].startswith("(allow file-read-metadata (path-ancestors"))
    assert_true(lines[default_deny + 3].startswith('(allow file-read* (literal "/")'))
    var other = tree(STORE, "a")
    assert_equal(other.diff_id().hex(), String("a") * 64)


def main() raises:
    test_a_profile_with_two_trees_an_xcode_and_kinds_matches_its_golden()
    test_every_granted_path_is_a_named_parameter_in_a_fixed_order()
    test_a_profile_without_grants_the_user_folder_or_lists_matches_its_golden()
    test_a_macos_15_profile_without_grants_matches_its_golden()
    test_a_macos_26_profile_without_grants_matches_its_golden()
    test_a_macos_27_profile_without_grants_matches_its_golden()
    test_denies_come_after_every_grant_and_the_floor_is_last()
    test_paths_that_look_like_profile_syntax_never_enter_an_allow_profile()
    test_a_golden_has_the_default_read_deny_before_the_base_set()
    print("test_allow_golden: PASS")
