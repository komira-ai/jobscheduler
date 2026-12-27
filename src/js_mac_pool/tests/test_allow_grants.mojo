# =============================================================================
# test_allow_grants.mojo: the grants of the allow-list read model and what
# refuses them, and the invariants of the paths a base set and a kind hold.
#
# Ports these tests of crates/js-mac-pool/tests/allow.rs, in its order:
# an_allow_policy_without_its_grants_is_refused_not_run_as_open,
# grants_are_refused_when_they_do_not_fit_the_policy,
# the_same_tree_and_kind_granted_twice_is_granted_once,
# a_tree_grant_names_one_store_tree,
# directory_wide_paths_are_named_and_the_literal_files_are_not,
# no_base_set_or_kind_grants_a_directory_wide_path,
# every_path_constant_is_plain_absolute_text,
# kinds_map_to_fixed_files_and_sysctl_info_has_none and
# every_policy_error_says_what_is_wrong.
#
# Differences from the Rust tests: a refusal is caught by `allow_refusal`, which
# answers the `PolicyError` or fails the test; Rust's `ReadGrantKind::ALL` is
# `ReadGrantKind.all()`.
#
# Tests with no Rust counterpart: a_grant_is_a_value_of_its_proof.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle import ReadGrantKind
from js_mac_pool import (
    AbsPath,
    BuildError,
    MAX_LISTED,
    MacosMajor,
    Match,
    Net,
    PathError,
    PinnedTree,
    Policy,
    PolicyError,
    Profile,
    ReadGrant,
    ReadModel,
    SETUID_CANARY,
    is_directory_wide,
    kind_rules,
)
from js_mac_pool.testing import (
    STORE,
    allow_caps,
    assurance,
    caps,
    diff_id,
    diff_id_n,
    layout,
    param_pairs,
    path,
    text_of,
    tree,
    xcode_host,
)


def _grant_refusal(policy: Policy, var grants: List[ReadGrant]) raises -> PolicyError:
    var proof = assurance()
    try:
        _ = policy.allowing(proof, grants)
    except e:
        return e^
    raise Error("the grants were accepted")


def test_an_allow_policy_without_its_grants_is_refused_not_run_as_open() raises:
    var policy = Policy.base(layout(), allow_caps(Net.off()))
    assert_true(policy.read_model() == ReadModel.Allow)
    var refused = False
    try:
        _ = Profile.for_policy(policy)
    except e:
        refused = e == BuildError.allow_without_grants()
    assert_true(refused)
    assert_equal(
        String(BuildError.allow_without_grants()),
        "the allow read model needs its grants (Policy::allowing)",
    )


def test_grants_are_refused_when_they_do_not_fit_the_policy() raises:
    var open = Policy.base(layout(), caps(Net.off()))
    assert_true(_grant_refusal(open, List[ReadGrant]()) == PolicyError.not_allow_model())

    var granted = Policy.base(layout(), allow_caps(Net.off())).allowing(assurance(), List[ReadGrant]())
    assert_true(_grant_refusal(granted, List[ReadGrant]()) == PolicyError.already_granted())

    var two = List[ReadGrant]()
    two.append(ReadGrant.xcode(xcode_host("Xcode_15.4.app")))
    two.append(ReadGrant.xcode(xcode_host("Xcode_15.3.app")))
    var policy = Policy.base(layout(), allow_caps(Net.off()))
    assert_true(_grant_refusal(policy, two^) == PolicyError.two_xcodes())

    var many = List[ReadGrant]()
    for i in range(MAX_LISTED + 1):
        many.append(ReadGrant.tree(PinnedTree.new(path(STORE), diff_id_n(i))))
    assert_equal(len(many), MAX_LISTED + 1)
    assert_true(_grant_refusal(policy, many^) == PolicyError.too_many("trees"))


