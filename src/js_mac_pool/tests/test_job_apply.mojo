# =============================================================================
# test_job_apply.mojo: what applying a profile inside the run's own process
# takes: the text and the parameters as strings checked for a NUL byte.
#
# Ports these tests of crates/js-mac-pool/tests/job_profile.rs, in its order:
# the_apply_strings_are_the_text_and_each_name_then_value and
# a_nul_in_the_text_or_a_parameter_is_refused_before_the_apply.
#
# Differences from the Rust tests: Rust holds the strings as C strings
# (`CString`); here they are `String`s checked for NUL when `SandboxInit` is
# made, and `text()` and `params()` answer them.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_mac_pool import InitError, MountGrant, MountTrees, Net, Param, SandboxInit
from js_mac_pool.testing import JOB, MOUNT_ROOT, OUT, TREE_A, job, job_trees, profile_of, rw_mount, strs


def _params(*pairs: String) -> List[Param]:
    """Parameters from names and values listed in turn."""
    var out = List[Param]()
    var at = 0
    var name = String()
    for item in pairs:
        if at % 2 == 0:
            name = String(item)
        else:
            out.append(Param(name, String(item)))
        at += 1
    return out^


def _init_refusal(text: String, var params: List[Param]) -> Optional[InitError]:
    try:
        _ = SandboxInit.new(text, params)
    except e:
        return Optional[InitError](e^)
    return None


def test_the_apply_strings_are_the_text_and_each_name_then_value() raises:
    var mounts = List[MountGrant]()
    mounts.append(rw_mount())
    var profile = profile_of(job(Optional[MountTrees](job_trees(strs(TREE_A))), mounts^), Net.off())
    var init = profile.sandbox_init()
    assert_equal(init.text(), profile.text())
    var flat = init.params()
    assert_equal(len(flat), 8)
    var want = strs("RUN", JOB, "MOUNT", MOUNT_ROOT, "MT_0", TREE_A, "GR_0", OUT)
    for i in range(len(want)):
        assert_equal(flat[i], want[i])


def test_a_nul_in_the_text_or_a_parameter_is_refused_before_the_apply() raises:
    var good = _params("RUN", JOB)
    assert_true(not Bool(_init_refusal("(version 1)", good.copy())))
    var nul = chr(0)
    var text = _init_refusal("(version 1)" + nul + "(allow default)", good.copy())
    assert_true(Bool(text))
    assert_true(text.value() == InitError.text_nul())
    var value = _init_refusal("(version 1)", _params("RUN", JOB, "MT_0", "/a" + nul + "b"))
    assert_true(Bool(value))
    assert_true(value.value() == InitError.param_nul("MT_0"))
    var name = _init_refusal("(version 1)", _params("A" + nul + "B", "/a"))
    assert_true(Bool(name))
    assert_true(name.value() == InitError.param_nul("A\\0B"))
    assert_equal(String(InitError.text_nul()), "the profile text holds a NUL byte")
    assert_equal(String(InitError.param_nul("MT_0")), "the profile parameter MT_0 holds a NUL byte")
    assert_true(InitError.text_nul() != InitError.param_nul("MT_0"))
    assert_true(InitError.param_nul("A") != InitError.param_nul("B"))


def main() raises:
    test_the_apply_strings_are_the_text_and_each_name_then_value()
    test_a_nul_in_the_text_or_a_parameter_is_refused_before_the_apply()
    print("test_job_apply: PASS")
