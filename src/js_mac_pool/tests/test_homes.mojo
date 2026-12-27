# =============================================================================
# test_homes.mojo: the homes' read denies of a narrowing: every read below a
# homes root is denied but the run's own home's, in every job shape and both
# read models; what a later grant names stays open and what a read deny names
# stays closed; and what refuses a homes root.
#
# Ports these tests of crates/js-mac-pool/tests/homes.rs, in its order:
# a_job_with_homes_roots_matches_its_golden,
# the_homes_denies_precede_every_read_rule_and_the_own_home_is_granted_back_next,
# the_homes_roots_deny_links_and_clones_before_the_own_home_is_granted_them,
# a_job_without_homes_roots_has_no_homes_rules,
# under_the_allow_model_the_homes_rules_precede_its_default_deny,
# the_own_home_is_below_the_deepest_root_that_holds_the_run,
# a_homes_root_in_the_own_home_is_refused,
# a_mount_grant_at_or_above_a_homes_root_is_refused and
# a_homes_list_over_the_bound_is_refused_and_repeats_count_once.
#
# The golden file is the Rust crate's (crates/js-mac-pool/tests/goldens/job_homes.sb);
# BUCK stages it under `golden/`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import (
    AbsPath,
    Caps,
    MAX_LISTED,
    MountGrant,
    MountTrees,
    Narrowing,
    Net,
    Policy,
    PolicyError,
    Profile,
    ReadGrant,
    ReadModel,
    SlotLayout,
)
from js_mac_pool.testing import (
    assurance,
    count_of,
    golden,
    layout,
    lines_of,
    param_pairs,
    path,
    ports,
    strs,
    u16s,
)

comptime RUN = "/Users/kbf-acct-1/exec"
comptime OWN = "/Users/kbf-acct-1"
comptime ROOT = "/Volumes/store/fs"
comptime TREE = "/Volumes/store/fs/mount-provider/aa/r1/0"
comptime MOUNTED = "/Users/Shared/cache"
comptime SECRET = "/Users/kbf-acct-1/exec/.state"
comptime OWN_READ = '(allow file-read* (subpath (param "OWN")))'
comptime OWN_WALK = '(allow file-read-metadata (path-ancestors (param "OWN")))'


def _home_names() -> List[String]:
    return strs("/Users", "/System/Volumes/Data/Users", "/private/var/root", "/System/Volumes/Data/private/var/root")


def _paths(names: List[String]) raises -> List[AbsPath]:
    var out = List[AbsPath]()
    for i in range(len(names)):
        out.append(path(names[i]))
    return out^


def _mount(at: String) raises -> MountGrant:
    return MountGrant(path(at), False, True)


def _job(trees: Optional[MountTrees], mounts: List[MountGrant]) raises -> SlotLayout:
    var out = SlotLayout(path(RUN), Optional[AbsPath](), List[AbsPath](), List[AbsPath](), mounts.copy(), trees.copy())
    out.read_denies.append(path(SECRET))
    return out^


def _trees() raises -> MountTrees:
    var list = List[AbsPath]()
    list.append(path(TREE))
    return MountTrees.new(path(ROOT), list^)


def _with_homes(names: List[String]) raises -> Narrowing:
    var out = Narrowing()
    out.deny_homes = _paths(names)
    return out^


def _open(layout: SlotLayout, net: Net) raises -> Policy:
    return Policy.base(layout.copy(), Caps(net.copy(), ReadModel.Open))


def _profile(layout: SlotLayout, net: Net) raises -> Profile:
    return Profile.for_policy(_open(layout, net).narrowed(_with_homes(_home_names())))


def _refusal(base: Policy, var narrowing: Narrowing) raises -> Optional[PolicyError]:
    try:
        _ = base.narrowed(narrowing^)
    except e:
        return Optional[PolicyError](e^)
    return None


def _at(lines: List[String], line: String, text: String) raises -> Int:
    var found = -1
    var count = 0
    for i in range(len(lines)):
        if lines[i] == line:
            found = i
            count += 1
    assert_equal(count, 1, line + " in\n" + text)
    return found


def _nets() raises -> List[Net]:
    var nets = List[Net]()
    nets.append(Net.off())
    nets.append(Net.with_ports(ports(u16s(1))))
    nets.append(Net.loopback())
    nets.append(Net.remote(ports(u16s(443))))
    nets.append(Net.on())
    return nets^


def _sets() raises -> List[Optional[MountTrees]]:
    var out = List[Optional[MountTrees]]()
    out.append(Optional[MountTrees]())
    out.append(Optional[MountTrees](_trees()))
    return out^


def _mount_sets() raises -> List[List[MountGrant]]:
    var out = List[List[MountGrant]]()
    out.append(List[MountGrant]())
    var one = List[MountGrant]()
    one.append(_mount(MOUNTED))
    out.append(one^)
    return out^


