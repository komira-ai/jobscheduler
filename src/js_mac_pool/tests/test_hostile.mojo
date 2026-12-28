# =============================================================================
# test_hostile.mojo: paths that look like profile syntax must not change the
# profile text: they are only parameter values.
#
# Ports these tests of crates/js-mac-pool/tests/hostile.rs, in its order:
# paths_that_look_like_profile_syntax_never_enter_the_profile_text and
# hostile_tree_and_mount_paths_never_enter_the_profile_text.
#
# The other tests of that file are in test_path.mojo (paths, ports, children,
# `under`) and test_tool.mojo (programs, PATH directories and their errors).
#
# Differences from the Rust tests: Rust's profile-syntax list `HOSTILE` is
# `hostile()` here; a NUL byte is built with `chr(0)`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import (
    AbsPath,
    Caps,
    MountGrant,
    MountTrees,
    Net,
    PathError,
    Policy,
    Profile,
    ReadModel,
    SlotLayout,
)
from js_mac_pool.testing import hostile, ports, u16s


def _layout(run: String, entry: String, input: String, deny: String) raises -> SlotLayout:
    var inputs = List[AbsPath]()
    inputs.append(AbsPath.parse(input))
    var denies = List[AbsPath]()
    denies.append(AbsPath.parse(deny))
    return SlotLayout(
        AbsPath.parse(run),
        Optional[AbsPath](AbsPath.parse(entry)),
        inputs^,
        denies^,
        List[MountGrant](),
        Optional[MountTrees](),
    )


def _profile(layout: SlotLayout) raises -> Profile:
    return Profile.for_policy(Policy.base(layout.copy(), Caps(Net.loopback(), ReadModel.Open)))


def test_paths_that_look_like_profile_syntax_never_enter_the_profile_text() raises:
    var plain = _profile(_layout("/Volumes/r", "/Volumes/e", "/Volumes/i", "/Volumes/d"))
    var texts = hostile()
    assert_equal(len(texts), 10)
    for i in range(len(texts)):
        var text = texts[i]
        var profile = _profile(_layout(text, text, text, text))
        assert_equal(profile.text(), plain.text(), text)
        assert_false(text in profile.text(), text)
        var values = List[String]()
        for p in range(len(profile.params())):
            values.append(profile.params()[p].value)
        assert_equal(len(values), 4, text)
        for p in range(4):
            assert_equal(values[p], text)


def _tree_layout(root: String) raises -> SlotLayout:
    var list = List[AbsPath]()
    list.append(AbsPath.parse(root + "/t0"))
    list.append(AbsPath.parse(root + "/t1"))
    var trees = MountTrees.new(AbsPath.parse(root), list^)
    var mounts = List[MountGrant]()
    mounts.append(MountGrant(AbsPath.parse(root + "-rw"), True, False))
    return SlotLayout(
        AbsPath.parse("/Volumes/run"),
        Optional[AbsPath](),
        List[AbsPath](),
        List[AbsPath](),
        mounts^,
        Optional[MountTrees](trees^),
    )


def _remote_profile(layout: SlotLayout) raises -> Profile:
    return Profile.for_policy(Policy.base(layout.copy(), Caps(Net.remote(ports(u16s(443))), ReadModel.Open)))


def test_hostile_tree_and_mount_paths_never_enter_the_profile_text() raises:
    var plain = _remote_profile(_tree_layout("/Volumes/r"))
    var texts = hostile()
    for i in range(len(texts)):
        var text = texts[i]
        var profile = _remote_profile(_tree_layout(text))
        assert_equal(profile.text(), plain.text(), text)
        assert_false(text in profile.text(), text)
        var values = List[String]()
        for p in range(len(profile.params())):
            values.append(profile.params()[p].value)
        var want = List[String]()
        want.append("/Volumes/run")
        want.append(text)
        want.append(text + "/t0")
        want.append(text + "/t1")
        want.append(text + "-rw")
        assert_true(values == want, text)
    var nul = chr(0)
    var nuls = List[String]()
    nuls.append("/Volumes/r" + nul + "/t0")
    nuls.append("/Volumes/r/t" + nul)
    nuls.append("/Volumes/r-rw" + nul)
    for i in range(len(nuls)):
        var refused = False
        try:
            _ = AbsPath.parse(nuls[i])
        except e:
            refused = e == PathError.control()
        assert_true(refused, "a NUL byte in a path is refused")


def main() raises:
    test_paths_that_look_like_profile_syntax_never_enter_the_profile_text()
    test_hostile_tree_and_mount_paths_never_enter_the_profile_text()
    print("test_hostile: PASS")
