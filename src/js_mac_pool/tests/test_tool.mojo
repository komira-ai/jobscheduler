# =============================================================================
# test_tool.mojo: the program of a run (an entrypoint that is a regular file of a
# pinned tree), the directories of `PATH`, and the texts of their refusals.
#
# Ports these tests of crates/js-mac-pool/tests/hostile.rs, in its order:
# a_program_is_an_entrypoint_that_is_a_regular_file_of_a_pinned_tree,
# programs_that_are_not_pinned_regular_entrypoints_are_refused,
# with_no_tree_pinned_no_entrypoint_is_a_program,
# a_path_directory_must_be_an_absolute_real_directory and
# every_tool_error_says_what_is_wrong.
#
# Differences from the Rust tests: the entrypoints are a list of names and paths
# (`Entrypoint`); the kind of an unreadable path is an `IoKind` (`NotFound` for a
# missing file); the scratch store is made with the `Scratch` helper.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_mac_pool import BUNDLE_PREFIX, Entrypoint, Param, PathError, PinnedTree, ToolError, ToolPath, check_path_dirs
from js_mac_pool._fs import IoKind
from js_mac_pool.testing import Scratch, diff_id, tree


struct Bundle(Movable):
    """A store with a pinned tree and an unpinned one, and the entrypoints of a bundle that holds a good one and the
    hostile shapes of 5.4."""

    var scratch: Scratch
    var pinned: List[PinnedTree]
    var entrypoints: List[Entrypoint]
    var other: String

    def __init__(out self) raises:
        var scratch = Scratch()
        var store = scratch.abs("store")
        var pinned = PinnedTree.new(store, diff_id("a"))
        var other = PinnedTree.new(store, diff_id("b"))
        var mine = pinned.path().as_str()
        var theirs = other.path().as_str()
        var cut = scratch.root.byte_length() + 1
        _ = scratch.file(String(mine[byte=cut:]) + "/bin/tool", "#!/bin/sh\n")
        _ = scratch.file(String(theirs[byte=cut:]) + "/bin/tool", "#!/bin/sh\n")
        scratch.link(String(mine[byte=cut:]) + "/bin/link", mine + "/bin/tool")
        scratch.link(String(mine[byte=cut:]) + "/escape", theirs + "/bin")
        var entrypoints = List[Entrypoint]()
        entrypoints.append(Entrypoint("tool", mine + "/bin/tool"))
        entrypoints.append(Entrypoint("other", theirs + "/bin/tool"))
        entrypoints.append(Entrypoint("link", mine + "/bin/link"))
        entrypoints.append(Entrypoint("dir", mine + "/bin"))
        entrypoints.append(Entrypoint("gone", mine + "/bin/gone"))
        entrypoints.append(Entrypoint("out", mine + "/escape/tool"))
        entrypoints.append(Entrypoint("relative", "bin/tool"))
        var list = List[PinnedTree]()
        list.append(pinned^)
        self.scratch = scratch^
        self.pinned = list^
        self.entrypoints = entrypoints^
        self.other = theirs + "/bin/tool"


def _refusal(program: String, b: Bundle) raises -> ToolError:
    try:
        _ = ToolPath.from_entrypoint(program, b.entrypoints, b.pinned)
    except e:
        return e^
    raise Error("the program was accepted: " + program)


def test_a_program_is_an_entrypoint_that_is_a_regular_file_of_a_pinned_tree() raises:
    var b = Bundle()
    var tool = ToolPath.from_entrypoint("@bundle/tool", b.entrypoints, b.pinned)
    assert_equal(tool.path().as_str(), b.entrypoints[0].path)
    assert_equal(BUNDLE_PREFIX, "@bundle/")
    assert_true(tool == ToolPath.from_entrypoint("@bundle/tool", b.entrypoints, b.pinned))


def test_programs_that_are_not_pinned_regular_entrypoints_are_refused() raises:
    var b = Bundle()
    assert_true(_refusal("tool", b) == ToolError.not_bundle_ref("tool"))
    assert_true(_refusal("/usr/bin/cc", b) == ToolError.not_bundle_ref("/usr/bin/cc"))
    assert_true(_refusal("@bundle", b) == ToolError.not_bundle_ref("@bundle"))
    assert_true(_refusal("@bundle/", b) == ToolError.no_such_entrypoint(""))
    assert_true(_refusal("@bundle/missing", b) == ToolError.no_such_entrypoint("missing"))
    assert_true(_refusal("@bundle/../tool", b) == ToolError.no_such_entrypoint("../tool"))
    assert_true(_refusal("@bundle/relative", b) == ToolError.bad_path(PathError.not_absolute()))
    assert_true(_refusal("@bundle/other", b) == ToolError.unpinned_tree(b.other))
    assert_true(_refusal("@bundle/link", b) == ToolError.symlink())
    assert_true(_refusal("@bundle/dir", b) == ToolError.not_regular())
    assert_true(_refusal("@bundle/gone", b) == ToolError.unreadable(IoKind.NotFound))
    assert_true(_refusal("@bundle/out", b) == ToolError.leaves_tree())


