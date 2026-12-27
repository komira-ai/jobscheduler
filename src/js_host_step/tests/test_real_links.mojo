# =============================================================================
# test_real_links.mojo: the real host refuses a symbolic link on the way, at a
# planned directory and as the root, and never reads or changes what is behind
# one.
#
# Ports these tests of crates/js-host-step/tests/fs_real.rs, in their order:
#   mkdir_refuses_a_link_at_a_planned_subdirectory_and_changes_nothing_behind_it,
#   write_and_remove_refuse_a_link_on_the_way_and_replace_a_link_as_the_name,
#   stat_and_read_refuse_a_link_on_the_way,
#   a_final_link_is_not_read_and_stat_reports_it_as_a_link and
#   a_link_as_the_root_anchor_is_refused.
#
# Differences from the Rust tests: a link is made with `std.os.symlink`;
# the scratch directory is a `mkdtemp` directory (by its resolved name),
# removed when its test ends (one that fails leaves it); a call that fails
# raises a `HostError`, and the helpers below return it where the Rust tests
# read an `io::Error`. The mode of the victim directory is read with `lstat`
# and set by `libc.at_calls.fchmodat`.
# =============================================================================

from std.os import listdir, makedirs, remove, rmdir, symlink
from std.os.path import exists, isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat
from libc.path_calls import FileKind, lstat

from js_host_step import HostError, Ids, Kind, RealHost


def _remove_tree(path: String):
    """Removes `path` and everything under it (a link is removed, not
    followed); what cannot be removed is left."""
    try:
        if islink(path) or not isdir(path):
            remove(path)
            return
        var names = listdir(path)
        for i in range(len(names)):
            _remove_tree(path + "/" + names[i])
        rmdir(path)
    except:
        pass


def _scratch() raises -> String:
    """A new, empty directory of this test's own, by its resolved name."""
    return realpath(mkdtemp())


def _me(dir: String) raises -> Ids:
    """The user and group that own `dir`, which are the user and group of the
    test."""
    var st = lstat(dir).value()
    return Ids(Int(st.uid), Int(st.gid))


