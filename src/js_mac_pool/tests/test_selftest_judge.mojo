# =============================================================================
# test_selftest_judge.mojo: how the start-up self-test is judged: an outcome read
# from an exit code and the kernel's words, and the assurance only a clean run earns.
#
# Ports these tests of crates/js-mac-pool/tests/selftest.rs, in its order:
# a_run_where_every_step_does_what_its_role_says_earns_the_assurance,
# a_readable_canary_refuses_the_assurance,
# a_broken_control_refuses_the_assurance_even_when_the_denial_held,
# a_blocked_toolchain_step_refuses_the_assurance,
# a_profile_that_fails_to_start_cannot_pass_as_everything_denied,
# a_denied_step_passes_only_when_the_kernel_refused_it,
# an_outcome_is_read_from_the_exit_code_and_the_kernels_words,
# missing_results_fail_and_extra_results_are_ignored and
# every_failure_is_listed_in_step_order_and_says_why.
#
# Differences from the Rust tests: `judge` raises `Failures` (what Rust returns as
# `Err(Vec<Failure>)`); a table row's exit code is `Optional[Int]`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bundle import ReadGrantKind
from js_mac_pool import Class, Failure, Failures, MacosMajor, Outcome, ReadGrant, Role, SelfTest, Why
from js_mac_pool.testing import STORE, fixture, tree, xcode_host


def _selftest(grants: List[ReadGrant]) raises -> SelfTest:
    return SelfTest.new(MacosMajor.Macos14, fixture(grants))


def _right(test: SelfTest) -> List[Outcome]:
    var steps = test.steps()
    var out = List[Outcome]()
    for i in range(len(steps)):
        if steps[i].role() == Role.Denied:
            out.append(Outcome.Refused)
        else:
            out.append(Outcome.Success)
    return out^


def _index_of(test: SelfTest, class_of: Class, role: Role) raises -> Int:
    var steps = test.steps()
    for i in range(len(steps)):
        if steps[i].class_of() == class_of and steps[i].role() == role:
            return i
    raise Error("no step of " + String(class_of))


def _failures(test: SelfTest, ran: List[Outcome]) raises -> List[Failure]:
    try:
        _ = test.judge(ran)
    except e:
        return e.list.copy()
    raise Error("the run earned the assurance")


def test_a_run_where_every_step_does_what_its_role_says_earns_the_assurance() raises:
    var test = _selftest(List[ReadGrant]())
    var assurance = test.judge(_right(test))
    assert_true(assurance.major() == MacosMajor.Macos14)


def test_a_readable_canary_refuses_the_assurance() raises:
    var test = _selftest(List[ReadGrant]())
    var ran = _right(test)
    ran[_index_of(test, Class.ReadUsersShared, Role.Denied)] = Outcome.Success
    var failures = _failures(test, ran)
    assert_equal(len(failures), 1)
    assert_true(failures[0] == Failure(Class.ReadUsersShared, Why.Readable))


def test_a_broken_control_refuses_the_assurance_even_when_the_denial_held() raises:
    var test = _selftest(List[ReadGrant]())
    var ran = _right(test)
    ran[_index_of(test, Class.ReadSetuidBinary, Role.Control)] = Outcome.Failed
    var failures = _failures(test, ran)
    assert_equal(len(failures), 1)
    assert_true(failures[0] == Failure(Class.ReadSetuidBinary, Why.ControlFailed))


def test_a_blocked_toolchain_step_refuses_the_assurance() raises:
    var grants = List[ReadGrant]()
    grants.append(ReadGrant.tree(tree(STORE, "a")))
    grants.append(ReadGrant.xcode(xcode_host("Xcode_15.4.app")))
    grants.append(ReadGrant.kind(ReadGrantKind.Timezone))
    var test = _selftest(grants)
    var steps = test.steps()
    var allowed = List[Int]()
    for i in range(len(steps)):
        if steps[i].role() == Role.Allowed:
            allowed.append(i)
    assert_equal(len(allowed), 4)
    for k in range(len(allowed)):
        var ran = _right(test)
        ran[allowed[k]] = Outcome.Refused
        var failures = _failures(test, ran)
        assert_equal(len(failures), 1)
        assert_true(failures[0].why == Why.Blocked)
        assert_true(failures[0].class_of == steps[allowed[k]].class_of())