def test_with_no_tree_pinned_no_entrypoint_is_a_program() raises:
    var b = Bundle()
    var none = List[PinnedTree]()
    var refused = False
    try:
        _ = ToolPath.from_entrypoint("@bundle/tool", b.entrypoints, none)
    except e:
        refused = e == ToolError.unpinned_tree(b.entrypoints[0].path)
    assert_true(refused)
    var elsewhere = List[PinnedTree]()
    elsewhere.append(tree("/Volumes/work/store", "a"))
    var elsewhere_refused = False
    try:
        _ = ToolPath.from_entrypoint("@bundle/tool", b.entrypoints, elsewhere)
    except e:
        elsewhere_refused = e == ToolError.unpinned_tree(b.entrypoints[0].path)
    assert_true(elsewhere_refused)


def _env(value: String) -> List[Param]:
    var out = List[Param]()
    out.append(Param("PATH", value))
    return out^


def _path_refusal(env: List[Param]) raises -> ToolError:
    try:
        check_path_dirs(env)
    except e:
        return e^
    raise Error("the PATH was accepted")


def test_a_path_directory_must_be_an_absolute_real_directory() raises:
    var scratch = Scratch()
    var real = scratch.dir("real")
    var file = scratch.file("file", "")
    scratch.link("link", real)
    var link = scratch.root + "/link"
    check_path_dirs(_env(real))
    check_path_dirs(_env(real + ":" + real))
    check_path_dirs(List[Param]())
    var home = List[Param]()
    home.append(Param("HOME", "relative"))
    check_path_dirs(home)
    assert_true(_path_refusal(_env(link)) == ToolError.path_entry_symlink(link))
    assert_true(_path_refusal(_env(file)) == ToolError.path_entry_not_dir(file))
    assert_true(_path_refusal(_env(real + ":" + link)) == ToolError.path_entry_symlink(link))
    assert_true(_path_refusal(_env(scratch.root + "/missing")) == ToolError.unreadable(IoKind.NotFound))
    assert_true(_path_refusal(_env("bin")) == ToolError.bad_path(PathError.not_absolute()))
    assert_true(_path_refusal(_env("")) == ToolError.bad_path(PathError.not_absolute()))
    assert_true(_path_refusal(_env(real + ":")) == ToolError.bad_path(PathError.not_absolute()))
    assert_true(_path_refusal(_env(file + "/inside")) == ToolError.unreadable(IoKind.NotADirectory))


def test_every_tool_error_says_what_is_wrong() raises:
    assert_equal(String(ToolError.not_bundle_ref("x")), 'program "x" is not an @bundle/ entrypoint')
    assert_equal(String(ToolError.no_such_entrypoint("x")), 'the bundle has no entrypoint "x"')
    assert_equal(
        String(ToolError.bad_path(PathError.root())), "path is not accepted: path is the root directory"
    )
    assert_equal(String(ToolError.unpinned_tree("/a")), "/a is not under a pinned tree")
    assert_equal(String(ToolError.unreadable(IoKind.NotFound)), "cannot examine the path: NotFound")
    assert_equal(String(ToolError.unreadable(IoKind.PermissionDenied)), "cannot examine the path: PermissionDenied")
    assert_equal(String(ToolError.symlink()), "the entrypoint is a symbolic link")
    assert_equal(String(ToolError.not_regular()), "the entrypoint is not a regular file")
    assert_equal(String(ToolError.leaves_tree()), "the entrypoint resolves outside its tree")
    assert_equal(String(ToolError.path_entry_symlink("/p")), 'PATH entry "/p" is a symbolic link')
    assert_equal(String(ToolError.path_entry_not_dir("/p")), 'PATH entry "/p" is not a directory')
    assert_true(ToolError.symlink() != ToolError.not_regular())
    assert_true(ToolError.not_bundle_ref("a") != ToolError.not_bundle_ref("b"))
    assert_true(ToolError.bad_path(PathError.root()) != ToolError.bad_path(PathError.control()))
    assert_true(ToolError.unreadable(IoKind.NotFound) != ToolError.unreadable(IoKind.Other))


def main() raises:
    test_a_program_is_an_entrypoint_that_is_a_regular_file_of_a_pinned_tree()
    test_programs_that_are_not_pinned_regular_entrypoints_are_refused()
    test_with_no_tree_pinned_no_entrypoint_is_a_program()
    test_a_path_directory_must_be_an_absolute_real_directory()
    test_every_tool_error_says_what_is_wrong()
    print("test_tool: PASS")
