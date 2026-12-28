# =============================================================================
# test_real_fs.mojo: the real host under a scratch directory standing in for
# `/`: writes, directories, reads, the errors that are returned and the paths
# that are refused.
#
# Ports these tests of crates/js-host-step/tests/fs_real.rs, in their order:
#   write_sets_the_exact_mode_and_replaces_whole,
#   mkdir_fixes_an_existing_mode_and_stat_sees_links_and_gaps,
#   errors_other_than_not_found_are_returned,
#   a_directory_of_another_user_on_the_way_is_refused,
#   a_failed_write_leaves_no_temporary_file,
#   canonical_resolves_the_part_that_exists,
#   system_errors_on_the_last_component_are_returned,
#   read_limited_stops_above_the_limit,
#   dot_and_dotdot_components_are_refused_by_every_operation and
#   a_file_where_a_directory_should_be_is_named_as_such.
# The tests about links on the way are ported in test_real_links.mojo, and
# `run_executes_without_a_shell_or_environment` in test_real_run.mojo.
#
# Differences from the Rust tests: the scratch directory is a `mkdtemp`
# directory (by its resolved name), removed when its test ends (one that fails
# leaves it); nothing needs root, because a file is owned by the user of the
# test; a call that fails raises a `HostError`, and the helpers below return it
# where the Rust tests read an `io::Error`.
# =============================================================================

from std.os import listdir, makedirs, remove, rmdir, symlink
from std.os.path import exists, isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.path_calls import lstat

from js_host_step import HostError, HostErrorKind, Ids, Kind, RealHost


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
    """Writes the file `path` with `text`, as the test (not the host) would."""
    with open(path, "w") as f:
        f.write(text)