def test_a_job_with_homes_roots_matches_its_golden() raises:
    var mounts = List[MountGrant]()
    mounts.append(_mount(MOUNTED))
    var profile = _profile(_job(Optional[MountTrees](_trees()), mounts^), Net.off())
    assert_equal(profile.text(), golden("job_homes.sb"))
    var want = strs(
        "RUN=" + RUN,
        "HM_0=/System/Volumes/Data/Users",
        "HM_1=/System/Volumes/Data/private/var/root",
        "HM_2=/Users",
        "HM_3=/private/var/root",
        "OWN=" + OWN,
        "MOUNT=" + ROOT,
        "MT_0=" + TREE,
        "RD_0=" + SECRET,
        "GR_0=" + MOUNTED,
    )
    assert_true(param_pairs(profile) == want)
    assert_false("/Users" in profile.text())


def test_the_homes_denies_precede_every_read_rule_and_the_own_home_is_granted_back_next() raises:
    var nets = _nets()
    var sets = _sets()
    var mount_sets = _mount_sets()
    for n in range(len(nets)):
        for s in range(len(sets)):
            for m in range(len(mount_sets)):
                var profile = _profile(_job(sets[s].copy(), mount_sets[m].copy()), nets[n])
                var text = profile.text()
                var lines = lines_of(text)
                var denies = List[Int]()
                for i in range(4):
                    denies.append(_at(lines, '(deny file-read* (subpath (param "HM_' + String(i) + '")))', text))
                var last = denies[0]
                for i in range(len(denies)):
                    if denies[i] > last:
                        last = denies[i]
                for i in range(len(denies)):
                    assert_equal(denies[i], last - 3 + i, String(nets[n]) + ":\n" + text)
                assert_equal(_at(lines, OWN_READ, text), last + 1)
                assert_equal(_at(lines, OWN_WALK, text), last + 2)
                var first_read = -1
                for i in range(len(lines)):
                    if first_read < 0 and (lines[i].startswith("(allow file-read") or lines[i].startswith("(deny file-read")):
                        first_read = i
                assert_equal(first_read, denies[0], String(nets[n]) + ":\n" + text)
                var secret = _at(lines, '(deny file-read* (subpath (param "RD_0")))', text)
                assert_true(secret > last + 2, String(nets[n]) + ":\n" + text)


def test_the_homes_roots_deny_links_and_clones_before_the_own_home_is_granted_them() raises:
    var nets = _nets()
    var sets = _sets()
    var mount_sets = _mount_sets()
    for n in range(len(nets)):
        for s in range(len(sets)):
            for m in range(len(mount_sets)):
                var profile = _profile(_job(sets[s].copy(), mount_sets[m].copy()), nets[n])
                var text = profile.text()
                var lines = lines_of(text)
                var own = _at(lines, '(allow file-link file-clone (subpath (param "OWN")))', text)
                for i in range(4):
                    var deny = '(deny file-link file-clone (subpath (param "HM_' + String(i) + '")))'
                    assert_true(_at(lines, deny, text) < own, String(nets[n]) + " " + deny + ":\n" + text)
                var secret = _at(lines, '(deny file-link file-clone (subpath (param "RD_0")))', text)
                assert_true(own < secret, String(nets[n]) + ":\n" + text)
                var allows = 0
                for i in range(len(lines)):
                    if lines[i].startswith("(allow file-link") and not ("GR_" in lines[i]):
                        allows += 1
                assert_equal(allows, 1, String(nets[n]) + ":\n" + text)


def test_a_job_without_homes_roots_has_no_homes_rules() raises:
    var profile = Profile.for_policy(_open(_job(Optional[MountTrees](), List[MountGrant]()), Net.off()).narrowed(Narrowing()))
    var text = profile.text()
    assert_false("HM_" in text, text)
    assert_false(OWN_READ in text, text)
    assert_false(OWN_WALK in text, text)
    var lines = lines_of(text)
    for i in range(len(lines)):
        if "file-link" in lines[i]:
            assert_false("HM_" in lines[i] or "OWN" in lines[i], lines[i])


def test_under_the_allow_model_the_homes_rules_precede_its_default_deny() raises:
    var base = layout()
    base.run = path(RUN)
    var policy = (
        Policy.base(base^, Caps(Net.off(), ReadModel.Allow))
        .narrowed(_with_homes(_home_names()))
        .allowing(assurance(), List[ReadGrant]())
    )
    var text = Profile.for_policy(policy).text()
    var lines = lines_of(text)
    var walk = _at(lines, OWN_WALK, text)
    var default = _at(lines, "(deny file-read*)", text)
    assert_equal(default, walk + 1, text)
    assert_equal(_at(lines, '(deny file-read* (subpath (param "HM_0")))', text), walk - 5)