def test_the_same_tree_and_kind_granted_twice_is_granted_once() raises:
    var once_grants = List[ReadGrant]()
    once_grants.append(ReadGrant.tree(tree(STORE, "a")))
    once_grants.append(ReadGrant.kind(ReadGrantKind.Locale))
    var twice_grants = List[ReadGrant]()
    twice_grants.append(ReadGrant.tree(tree(STORE, "a")))
    twice_grants.append(ReadGrant.tree(tree(STORE, "a")))
    twice_grants.append(ReadGrant.kind(ReadGrantKind.Locale))
    twice_grants.append(ReadGrant.kind(ReadGrantKind.Locale))
    var once = Policy.base(layout(), allow_caps(Net.off())).allowing(assurance(), once_grants^)
    var twice = Policy.base(layout(), allow_caps(Net.off())).allowing(assurance(), twice_grants^)
    assert_equal(text_of(once), text_of(twice))
    assert_true(param_pairs(Profile.for_policy(once)) == param_pairs(Profile.for_policy(twice)))


def test_a_tree_grant_names_one_store_tree() raises:
    var grant = tree(STORE, "a")
    assert_equal(grant.path().as_str(), STORE + "/v1/objects/trees/" + String("a") * 64)
    assert_true(grant.diff_id() == diff_id("a"))
    var long = AbsPath.parse("/" + String("r") * 1000)
    var refused = False
    var id = diff_id("a")
    try:
        _ = PinnedTree.new(long, id)
    except e:
        refused = e == PathError.too_long()
    assert_true(refused)


def test_directory_wide_paths_are_named_and_the_literal_files_are_not() raises:
    var wide = List[String]()
    wide.append("/")
    wide.append("")
    wide.append("/System")
    wide.append("/System/Volumes/Data")
    wide.append("/Library")
    wide.append("/Library/")
    wide.append("/Library/Apple")
    wide.append("/Library/Preferences")
    wide.append("/Users")
    wide.append("/Users/Shared")
    wide.append("/Volumes")
    wide.append("/opt")
    wide.append("/opt/homebrew")
    wide.append("/private")
    wide.append("/private/etc")
    wide.append("/private/tmp")
    wide.append("/private/var")
    wide.append("/private/var/db")
    wide.append("/private/var/tmp")
    for i in range(len(wide)):
        assert_true(is_directory_wide(wide[i]), wide[i])
    var narrow = List[String]()
    narrow.append("/System/Library")
    narrow.append("/private/var/db/dyld")
    narrow.append("/private/var/db/timezone")
    narrow.append("/usr/bin")
    narrow.append("/Library/Preferences/com.apple.dt.Xcode.plist")
    narrow.append("/private/etc/ssl")
    for i in range(len(narrow)):
        assert_false(is_directory_wide(narrow[i]), narrow[i])


def test_no_base_set_or_kind_grants_a_directory_wide_path() raises:
    var subpaths = List[String]()
    var kinds = ReadGrantKind.all()
    for k in range(len(kinds)):
        var rules = kind_rules(kinds[k])
        for r in range(len(rules)):
            if rules[r].how == Match.Subpath:
                subpaths.append(rules[r].path)
    var majors = MacosMajor.all()
    for m in range(len(majors)):
        var reads = majors[m].base().reads()
        for r in range(len(reads)):
            if reads[r].how == Match.Subpath:
                subpaths.append(reads[r].path)
    assert_true(len(subpaths) > 10)
    for i in range(len(subpaths)):
        assert_false(is_directory_wide(subpaths[i]), subpaths[i])


def _plain(text: String) -> Bool:
    """Whether `text` is only ASCII letters and digits and `/`, `.`, `_`, `-`."""
    for b in text.as_bytes():
        var letter = (b >= 97 and b <= 122) or (b >= 65 and b <= 90) or (b >= 48 and b <= 57)
        if not (letter or b == 47 or b == 46 or b == 95 or b == 45):
            return False
    return True


