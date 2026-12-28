# =============================================================================
# test_selftest_fixture.mojo: what a self-test refuses to build: a canary in the
# wrong place, a refused policy or path, and setuid files the base set does not
# list.
#
# Ports these tests of crates/js-mac-pool/tests/selftest.rs, in its order:
# a_canary_outside_its_directory_is_refused,
# a_canary_inside_a_granted_place_is_refused,
# a_policy_that_is_refused_refuses_the_steps,
# a_run_directory_whose_stub_path_is_too_long_refuses_the_steps,
# every_self_test_error_says_what_is_wrong,
# privileged_files_the_base_set_does_not_list_refuse_the_self_test,
# a_state_canary_outside_every_read_deny_is_refused,
# a_sibling_run_canary_inside_the_run_directory_is_refused and
# the_new_error_texts_say_what_is_wrong.
#
# Differences from the Rust tests: the Xcode of a grant is the proof object of
# `xcode_host`; the setuid files of the scan test are made in a scratch directory
# with `fchmodat`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_mac_pool import (
    AbsPath,
    Class,
    MacosMajor,
    PathError,
    PolicyError,
    Fixture,
    ReadGrant,
    SelfTest,
    SelfTestError,
    scan_privileged,
)
from js_mac_pool.testing import STORE, Scratch, canaries, fixture, path, strs, tree, xcode_host


def _refusal(f: Fixture) raises -> SelfTestError:
    try:
        _ = SelfTest.new(MacosMajor.Macos14, f)
    except e:
        return e^
    raise Error("the self-test was made")


def test_a_canary_outside_its_directory_is_refused() raises:
    var fields = strs("users_shared", "private_var_tmp", "system_volumes_data", "users_shared")
    var classes = List[Class]()
    classes.append(Class.ReadUsersShared)
    classes.append(Class.ReadPrivateVarTmp)
    classes.append(Class.ReadSystemVolumesData)
    classes.append(Class.ReadUsersShared)
    var bad = strs("/Users/Other/secret", "/private/var/tmpx/secret", "/Users/other/secret", "/Users/Shared")
    for i in range(len(fields)):
        var f = fixture(List[ReadGrant]())
        if fields[i] == "users_shared":
            f.canaries.users_shared = path(bad[i])
        elif fields[i] == "private_var_tmp":
            f.canaries.private_var_tmp = path(bad[i])
        else:
            f.canaries.system_volumes_data = path(bad[i])
        assert_true(_refusal(f) == SelfTestError.canary_misplaced(classes[i]), fields[i])


def test_a_canary_inside_a_granted_place_is_refused() raises:
    var grants = List[ReadGrant]()
    grants.append(ReadGrant.tree(tree(STORE, "a")))
    grants.append(ReadGrant.xcode(xcode_host("Xcode_15.4.app")))
    var xcode_dir = xcode_host("Xcode_15.4.app").app().as_str()
    var bad = strs(
        "/Volumes/work/slot1/run/secret",
        STORE + "/v1/objects/trees/" + String("a") * 64 + "/f",
        xcode_dir + "/Contents/secret",
        "/private/var/folders/ab/cdef0123/x",
    )
    for i in range(len(bad)):
        var f = fixture(grants)
        f.canaries.input_store = path(bad[i])
        assert_true(_refusal(f) == SelfTestError.canary_granted(Class.ReadInputStore), bad[i])


def test_a_policy_that_is_refused_refuses_the_steps() raises:
    var two = List[ReadGrant]()
    two.append(ReadGrant.xcode(xcode_host("Xcode_15.4.app")))
    two.append(ReadGrant.xcode(xcode_host("Xcode_15.3.app")))
    assert_true(_refusal(fixture(two)) == SelfTestError.policy(PolicyError.two_xcodes()))
    var f = fixture(List[ReadGrant]())
    f.layout.inputs = List[AbsPath]()
    for i in range(65):
        f.layout.inputs.append(path("/Volumes/work/slot1/run/in" + String(i)))
    assert_true(_refusal(f) == SelfTestError.policy(PolicyError.too_many("inputs")))
    assert_equal(String(SelfTestError.policy(PolicyError.two_xcodes())), "policy: more than one Xcode granted")