def _text(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _mode(path: String) raises -> Int:
    return lstat(path).value().mode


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
        host.write(path, 0o600, owner, _b("y"))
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


def _canonical_failure(host: RealHost, path: String) -> Optional[HostError]:
    try:
        _ = host.canonical(path)
    except e:
        return Optional[HostError](e^)
    return Optional[HostError]()


def test_write_sets_the_exact_mode_and_replaces_whole() raises:
    """A write sets the mode whatever the umask, replaces the old content
    whole, clears a temporary file an interrupted run left, and leaves only
    the target in its directory."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var owner = _me(dir)
    host.mkdir("/etc/x", 0o750, owner)
    host.write("/etc/x/f", 0o640, owner, _b("first"))
    host.write("/etc/x/f", 0o600, owner, _b("second"))
    # A temporary file an interrupted run left is cleared.
    _put(dir + "/etc/x/f.js-host.tmp", "junk")
    host.write("/etc/x/f", 0o644, owner, _b("third"))
    var meta = host.stat("/etc/x/f").value()
    assert_equal(meta.kind, Kind.FILE)
    assert_equal(meta.mode, 0o644)
    assert_equal(meta.size, 5)
    assert_equal(meta.uid, owner.uid)
    assert_equal(meta.gid, owner.gid)
    assert_true(host.read("/etc/x/f").value() == _b("third"))
    assert_equal(_mode(dir + "/etc/x/f"), 0o644)
    assert_equal(len(listdir(dir + "/etc/x")), 1)
    var dir_meta = host.stat("/etc/x").value()
    assert_equal(dir_meta.kind, Kind.DIR)
    assert_equal(dir_meta.mode, 0o750)
    _remove_tree(dir)
    print("  test_write_sets_the_exact_mode_and_replaces_whole: PASS")


def test_mkdir_fixes_an_existing_mode_and_stat_sees_links_and_gaps() raises:
    """A mkdir brings an existing directory to the mode asked for, a stat
    reports a link as a link and a gap as nothing, and a read or a remove of a
    gap is quiet."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var owner = _me(dir)
    host.mkdir("/d", 0o777, owner)
    host.mkdir("/d", 0o700, owner)
    assert_equal(_mode(dir + "/d"), 0o700)
    symlink("d", dir + "/l")
    assert_equal(host.stat("/l").value().kind, Kind.OTHER)
    assert_false(Bool(host.stat("/nothing")))
    assert_false(Bool(host.read("/nothing")))
    host.remove("/nothing")
    host.write("/d/f", 0o600, owner, _b("x"))
    host.remove("/d/f")
    assert_false(Bool(host.stat("/d/f")))
    _remove_tree(dir)
    print("  test_mkdir_fixes_an_existing_mode_and_stat_sees_links_and_gaps: PASS")


def test_errors_other_than_not_found_are_returned() raises:
    """A write into a missing directory fails, a read of a directory fails,
    and a path the system rejects fails rather than reading as missing."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var owner = _me(dir)
    assert_true(Bool(_write_failure(host, "/missing/f", owner)))
    host.mkdir("/d", 0o700, owner)
    assert_true(Bool(_read_failure(host, "/d")))
    assert_true(Bool(_stat_failure(host, "/d/../.." + chr(0) + "x")))
    _remove_tree(dir)
    print("  test_errors_other_than_not_found_are_returned: PASS")


def test_a_directory_of_another_user_on_the_way_is_refused() raises:
    """A directory owned by a user nobody trusts on the way to a path is
    refused, unless it is owned by the owner the step asks for or by a user in
    the list; a path that names no file at all is refused too."""
    var dir = _scratch()
    var mine = _me(dir)
    var nobody_trusted = RealHost.trusting(dir, List[Int]())
    var failure = _mkdir_failure(nobody_trusted, "/a/b", Ids(mine.uid + 1, mine.gid))
    var said = failure.value().text()
    assert_true(said.startswith("refused: /a/b: "))
    assert_true(("is owned by uid " + String(mine.uid)) in said)
    assert_true("not trusted" in said)
    assert_equal(
        said,
        "refused: /a/b: " + dir + " is owned by uid " + String(mine.uid) + ", which is not trusted for this path",
    )
    # The owner the step asks for is trusted, and so is a user in the list.
    nobody_trusted.mkdir("/c/d", 0o700, mine)
    var listed = RealHost.trusting(dir, [mine.uid])
    listed.mkdir("/c/e", 0o700, mine)
    assert_true(Bool(_write_failure(nobody_trusted, "/", mine)))
    assert_true(Bool(_mkdir_failure(nobody_trusted, "/", mine)))
    _remove_tree(dir)
    print("  test_a_directory_of_another_user_on_the_way_is_refused: PASS")


def test_a_path_that_names_no_file_is_refused_by_what_it_names() raises:
    """The root names no file: the refusal says so, for a write, a mkdir and a
    remove."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var owner = _me(dir)
    assert_equal(_write_failure(host, "/", owner).value().text(), "refused: / names no file")
    assert_equal(_mkdir_failure(host, "//", owner).value().text(), "refused: // names no file")
    assert_equal(_remove_failure(host, "").value().text(), "refused:  names no file")
    _remove_tree(dir)
    print("  test_a_path_that_names_no_file_is_refused_by_what_it_names: PASS")


def test_a_failed_write_leaves_no_temporary_file() raises:
    """The temporary name is gone after a rename that fails; a temporary name
    taken by a directory is an error and the directory stays; a missing
    directory is a plain not-found, and removing from one is nothing to do."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var owner = _me(dir)
    host.mkdir("/d", 0o700, owner)
    makedirs(dir + "/d/target/inside")
    assert_true(Bool(_write_failure(host, "/d/target", owner)))
    assert_false(exists(dir + "/d/target.js-host.tmp"))
    makedirs(dir + "/d/f.js-host.tmp")
    assert_true(Bool(_write_failure(host, "/d/f", owner)))
    assert_true(isdir(dir + "/d/f.js-host.tmp"))
    assert_false(exists(dir + "/d/f"))
    var missing = _write_failure(host, "/missing/f", owner)
    assert_true(missing.value().kind == HostErrorKind.NOT_FOUND)
    host.remove("/missing/f")
    _remove_tree(dir)
    print("  test_a_failed_write_leaves_no_temporary_file: PASS")


def test_canonical_resolves_the_part_that_exists() raises:
    """The existing part of a path is resolved, the rest is kept as given, the
    root is the root, and a file in the middle is an error."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    makedirs(dir + "/real/sub")
    symlink(dir + "/real", dir + "/link")
    assert_equal(host.canonical("/link/sub"), "/real/sub")
    assert_equal(host.canonical("/link/sub/new/deeper"), "/real/sub/new/deeper")
    assert_equal(host.canonical("/"), "/")
    assert_equal(host.canonical("/nothing/here"), "/nothing/here")
    _put(dir + "/file", "x")
    assert_true(Bool(_canonical_failure(host, "/file/x")))
    _remove_tree(dir)
    print("  test_canonical_resolves_the_part_that_exists: PASS")


def test_system_errors_on_the_last_component_are_returned() raises:
    """A name the file system cannot hold is an error for a mkdir and for a
    write."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var owner = _me(dir)
    var long = "/" + String("n") * 300
    assert_true(Bool(_mkdir_failure(host, long, owner)))
    assert_true(Bool(_write_failure(host, long, owner)))
    _remove_tree(dir)
    print("  test_system_errors_on_the_last_component_are_returned: PASS")


def test_read_limited_stops_above_the_limit() raises:
    """A file above the limit is a file-too-large error, one exactly at the
    limit is read whole, and a limit of zero reads an empty file."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    _put(dir + "/f", "0123456789")
    assert_true(host.read_limited("/f", 10).value() == _b("0123456789"))
    var failure = _limited_failure(host, "/f", 9)
    assert_true(failure.value().kind == HostErrorKind.FILE_TOO_LARGE)
    assert_equal(failure.value().text(), "file too large")
    _put(dir + "/empty", "")
    assert_equal(len(host.read_limited("/empty", 0).value()), 0)
    assert_true(Bool(_limited_failure(host, "/f", 0)))
    _remove_tree(dir)
    print("  test_read_limited_stops_above_the_limit: PASS")


def test_dot_and_dotdot_components_are_refused_by_every_operation() raises:
    """Each operation refuses a `.` or `..` component before it touches
    anything, whatever the caller checked."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var owner = _me(dir)
    host.mkdir("/d", 0o700, owner)
    _put(dir + "/outside", "x")
    var paths = ["/d/../outside", "/d/./f", "/../outside", "/d/.."]
    for path in paths:
        var failures = List[Optional[HostError]]()
        failures.append(_stat_failure(host, path))
        failures.append(_read_failure(host, path))
        failures.append(_write_failure(host, path, owner))
        failures.append(_mkdir_failure(host, path, owner))
        failures.append(_remove_failure(host, path))
        failures.append(_limited_failure(host, path, 10))
        assert_equal(len(failures), 6)
        for failure in failures:
            assert_true(Bool(failure))
            var said = failure.value().text()
            assert_true("refused" in said and ". or .." in said)
            assert_equal(said, "refused: " + path + " has a . or .. component")
    assert_true(exists(dir + "/outside"))
    assert_equal(_text(dir + "/outside"), "x")
    _remove_tree(dir)
    print("  test_dot_and_dotdot_components_are_refused_by_every_operation: PASS")


def test_a_file_where_a_directory_should_be_is_named_as_such() raises:
    """The message says "is not a directory" for a file on the way, and the
    operations that read refuse it the same way."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    _put(dir + "/file", "x")
    assert_equal(
        _stat_failure(host, "/file/x").value().text(),
        "refused: /file/x: file is not a directory",
    )
    assert_true(Bool(_read_failure(host, "/file/x")))
    assert_equal(
        _read_failure(host, "/file/x").value().text(),
        "refused: /file/x: file is not a directory",
    )
    _remove_tree(dir)
    print("  test_a_file_where_a_directory_should_be_is_named_as_such: PASS")


def test_a_default_host_is_the_machine_itself() raises:
    """`RealHost()` takes paths as the system's: a scratch directory is
    found by its own name."""
    var dir = _scratch()
    var host = RealHost()
    assert_equal(host.stat(dir).value().kind, Kind.DIR)
    assert_false(Bool(host.stat(dir + "/definitely/not/a/path")))
    _remove_tree(dir)
    print("  test_a_default_host_is_the_machine_itself: PASS")


def main() raises:
    test_write_sets_the_exact_mode_and_replaces_whole()
    test_mkdir_fixes_an_existing_mode_and_stat_sees_links_and_gaps()
    test_errors_other_than_not_found_are_returned()
    test_a_directory_of_another_user_on_the_way_is_refused()
    test_a_path_that_names_no_file_is_refused_by_what_it_names()
    test_a_failed_write_leaves_no_temporary_file()
    test_canonical_resolves_the_part_that_exists()
    test_system_errors_on_the_last_component_are_returned()
    test_read_limited_stops_above_the_limit()
    test_dot_and_dotdot_components_are_refused_by_every_operation()
    test_a_file_where_a_directory_should_be_is_named_as_such()
    test_a_default_host_is_the_machine_itself()
    print("test_real_fs: PASS")
