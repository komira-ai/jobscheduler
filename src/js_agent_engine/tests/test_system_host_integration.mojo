# The production adapter of the agent's own machine, `SystemHost` of js_agent_engine.host: the port of the seams
# `PidSeen`, `ProcRead`, `ProcLink` and `Chown` (`pid_in_proc`, `read_proc`, `read_proc_link`, `hand_over`) of
# crates/js-agent/src/cli_runtime/mod.rs, run against the real operating system. Every resource is the test's own:
# its pid, files and links in a `mkdtemp` directory, and its own uid and gid, so the cases hold with or without root.
#
# Not ported: nothing; the scripted `FakeHost` stands for this adapter in the other tests of the package.
#
# Catches: a pid reported seen that does not exist (or the test's own pid missed), a file read back changed or an
# unreadable one given as text, a link target resolved or cut, a regular file taken for a link, a hand-over that
# follows a link and changes its target (or fails on a dangling link), a hand-over that never asks the system to
# change the owner, a failed hand-over reported as done, and a failure reported without the system's reason.

from std.os import mkdir, symlink
from std.os.path import realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.path_calls import FileKind, lstat, readlink
from libc.process_calls import getegid, geteuid

from js_agent_engine.host import HostView, SystemHost


def _scratch() raises -> String:
    return realpath(mkdtemp())


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _own_pid() raises -> UInt32:
    """The test's own pid, from the link `/proc/self` (read by libc, not by the adapter under test)."""
    return UInt32(Int(readlink("/proc/self")))


def test_a_pid_is_seen_when_the_process_exists() raises:
    var host = SystemHost()
    assert_true(host.pid_seen(_own_pid()))
    assert_false(host.pid_seen(UInt32(4294967295)))


def test_a_proc_file_is_read_as_its_exact_text() raises:
    var dir = _scratch()
    _write(dir + "/stat", "1 (job) S 0\nsecond line\n")
    _write(dir + "/empty", "")
    var host = SystemHost()
    var text = host.read_proc(dir + "/stat")
    assert_true(Bool(text))
    assert_equal(text.value(), "1 (job) S 0\nsecond line\n")
    var empty = host.read_proc(dir + "/empty")
    assert_true(Bool(empty))
    assert_equal(empty.value(), "")
    assert_false(Bool(host.read_proc(dir + "/missing")))


def test_a_proc_link_gives_its_target_as_stored() raises:
    var dir = _scratch()
    _write(dir + "/file", "x")
    symlink("../a/b target", dir + "/link")
    symlink("/missing/place", dir + "/dangling")
    var host = SystemHost()
    var target = host.read_proc_link(dir + "/link")
    assert_true(Bool(target))
    assert_equal(target.value(), "../a/b target")
    var dangling = host.read_proc_link(dir + "/dangling")
    assert_true(Bool(dangling))
    assert_equal(dangling.value(), "/missing/place")
    assert_false(Bool(host.read_proc_link(dir + "/file")))
    assert_false(Bool(host.read_proc_link(dir + "/missing")))


def test_a_directory_is_handed_over_to_its_own_owner() raises:
    var dir = _scratch()
    var run = dir + "/run"
    mkdir(run)
    var uid = geteuid()
    var gid = getegid()
    var host = SystemHost()
    var failed = host.hand_over(run, uid, gid)
    assert_false(Bool(failed))
    var st = lstat(run).value()
    assert_true(st.kind == FileKind.DIRECTORY)
    assert_equal(st.uid, uid)
    assert_equal(st.gid, gid)


def test_a_link_is_handed_over_itself_and_its_target_is_not_followed() raises:
    var dir = _scratch()
    # A link to nothing: a hand-over that followed it would fail with ENOENT.
    symlink(dir + "/nowhere", dir + "/dangling")
    var host = SystemHost()
    var failed = host.hand_over(dir + "/dangling", geteuid(), getegid())
    assert_false(Bool(failed))
    var st = lstat(dir + "/dangling").value()
    assert_true(st.kind == FileKind.SYMLINK)
    assert_equal(st.uid, geteuid())
    assert_equal(st.gid, getegid())
    # A link to a directory: the directory is left as it was.
    var real = dir + "/real"
    mkdir(real)
    symlink(real, dir + "/pointer")
    var before = lstat(real).value()
    assert_false(Bool(host.hand_over(dir + "/pointer", geteuid(), getegid())))
    assert_true(lstat(real).value() == before)
    assert_true(lstat(dir + "/pointer").value().kind == FileKind.SYMLINK)


def test_a_hand_over_to_another_owner_changes_the_owner_or_is_refused_by_the_system() raises:
    """Under root the directory (and a link itself, not the directory it names) becomes `nobody`'s; under any other
    user the system refuses the change with EPERM and the owner stays. Either way a hand-over that never asked the
    system is caught."""
    var dir = _scratch()
    var run = dir + "/run"
    mkdir(run)
    var real = dir + "/real"
    mkdir(real)
    symlink(real, dir + "/pointer")
    var host = SystemHost()
    var other = UInt32(65534)
    if geteuid() == 0:
        assert_false(Bool(host.hand_over(run, other, other)))
        var st = lstat(run).value()
        assert_equal(st.uid, other)
        assert_equal(st.gid, other)
        assert_false(Bool(host.hand_over(dir + "/pointer", other, other)))
        assert_equal(lstat(dir + "/pointer").value().uid, other)
        assert_equal(lstat(real).value().uid, UInt32(0))
    else:
        var failed = host.hand_over(run, UInt32(0), UInt32(0))
        assert_true(Bool(failed))
        assert_true("EPERM" in failed.value())
        assert_true("(errno 1)" in failed.value())
        assert_equal(lstat(run).value().uid, geteuid())


def test_a_path_that_is_not_there_is_refused_with_the_systems_reason() raises:
    var dir = _scratch()
    var host = SystemHost()
    var path = dir + "/absent"
    var failed = host.hand_over(path, geteuid(), getegid())
    assert_true(Bool(failed))
    var reason = failed.value()
    assert_true("ENOENT" in reason)
    assert_true("(errno 2)" in reason)
    assert_true(path in reason)


def main() raises:
    test_a_pid_is_seen_when_the_process_exists()
    test_a_proc_file_is_read_as_its_exact_text()
    test_a_proc_link_gives_its_target_as_stored()
    test_a_directory_is_handed_over_to_its_own_owner()
    test_a_link_is_handed_over_itself_and_its_target_is_not_followed()
    test_a_hand_over_to_another_owner_changes_the_owner_or_is_refused_by_the_system()
    test_a_path_that_is_not_there_is_refused_with_the_systems_reason()
    print("test_system_host_integration: PASS")