def test_a_run_directory_whose_stub_path_is_too_long_refuses_the_steps() raises:
    var grants = List[ReadGrant]()
    grants.append(ReadGrant.xcode(xcode_host("Xcode_15.4.app")))
    var f = fixture(grants)
    f.layout.run = path("/" + String("r") * 1019)
    assert_true(_refusal(f) == SelfTestError.path(PathError.too_long()))


def test_every_self_test_error_says_what_is_wrong() raises:
    assert_equal(
        String(SelfTestError.canary_misplaced(Class.ReadUsersShared)),
        "canary read-users-shared is not under its directory",
    )
    assert_equal(
        String(SelfTestError.canary_granted(Class.ReadInputStore)),
        "canary read-input-store is inside a granted place",
    )
    assert_equal(String(SelfTestError.path(PathError.too_long())), "path: path is too long")
    assert_true(SelfTestError.canary_misplaced(Class.ReadUsersShared) != SelfTestError.canary_granted(Class.ReadUsersShared))
    assert_true(SelfTestError.canary_misplaced(Class.ReadUsersShared) != SelfTestError.canary_misplaced(Class.ReadInputStore))


def test_privileged_files_the_base_set_does_not_list_refuse_the_self_test() raises:
    var scratch = Scratch()
    var a = scratch.file("bin/newtool", "x")
    var b = scratch.file("bin/other", "x")
    scratch.mode(a, 0o4755)
    scratch.mode(b, 0o4755)
    var roots = List[String]()
    roots.append(scratch.root + "/bin")
    var f = fixture(List[ReadGrant]())
    f.privileged_found = scan_privileged(roots)
    var want = List[String]()
    want.append(a)
    want.append(b)
    assert_true(_refusal(f) == SelfTestError.unlisted_privileged(want))
    var none = fixture(List[ReadGrant]())
    none.privileged_found = scan_privileged(List[String]())
    _ = SelfTest.new(MacosMajor.Macos14, none)


def test_a_state_canary_outside_every_read_deny_is_refused() raises:
    var agent = fixture(List[ReadGrant]())
    agent.canaries.agent_state = path("/Volumes/work/other/token")
    assert_true(_refusal(agent) == SelfTestError.canary_not_denied(Class.ReadAgentState))
    var helper = fixture(List[ReadGrant]())
    helper.canaries.helper_state = path("/Volumes/work/statex/db")
    assert_true(_refusal(helper) == SelfTestError.canary_not_denied(Class.ReadHelperState))
    var none = fixture(List[ReadGrant]())
    none.layout.read_denies = List[AbsPath]()
    assert_true(_refusal(none) == SelfTestError.canary_not_denied(Class.ReadAgentState))


def test_a_sibling_run_canary_inside_the_run_directory_is_refused() raises:
    var f = fixture(List[ReadGrant]())
    f.canaries.sibling_run = path("/Volumes/work/slot1/run/other/secret")
    assert_true(_refusal(f) == SelfTestError.canary_granted(Class.ReadSiblingRun))


def test_the_new_error_texts_say_what_is_wrong() raises:
    assert_equal(
        String(SelfTestError.canary_not_denied(Class.ReadAgentState)),
        "canary read-agent-state is not under a read deny",
    )
    assert_equal(
        String(SelfTestError.unlisted_privileged(strs("/x"))),
        'privileged files the base set does not list: ["/x"]',
    )
    assert_equal(
        String(SelfTestError.unlisted_privileged(strs("/x", "/y"))),
        'privileged files the base set does not list: ["/x", "/y"]',
    )


def main() raises:
    test_a_canary_outside_its_directory_is_refused()
    test_a_canary_inside_a_granted_place_is_refused()
    test_a_policy_that_is_refused_refuses_the_steps()
    test_a_run_directory_whose_stub_path_is_too_long_refuses_the_steps()
    test_every_self_test_error_says_what_is_wrong()
    test_privileged_files_the_base_set_does_not_list_refuse_the_self_test()
    test_a_state_canary_outside_every_read_deny_is_refused()
    test_a_sibling_run_canary_inside_the_run_directory_is_refused()
    test_the_new_error_texts_say_what_is_wrong()
    print("test_selftest_fixture: PASS")
