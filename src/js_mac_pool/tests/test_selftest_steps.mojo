# =============================================================================
# test_selftest_steps.mojo: the steps of the start-up self-test: their order, what
# runs outside the sandbox and what under the profile, the Xcode steps' environment,
# and the commands of the read vectors.
#
# Ports these tests of crates/js-mac-pool/tests/selftest.rs, in its order:
# each_denied_class_has_a_control_then_a_denied_read_and_the_toolchain_follows,
# without_an_xcode_there_is_no_compile_or_codesign_step,
# controls_run_unsandboxed_and_the_rest_under_the_allow_profile,
# a_step_gives_its_profile_to_a_caller_that_applies_it_itself,
# the_xcode_steps_run_with_the_granted_developer_dir_and_the_run_directory,
# class_names_are_the_logged_ones,
# the_read_vectors_list_stat_and_read_attributes_of_the_denied_places and
# a_run_directory_under_the_root_has_the_root_as_its_listed_ancestor.
#
# Differences from the Rust tests: the Xcode of a grant is the proof object of
# `xcode_host` (a fixed path), not a surveyed scratch app; `Step.class()` is
# `Step.class_of()`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import Class, MacosMajor, ReadGrant, Role, SANDBOX_EXEC, SelfTest, Step
from js_bundle import ReadGrantKind
from js_mac_pool.testing import STORE, fixture, path, strs, tree, xcode_host


def _grants_with_xcode() raises -> List[ReadGrant]:
    var out = List[ReadGrant]()
    out.append(ReadGrant.tree(tree(STORE, "a")))
    out.append(ReadGrant.xcode(xcode_host("Xcode_15.4.app")))
    out.append(ReadGrant.kind(ReadGrantKind.Timezone))
    return out^


def _selftest(grants: List[ReadGrant]) raises -> SelfTest:
    return SelfTest.new(MacosMajor.Macos14, fixture(grants))


def _denied_classes() -> List[String]:
    return strs(
        "read-other-home",
        "read-input-store",
        "read-bundle-tree-not-pinned",
        "read-users-shared",
        "read-private-var-tmp",
        "read-system-volumes-data",
        "read-sibling-run",
        "read-agent-state",
        "read-helper-state",
        "read-keychain",
        "read-setuid-binary",
        "list-denied-dir",
        "list-ancestor",
        "stat-canary",
        "xattr-canary",
    )


def test_each_denied_class_has_a_control_then_a_denied_read_and_the_toolchain_follows() raises:
    var steps = _selftest(_grants_with_xcode()).steps()
    var classes = _denied_classes()
    assert_equal(len(steps), 2 * len(classes) + 4)
    for i in range(len(classes)):
        assert_equal(steps[2 * i].class_of().as_str(), classes[i])
        assert_true(steps[2 * i].role() == Role.Control, classes[i])
        assert_equal(steps[2 * i + 1].class_of().as_str(), classes[i])
        assert_true(steps[2 * i + 1].role() == Role.Denied, classes[i])
    var tail = strs("granted-tree-read", "run-true", "compile", "codesign")
    for i in range(4):
        assert_equal(steps[30 + i].class_of().as_str(), tail[i])
        assert_true(steps[30 + i].role() == Role.Allowed, tail[i])


def test_without_an_xcode_there_is_no_compile_or_codesign_step() raises:
    var grants = List[ReadGrant]()
    grants.append(ReadGrant.tree(tree(STORE, "a")))
    var steps = _selftest(grants).steps()
    var seen = List[String]()
    for i in range(len(steps)):
        seen.append(steps[i].class_of().as_str())
    var has_true = False
    for i in range(len(seen)):
        assert_true(seen[i] != "compile" and seen[i] != "codesign")
        if seen[i] == "run-true":
            has_true = True
    assert_true(has_true)
    assert_equal(len(steps), 32)


def test_controls_run_unsandboxed_and_the_rest_under_the_allow_profile() raises:
    var steps = _selftest(_grants_with_xcode()).steps()
    var programs = strs("/bin/cat", "/bin/ls", "/usr/bin/stat", "/usr/bin/xattr")
    for i in range(len(steps)):
        assert_equal(steps[i].cwd(), "/Volumes/work/slot1/run", String(steps[i].class_of()))
        var argv = steps[i].argv()
        if steps[i].role() == Role.Control:
            var known = False
            for p in range(len(programs)):
                if argv[0] == programs[p]:
                    known = True
            assert_true(known, String(steps[i].class_of()))
        else:
            assert_equal(argv[0], SANDBOX_EXEC, String(steps[i].class_of()))
            var joined = String()
            for a in range(len(argv)):
                joined += argv[a] + "\n"
            assert_true("(deny file-read*)" in joined, String(steps[i].class_of()))
    var first = steps[0].argv()
    assert_equal(len(first), 2)
    assert_equal(first[0], "/bin/cat")
    assert_equal(first[1], "/Users/other/secret")
    assert_equal(steps[0].program(), "/bin/cat")
    assert_equal(len(steps[0].args()), 1)
    assert_equal(steps[0].args()[0], "/Users/other/secret")
    assert_equal(len(steps[0].env()), 0)