def _own_of(roots: List[String], run: String) raises -> String:
    var layout = _job(Optional[MountTrees](), List[MountGrant]())
    layout.run = path(run)
    var profile = Profile.for_policy(_open(layout, Net.off()).narrowed(_with_homes(roots)))
    var params = profile.params()
    for i in range(len(params)):
        if params[i].name == "OWN":
            return params[i].value
    raise Error("no own home")


def test_the_own_home_is_below_the_deepest_root_that_holds_the_run() raises:
    assert_equal(_own_of(strs("/Users"), RUN), OWN)
    assert_equal(_own_of(strs("/Users", "/Users/kbf-acct-1"), RUN), RUN)
    assert_equal(_own_of(strs("/private/var/root"), RUN), RUN)
    assert_equal(_own_of(_home_names(), "/Users/kbf-acct-1/exec/deep/run"), OWN)


def test_a_homes_root_in_the_own_home_is_refused() raises:
    var base = _open(_job(Optional[MountTrees](), List[MountGrant]()), Net.off())
    var inside = strs(RUN, "/Users/kbf-acct-1/exec/.home")
    for i in range(len(inside)):
        var got = _refusal(base, _with_homes(strs(inside[i])))
        assert_true(Bool(got), inside[i])
        assert_true(got.value() == PolicyError.homes_in_own_home(), inside[i])
    var later = strs(RUN, "/Users/kbf-acct-1/.ssh")
    var homed = base.narrowed(_with_homes(_home_names()))
    for i in range(len(later)):
        var got = _refusal(homed, _with_homes(strs(later[i])))
        assert_true(Bool(got), later[i])
        assert_true(got.value() == PolicyError.homes_in_own_home(), later[i])
    assert_false(Bool(_refusal(base, _with_homes(strs("/Users", "/Users/kbf-acct-1x")))))
    assert_equal(String(PolicyError.homes_in_own_home()), "a homes root lies in the run's own home")


def _mount_refusal(at: String) raises -> Optional[PolicyError]:
    """The refusal of a policy with a mount grant at `at` and the homes roots; the base or the narrowing may refuse."""
    var mounts = List[MountGrant]()
    mounts.append(_mount(at))
    var layout = _job(Optional[MountTrees](), mounts^)
    var narrowing = _with_homes(_home_names())
    try:
        var base = Policy.base(layout, Caps(Net.off(), ReadModel.Open))
        _ = base.narrowed(narrowing^)
    except e:
        return Optional[PolicyError](e^)
    return None


def test_a_mount_grant_at_or_above_a_homes_root_is_refused() raises:
    var above = strs("/Users", "/System/Volumes/Data", "/private/var/root", "/private")
    for i in range(len(above)):
        var got = _mount_refusal(above[i])
        assert_true(Bool(got), above[i])
        assert_true(got.value() == PolicyError.mount_over_read_deny(), above[i])
    var fine = strs(MOUNTED, "/Usersx", "/private/var/rootx", "/System/Volumes/Data/Library")
    for i in range(len(fine)):
        assert_false(Bool(_mount_refusal(fine[i])), fine[i])


def _many(n: Int) raises -> List[String]:
    var out = List[String]()
    for i in range(n):
        out.append("/Volumes/homes/" + String(i))
    return out^


def test_a_homes_list_over_the_bound_is_refused_and_repeats_count_once() raises:
    var base = _open(_job(Optional[MountTrees](), List[MountGrant]()), Net.off())
    assert_false(Bool(_refusal(base, _with_homes(_many(MAX_LISTED)))))
    var got = _refusal(base, _with_homes(_many(MAX_LISTED + 1)))
    assert_true(Bool(got))
    assert_true(got.value() == PolicyError.too_many("homes"))
    var twice = Profile.for_policy(base.narrowed(_with_homes(strs("/Users", "/Users"))))
    assert_equal(count_of(twice.text(), '(deny file-read* (subpath (param "HM_'), 1)
    assert_equal(count_of(twice.text(), '(deny file-link file-clone (subpath (param "HM_'), 1)


def main() raises:
    test_a_job_with_homes_roots_matches_its_golden()
    test_the_homes_denies_precede_every_read_rule_and_the_own_home_is_granted_back_next()
    test_the_homes_roots_deny_links_and_clones_before_the_own_home_is_granted_them()
    test_a_job_without_homes_roots_has_no_homes_rules()
    test_under_the_allow_model_the_homes_rules_precede_its_default_deny()
    test_the_own_home_is_below_the_deepest_root_that_holds_the_run()
    test_a_homes_root_in_the_own_home_is_refused()
    test_a_mount_grant_at_or_above_a_homes_root_is_refused()
    test_a_homes_list_over_the_bound_is_refused_and_repeats_count_once()
    print("test_homes: PASS")