def test_a_profile_that_fails_to_start_cannot_pass_as_everything_denied() raises:
    var test = _selftest(List[ReadGrant]())
    var steps = test.steps()
    var ran = List[Outcome]()
    for i in range(len(steps)):
        if steps[i].role() == Role.Control:
            ran.append(Outcome.Success)
        else:
            ran.append(Outcome.Failed)
    var failures = _failures(test, ran)
    var no_denial = 0
    var blocked = List[Class]()
    for i in range(len(failures)):
        if failures[i].why == Why.NoDenial:
            no_denial += 1
        if failures[i].why == Why.Blocked:
            blocked.append(failures[i].class_of.copy())
    assert_equal(no_denial, 15)
    assert_equal(len(blocked), 2)
    assert_true(blocked[0] == Class.GrantedTreeRead)
    assert_true(blocked[1] == Class.RunTrue)
    assert_equal(len(failures), 17)


def test_a_denied_step_passes_only_when_the_kernel_refused_it() raises:
    var test = _selftest(List[ReadGrant]())
    var index = _index_of(test, Class.ListAncestor, Role.Denied)
    var outcomes = List[Outcome]()
    outcomes.append(Outcome.Success)
    outcomes.append(Outcome.Failed)
    var whys = List[Why]()
    whys.append(Why.Readable)
    whys.append(Why.NoDenial)
    for i in range(2):
        var ran = _right(test)
        ran[index] = outcomes[i]
        var failures = _failures(test, ran)
        assert_equal(len(failures), 1)
        assert_true(failures[0] == Failure(Class.ListAncestor, whys[i]))


def _from(code: Optional[Int], stderr: String) -> Outcome:
    return Outcome.from_exit(code, stderr)


def test_an_outcome_is_read_from_the_exit_code_and_the_kernels_words() raises:
    assert_true(_from(0, "") == Outcome.Success)
    assert_true(_from(0, "Operation not permitted") == Outcome.Success)
    assert_true(_from(1, "cat: x: Operation not permitted") == Outcome.Refused)
    assert_true(_from(1, "cat: x: No such file or directory") == Outcome.Failed)
    assert_true(_from(127, "") == Outcome.Failed)
    assert_true(_from(None, "Operation not permitted") == Outcome.Failed)
    assert_true(_from(1, "xattr: [Errno 1] Operation not permitted: '/x'") == Outcome.Refused)
    assert_true(_from(1, "note: Operation not permitted is what a refusal says") == Outcome.Failed)
    assert_true(_from(65, "sandbox-exec: /tmp/x: Operation not permitted") == Outcome.Failed)
    assert_true(
        _from(1, "sandbox-exec: apply: Operation not permitted\nls: /x: Operation not permitted") == Outcome.Refused
    )
    assert_true(_from(1, "Operation not permitted") == Outcome.Failed)


def test_missing_results_fail_and_extra_results_are_ignored() raises:
    var test = _selftest(List[ReadGrant]())
    var ran = _right(test)
    _ = ran.pop()
    _ = ran.pop()
    var failures = _failures(test, ran)
    assert_equal(len(failures), 2)
    assert_true(failures[0] == Failure(Class.GrantedTreeRead, Why.NotRun))
    assert_true(failures[1] == Failure(Class.RunTrue, Why.NotRun))
    var extra = _right(test)
    extra.append(Outcome.Success)
    extra.append(Outcome.Failed)
    _ = test.judge(extra)
    assert_equal(len(_failures(test, List[Outcome]())), len(test.steps()))


def test_every_failure_is_listed_in_step_order_and_says_why() raises:
    var test = _selftest(List[ReadGrant]())
    var all_refused = List[Outcome]()
    for _ in range(len(test.steps())):
        all_refused.append(Outcome.Refused)
    var failures = _failures(test, all_refused)
    assert_equal(len(failures), 15 + 2)
    assert_equal(String(failures[0]), "read-other-home: the control without the sandbox failed")
    assert_equal(String(failures[15]), "granted-tree-read: blocked by the profile")
    assert_equal(String(Why.NoDenial), "failed without being refused")
    assert_equal(String(Why.NotRun), "no result reported")
    assert_equal(String(Why.Readable), "readable under the profile")
    var raised = Failures(failures^)
    assert_true(String(raised).startswith("read-other-home: the control without the sandbox failed; "))


def main() raises:
    test_a_run_where_every_step_does_what_its_role_says_earns_the_assurance()
    test_a_readable_canary_refuses_the_assurance()
    test_a_broken_control_refuses_the_assurance_even_when_the_denial_held()
    test_a_blocked_toolchain_step_refuses_the_assurance()
    test_a_profile_that_fails_to_start_cannot_pass_as_everything_denied()
    test_a_denied_step_passes_only_when_the_kernel_refused_it()
    test_an_outcome_is_read_from_the_exit_code_and_the_kernels_words()
    test_missing_results_fail_and_extra_results_are_ignored()
    test_every_failure_is_listed_in_step_order_and_says_why()
    print("test_selftest_judge: PASS")
