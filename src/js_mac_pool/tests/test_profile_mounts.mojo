# =============================================================================
# test_profile_mounts.mojo: mount grants and the bounds of the lists of a
# policy.
#
# Ports these tests of crates/js-mac-pool/tests/profile.rs, in its order:
# lists_over_the_bound_are_refused_where_they_grow,
# a_layout_over_the_bound_is_refused,
# mount_grants_follow_the_denies_the_exec_denies_follow_the_grants_and_the_floor_is_last,
# only_the_write_mount_is_writable_and_only_the_no_exec_mount_is_exec_denied and
# a_layout_with_more_mounts_than_the_bound_is_refused.
#
# Differences from the Rust tests: a refusal is caught by `refusal_of`, which
# answers the `PolicyError` of a build or narrowing, or fails the test.
#
# Tests with no Rust counterpart: a_mount_grant_is_ordered_by_path_then_write_then_no_exec
# and a_policy_error_of_a_list_names_the_list.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import MAX_LISTED, MountGrant, Narrowing, Net, Policy, PolicyError, SlotLayout
from js_mac_pool.testing import FLOOR_TEXT, caps, count_of, find_in, layout, many_paths, mount, mounted, rfind_in, text_of


def _base_refusal(var layout: SlotLayout) raises -> PolicyError:
    try:
        _ = Policy.base(layout^, caps(Net.off()))
    except e:
        return e^
    raise Error("the layout was accepted")


def _narrow_refusal(policy: Policy, var narrowing: Narrowing) raises -> PolicyError:
    try:
        _ = policy.narrowed(narrowing^)
    except e:
        return e^
    raise Error("the narrowing was accepted")


def _narrows(policy: Policy, var narrowing: Narrowing) -> Bool:
    try:
        _ = policy.narrowed(narrowing^)
    except:
        return False
    return True


def test_lists_over_the_bound_are_refused_where_they_grow() raises:
    var at_bound = layout()
    at_bound.inputs = many_paths(MAX_LISTED, "in")
    at_bound.read_denies = many_paths(MAX_LISTED, "rd")
    var policy = Policy.base(at_bound^, caps(Net.off()))

    var repeated = Narrowing()
    repeated.protect = many_paths(1, "in")
    repeated.deny_read = many_paths(1, "rd")
    assert_true(_narrows(policy, repeated^), "an entry already listed does not grow the list")

    var more_inputs = Narrowing()
    more_inputs.protect = many_paths(1, "more")
    assert_true(_narrow_refusal(policy, more_inputs^) == PolicyError.too_many("inputs"))

    var more_denies = Narrowing()
    more_denies.deny_read = many_paths(1, "more")
    assert_true(_narrow_refusal(policy, more_denies^) == PolicyError.too_many("read denies"))


def test_a_layout_over_the_bound_is_refused() raises:
    var big = layout()
    big.inputs = many_paths(MAX_LISTED + 1, "in")
    assert_true(_base_refusal(big^) == PolicyError.too_many("inputs"))


def test_mount_grants_follow_the_denies_the_exec_denies_follow_the_grants_and_the_floor_is_last() raises:
    var text = text_of(Policy.base(mounted(), caps(Net.off())))
    var denies = find_in(text, '(deny file-write* (subpath (param "RD_1")))')
    var in_deny = find_in(text, '(deny file-write* (subpath (param "IN_0")))')
    if in_deny > denies:
        denies = in_deny
    var first_grant = find_in(text, '(allow file-read* (subpath (param "GR_0")))')
    var last_grant = rfind_in(text, '(allow file-write* (subpath (param "GR_1")))')
    var first_exec = find_in(text, '(deny process-exec* (subpath (param "GR_0")))')
    var last_exec = rfind_in(text, '(deny file-map-executable (subpath (param "GR_0")))')
    var network = find_in(text, "(deny network*)")
    assert_true(denies >= 0 and first_grant >= 0 and last_grant >= 0 and first_exec >= 0 and last_exec >= 0)
    assert_true(denies < first_grant)
    assert_true(last_grant < first_exec)
    assert_true(last_exec < network)
    assert_true(text.endswith(FLOOR_TEXT))


def test_only_the_write_mount_is_writable_and_only_the_no_exec_mount_is_exec_denied() raises:
    var text = text_of(Policy.base(mounted(), caps(Net.off())))
    assert_equal(count_of(text, '(allow file-write* (subpath (param "GR_'), 1)
    assert_false('(allow file-write* (subpath (param "GR_0")))' in text)
    assert_equal(count_of(text, '(deny process-exec* (subpath (param "GR_'), 1)
    assert_false('(deny process-exec* (subpath (param "GR_1")))' in text)


def _many_mounts(n: Int) raises -> List[MountGrant]:
    var out = List[MountGrant]()
    for i in range(n):
        out.append(mount("/Volumes/m/" + String(i), False, True))
    return out^


def test_a_layout_with_more_mounts_than_the_bound_is_refused() raises:
    var at_bound = layout()
    at_bound.mounts = _many_mounts(MAX_LISTED)
    _ = Policy.base(at_bound^, caps(Net.off()))
    var over = layout()
    over.mounts = _many_mounts(MAX_LISTED + 1)
    assert_true(_base_refusal(over^) == PolicyError.too_many("mounts"))


def test_a_mount_grant_is_ordered_by_path_then_write_then_no_exec() raises:
    var a = mount("/Volumes/a", True, True)
    var b = mount("/Volumes/b", False, False)
    assert_true(a < b)
    assert_true(b > a)
    assert_true(mount("/Volumes/a", False, True) < mount("/Volumes/a", True, False))
    assert_true(mount("/Volumes/a", True, False) < mount("/Volumes/a", True, True))
    assert_true(mount("/Volumes/a", True, True) == a)
    assert_true(mount("/Volumes/a", True, False) != a)
    assert_true(a <= a and a >= a)


def test_a_policy_error_of_a_list_names_the_list() raises:
    assert_equal(String(PolicyError.too_many("trees")), "too many entries in trees")
    assert_equal(String(PolicyError.too_many("read denies")), "too many entries in read denies")
    assert_true(PolicyError.too_many("a") != PolicyError.too_many("b"))


def main() raises:
    test_lists_over_the_bound_are_refused_where_they_grow()
    test_a_layout_over_the_bound_is_refused()
    test_mount_grants_follow_the_denies_the_exec_denies_follow_the_grants_and_the_floor_is_last()
    test_only_the_write_mount_is_writable_and_only_the_no_exec_mount_is_exec_denied()
    test_a_layout_with_more_mounts_than_the_bound_is_refused()
    test_a_mount_grant_is_ordered_by_path_then_write_then_no_exec()
    test_a_policy_error_of_a_list_names_the_list()
    print("test_profile_mounts: PASS")