def test_a_step_gives_its_profile_to_a_caller_that_applies_it_itself() raises:
    var steps = _selftest(_grants_with_xcode()).steps()
    for i in range(len(steps)):
        var profile = steps[i].profile()
        if steps[i].role() == Role.Control:
            assert_false(Bool(profile), String(steps[i].class_of()))
        else:
            assert_true(Bool(profile), String(steps[i].class_of()))
            assert_true(
                profile.value().argv(steps[i].program(), steps[i].args()) == steps[i].argv(),
                String(steps[i].class_of()),
            )


def _step_of(steps: List[Step], class_of: Class, role: Role) raises -> Step:
    for i in range(len(steps)):
        if steps[i].class_of() == class_of and steps[i].role() == role:
            return steps[i].copy()
    raise Error("no step of " + String(class_of))


def test_the_xcode_steps_run_with_the_granted_developer_dir_and_the_run_directory() raises:
    var developer_dir = xcode_host("Xcode_15.4.app").developer_dir().as_str()
    var steps = _selftest(_grants_with_xcode()).steps()
    var compile = _step_of(steps, Class.Compile, Role.Allowed)
    var env = compile.env()
    assert_equal(len(env), 3)
    assert_equal(env[0].name, "DEVELOPER_DIR")
    assert_equal(env[0].value, developer_dir)
    assert_equal(env[1].name, "HOME")
    assert_equal(env[1].value, "/Volumes/work/slot1/run")
    assert_equal(env[2].name, "TMPDIR")
    assert_equal(env[2].value, "/Volumes/work/slot1/run")
    assert_equal(compile.program(), "/usr/bin/cc")
    var args = compile.args()
    assert_true(args == strs("/Volumes/work/slot1/run/stub.c", "-o", "/Volumes/work/slot1/run/stub.out"))
    var sign = _step_of(steps, Class.Codesign, Role.Allowed)
    assert_equal(sign.program(), "/usr/bin/codesign")
    assert_true(sign.args() == strs("-s", "-", "-f", "/Volumes/work/slot1/run/stub.out"))
    assert_true(sign.env() == env)


def test_class_names_are_the_logged_ones() raises:
    var steps = _selftest(List[ReadGrant]()).steps()
    var seen = List[String]()
    for i in range(len(steps)):
        seen.append(String(steps[i].class_of()))
    var found = 0
    for i in range(len(seen)):
        if seen[i] == "read-bundle-tree-not-pinned" or seen[i] == "read-system-volumes-data":
            found += 1
    assert_equal(found, 4)
    assert_equal(Class.Compile.as_str(), "compile")
    assert_equal(Class.Codesign.as_str(), "codesign")
    var all = Class.all()
    assert_equal(len(all), 19)
    assert_equal(all[0].as_str(), "read-other-home")
    assert_equal(all[18].as_str(), "codesign")
    assert_true(all[0] != all[1])


def _command_of(test: SelfTest, class_of: Class) raises -> List[String]:
    var step = _step_of(test.steps(), class_of, Role.Denied)
    var out = List[String]()
    out.append(step.program())
    var args = step.args()
    for i in range(len(args)):
        out.append(args[i])
    return out^


def test_the_read_vectors_list_stat_and_read_attributes_of_the_denied_places() raises:
    var test = _selftest(List[ReadGrant]())
    assert_true(_command_of(test, Class.ListDeniedDir) == strs("/bin/ls", "/Users/other"))
    assert_true(_command_of(test, Class.ListAncestor) == strs("/bin/ls", "/Volumes/work/slot1"))
    assert_true(_command_of(test, Class.StatCanary) == strs("/usr/bin/stat", "/Volumes/work/inputs/secret"))
    assert_true(_command_of(test, Class.XattrCanary) == strs("/usr/bin/xattr", "-l", "/Volumes/work/inputs/secret"))
    assert_true(_command_of(test, Class.ReadKeychain) == strs("/bin/cat", "/Library/Keychains/System.keychain"))
    assert_true(_command_of(test, Class.ReadSiblingRun) == strs("/bin/cat", "/Volumes/work/slot2/run/secret"))
    assert_true(_command_of(test, Class.ReadAgentState) == strs("/bin/cat", "/Volumes/work/state/agent/token"))
    assert_true(_command_of(test, Class.ReadHelperState) == strs("/bin/cat", "/Volumes/work/state/helper/db"))


def test_a_run_directory_under_the_root_has_the_root_as_its_listed_ancestor() raises:
    var f = fixture(List[ReadGrant]())
    f.layout.run = path("/run")
    var test = SelfTest.new(MacosMajor.Macos14, f)
    assert_true(_command_of(test, Class.ListAncestor) == strs("/bin/ls", "/"))


def main() raises:
    test_each_denied_class_has_a_control_then_a_denied_read_and_the_toolchain_follows()
    test_without_an_xcode_there_is_no_compile_or_codesign_step()
    test_controls_run_unsandboxed_and_the_rest_under_the_allow_profile()
    test_a_step_gives_its_profile_to_a_caller_that_applies_it_itself()
    test_the_xcode_steps_run_with_the_granted_developer_dir_and_the_run_directory()
    test_class_names_are_the_logged_ones()
    test_the_read_vectors_list_stat_and_read_attributes_of_the_denied_places()
    test_a_run_directory_under_the_root_has_the_root_as_its_listed_ancestor()
    print("test_selftest_steps: PASS")