def _b(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _text(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _facts(path: String) raises -> String:
    """The mode, user and group of `path` (a link is not followed), as one
    word to compare before and after."""
    var st = lstat(path).value()
    return String(st.mode) + ":" + String(st.uid) + ":" + String(st.gid)


def _stat_failure(host: RealHost, path: String) -> Optional[HostError]:
    try:
        _ = host.stat(path)
    except e:
        return Optional[HostError](e^)
    return Optional[HostError]()


def _read_failure(host: RealHost, path: String) -> Optional[HostError]:
    try:
        _ = host.read(path)
    except e:
        return Optional[HostError](e^)
    return Optional[HostError]()


def _limited_failure(host: RealHost, path: String, limit: Int) -> Optional[HostError]:
    try:
        _ = host.read_limited(path, limit)
    except e:
        return Optional[HostError](e^)
    return Optional[HostError]()


def _write_failure(mut host: RealHost, path: String, owner: Ids) -> Optional[HostError]:
    try:
        host.write(path, 0o644, owner, _b("unit"))
    except e:
        return Optional[HostError](e^)
    return Optional[HostError]()


def _mkdir_failure(mut host: RealHost, path: String, owner: Ids) -> Optional[HostError]:
    try:
        host.mkdir(path, 0o700, owner)
    except e:
        return Optional[HostError](e^)
    return Optional[HostError]()


def _remove_failure(mut host: RealHost, path: String) -> Optional[HostError]:
    try:
        host.remove(path)
    except e:
        return Optional[HostError](e^)
    return Optional[HostError]()


def test_mkdir_refuses_a_link_at_a_planned_subdirectory_and_changes_nothing_behind_it() raises:
    """A mkdir does not follow a link the service user put where a planned
    subdirectory should be (root would change the mode and the owner of the
    link's target): the link is refused, the target's mode and owner are what
    they were, nothing is made behind the link, and a link to a file is not a
    directory either."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var owner = _me(dir)
    var victim = dir + "/victim"
    makedirs(victim)
    fchmodat(at_cwd(), victim, 0o755)
    var before = _facts(victim)
    host.mkdir("/state", 0o700, owner)
    symlink(victim, dir + "/state/nanohub")

    var failure = _mkdir_failure(host, "/state/nanohub", owner)
    assert_equal(
        failure.value().text(),
        "refused: /state/nanohub: nanohub is a symbolic link or not a directory; give the real path",
    )
    # A directory to be made below the link is not made behind it.
    var below = _mkdir_failure(host, "/state/nanohub/inner", owner)
    assert_true("refused" in below.value().text())
    assert_false(exists(victim + "/inner"))
    assert_equal(_facts(victim), before)
    # A link to a file is not a directory either.
    _put(dir + "/afile", "x")
    symlink(dir + "/afile", dir + "/state/scep")
    assert_true(Bool(_mkdir_failure(host, "/state/scep", owner)))
    assert_equal(_text(dir + "/afile"), "x")
    _remove_tree(dir)
    print("  test_mkdir_refuses_a_link_at_a_planned_subdirectory_and_changes_nothing_behind_it: PASS")


def test_write_and_remove_refuse_a_link_on_the_way_and_replace_a_link_as_the_name() raises:
    """A write or a remove through a link in a directory on the way is
    refused: the file does not appear behind the link and what is behind it
    stays. A link as the file's own name is replaced, not followed, and
    removing a name that is a link removes the link only."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var owner = _me(dir)
    var victim = dir + "/victim"
    makedirs(victim)
    _put(victim + "/keep", "keep")
    host.mkdir("/state", 0o700, owner)
    symlink(victim, dir + "/state/removed")

    var failure = _write_failure(host, "/state/removed/unit", owner)
    assert_true("refused" in failure.value().text())
    assert_false(exists(victim + "/unit"))
    assert_true(Bool(_remove_failure(host, "/state/removed/keep")))
    assert_equal(_text(victim + "/keep"), "keep")

    # The name itself a link: the link is replaced and its target keeps its bytes.
    symlink(victim + "/keep", dir + "/state/f")
    host.write("/state/f", 0o600, owner, _b("new"))
    assert_equal(_text(victim + "/keep"), "keep")
    assert_false(islink(dir + "/state/f"))
    assert_true(lstat(dir + "/state/f").value().kind == FileKind.REGULAR)
    assert_equal(_text(dir + "/state/f"), "new")
    # Removing a name that is a link removes the link only.
    symlink(victim + "/keep", dir + "/state/g")
    host.remove("/state/g")
    assert_true(exists(victim + "/keep"))
    assert_false(islink(dir + "/state/g"))
    assert_false(exists(dir + "/state/g"))
    _remove_tree(dir)
    print("  test_write_and_remove_refuse_a_link_on_the_way_and_replace_a_link_as_the_name: PASS")


def test_stat_and_read_refuse_a_link_on_the_way() raises:
    """A stat and every way of reading refuse a link put on the way, and
    the message names the path and the component that is the link; what is
    behind the link is untouched."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var owner = _me(dir)
    var victim = dir + "/victim"
    makedirs(victim)
    _put(victim + "/f", "behind the link")
    host.mkdir("/state", 0o700, owner)
    symlink(victim, dir + "/state/sub")

    var paths = List[String]("/state/sub/f", "/state/sub/missing", "/state/sub/deeper/f")
    for path in paths:
        var said = _stat_failure(host, path).value().text()
        # The message names the path and the component that is the link.
        assert_equal(said, "refused: " + path + ": sub is a symbolic link; give the real path")
        assert_true("refused" in _read_failure(host, path).value().text())
        assert_true("refused" in _limited_failure(host, path, 100).value().text())
    assert_equal(_text(victim + "/f"), "behind the link")
    _remove_tree(dir)
    print("  test_stat_and_read_refuse_a_link_on_the_way: PASS")


def test_a_final_link_is_not_read_and_stat_reports_it_as_a_link() raises:
    """A read of a final link is refused and a stat says the name is a link
    (to a file and to a directory); a file and a directory are what they are;
    nothing there and no directory there are both nothing."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var owner = _me(dir)
    host.mkdir("/state", 0o700, owner)
    _put(dir + "/state/real", "real")
    symlink(dir + "/state/real", dir + "/state/lnk")
    symlink(dir + "/state", dir + "/state/dirlnk")

    var failure = _read_failure(host, "/state/lnk")
    assert_equal(failure.value().text(), "refused: /state/lnk: lnk is a symbolic link; give the real path")
    assert_equal(host.stat("/state/lnk").value().kind, Kind.OTHER)
    assert_equal(host.stat("/state/dirlnk").value().kind, Kind.OTHER)
    assert_equal(host.stat("/state/real").value().kind, Kind.FILE)
    assert_equal(host.stat("/state").value().kind, Kind.DIR)
    assert_true(host.read("/state/real").value() == _b("real"))
    # Nothing there, and no directory there, are both "nothing".
    assert_false(Bool(host.stat("/state/none")))
    assert_false(Bool(host.stat("/nodir/none")))
    assert_false(Bool(host.read("/nodir/none")))
    assert_false(Bool(host.read_limited("/state/none", 5)))
    _remove_tree(dir)
    print("  test_a_final_link_is_not_read_and_stat_reports_it_as_a_link: PASS")


def test_a_link_as_the_root_anchor_is_refused() raises:
    """A host rooted at a link is refused for every operation, and nothing is
    made behind the link."""
    var dir = _scratch()
    var real = dir + "/real"
    makedirs(real)
    var anchor = dir + "/anchor"
    symlink(real, anchor)
    var host = RealHost.under(anchor)
    var owner = _me(dir)
    var said = _stat_failure(host, "/x").value().text()
    assert_true("refused" in said)
    assert_equal(said, "refused: /x: " + anchor + " is a symbolic link; give the real path")
    assert_true(Bool(_read_failure(host, "/x")))
    assert_true(Bool(_write_failure(host, "/x", owner)))
    assert_true(Bool(_mkdir_failure(host, "/x", owner)))
    assert_true(Bool(_remove_failure(host, "/x")))
    assert_equal(len(listdir(real)), 0)
    _remove_tree(dir)
    print("  test_a_link_as_the_root_anchor_is_refused: PASS")


def main() raises:
    test_mkdir_refuses_a_link_at_a_planned_subdirectory_and_changes_nothing_behind_it()
    test_write_and_remove_refuse_a_link_on_the_way_and_replace_a_link_as_the_name()
    test_stat_and_read_refuse_a_link_on_the_way()
    test_a_final_link_is_not_read_and_stat_reports_it_as_a_link()
    test_a_link_as_the_root_anchor_is_refused()
    print("test_real_links: PASS")