def test_every_path_constant_is_plain_absolute_text() raises:
    var all = List[String]()
    var kinds = ReadGrantKind.all()
    for k in range(len(kinds)):
        var rules = kind_rules(kinds[k])
        for r in range(len(rules)):
            all.append(rules[r].path)
    var majors = MacosMajor.all()
    for m in range(len(majors)):
        var base = majors[m].base()
        for r in range(len(base.reads())):
            all.append(base.reads()[r].path)
        for r in range(len(base.names())):
            all.append(base.names()[r])
        var listed = False
        for r in range(len(base.setuid())):
            all.append(base.setuid()[r])
            if base.setuid()[r] == SETUID_CANARY:
                listed = True
        assert_true(listed)
    for i in range(len(all)):
        assert_true(all[i].startswith("/"), all[i])
        assert_true(_plain(all[i]), all[i])
        assert_false("//" in all[i], all[i])


def test_kinds_map_to_fixed_files_and_sysctl_info_has_none() raises:
    var kinds = ReadGrantKind.all()
    assert_equal(len(kinds), 5)
    for i in range(len(kinds)):
        var rules = kind_rules(kinds[i])
        assert_equal(len(rules) == 0, kinds[i] == ReadGrantKind.SysctlInfo, String(kinds[i]))


def test_every_policy_error_says_what_is_wrong() raises:
    assert_equal(String(PolicyError.too_many("trees")), "too many entries in trees")
    assert_equal(String(PolicyError.not_allow_model()), "read grants need the allow read model")
    assert_equal(String(PolicyError.already_granted()), "the policy already has its read grants")
    assert_equal(String(PolicyError.two_xcodes()), "more than one Xcode granted")
    assert_equal(String(PolicyError.mount_over_trees()), "a mount grant overlaps the trees' mount root")
    assert_equal(String(PolicyError.trees_need_open_model()), "trees on a mount need the open read model")
    assert_equal(String(PolicyError.mount_over_read_deny()), "a mount grant holds a read-denied path")
    assert_equal(String(PolicyError.homes_in_own_home()), "a homes root lies in the run's own home")


def test_a_grant_is_a_value_of_its_proof() raises:
    var a = ReadGrant.tree(tree(STORE, "a"))
    var b = ReadGrant.tree(tree(STORE, "b"))
    var kind = ReadGrant.kind(ReadGrantKind.Timezone)
    var x = ReadGrant.xcode(xcode_host("Xcode_15.4.app"))
    assert_true(a == ReadGrant.tree(tree(STORE, "a")))
    assert_true(a != b)
    assert_true(a != kind)
    assert_true(kind != ReadGrant.kind(ReadGrantKind.Locale))
    assert_true(x == ReadGrant.xcode(xcode_host("Xcode_15.4.app")))
    assert_true(x != ReadGrant.xcode(xcode_host("Xcode_15.3.app")))
    assert_true(x != a)
    assert_true(tree(STORE, "a") < tree(STORE, "b"))
    assert_true(tree(STORE, "b") > tree(STORE, "a"))
    assert_true(tree(STORE, "a") <= tree(STORE, "a"))
    assert_true(tree(STORE, "a") >= tree(STORE, "a"))
    assert_true(tree(STORE, "a") != tree(STORE, "b"))


def main() raises:
    test_an_allow_policy_without_its_grants_is_refused_not_run_as_open()
    test_grants_are_refused_when_they_do_not_fit_the_policy()
    test_the_same_tree_and_kind_granted_twice_is_granted_once()
    test_a_tree_grant_names_one_store_tree()
    test_directory_wide_paths_are_named_and_the_literal_files_are_not()
    test_no_base_set_or_kind_grants_a_directory_wide_path()
    test_every_path_constant_is_plain_absolute_text()
    test_kinds_map_to_fixed_files_and_sysctl_info_has_none()
    test_every_policy_error_says_what_is_wrong()
    test_a_grant_is_a_value_of_its_proof()
    print("test_allow_grants: PASS")
