# =============================================================================
# test_init_install.mojo: putting a program on the node (the container's init,
# the daemon's copy) and the init's report file.
#
# Ports these tests of crates/js-contain/src/oci/init.rs:
#   the_init_is_installed_executable_by_others_and_replaced_atomically;
# and these of crates/js-contain/src/oci/install_tests.rs:
#   a_write_that_fails_keeps_the_installed_program_and_no_staged_file,
#   a_directory_that_cannot_be_made_fails_before_the_writer_runs,
#   a_staged_file_that_cannot_be_made_fails_with_its_own_error,
#   a_staged_file_that_cannot_be_made_executable_fails_and_keeps_the_program,
#   a_first_install_that_cannot_be_renamed_leaves_no_staged_file and
#   a_daemon_that_cannot_be_read_installs_nothing.
#
# Differences from the Rust tests:
# - The init's bytes are given by the test (the init program stays Rust and is
#   built by Buck2; the Rust test installs the bytes its build embedded), and
#   the process id in the staged name is a parameter.
# - Not ported, with the capability they test (the descriptor table of the
#   writing thread, `unshare(CLONE_FILES)`, is not in komira and this package
#   starts no thread): `install_with_a_forked_child_holding_the_write_fd_does_
#   not_fail_the_start`, `a_refused_own_table_fails_the_install_and_writes_
#   nothing` and `a_thread_that_cannot_be_made_fails_the_install_and_writes_
#   nothing`. `a_panic_while_writing_keeps_the_installed_program_and_the_next_
#   install_succeeds` has no counterpart (no panic): a writer that raises is
#   the first test of the kept program.
# - Errors read `<path>: <strerror text> (errno N)` (komira's libc text), not
#   Rust's `<path>: <strerror text> (os error N)`; the tests assert the
#   strerror text.
# =============================================================================

from std.os import listdir, makedirs, mkdir, remove, rmdir
from std.os.path import exists, isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import OpenFlags, at_cwd, openat, unlinkat
from libc.fd_write_all import write_all_fd
from libc.path_calls import lstat

from js_contain.init import (
    BytesFill,
    DEFAULT_DEST,
    Fill,
    InstallError,
    InstallErrorKind,
    create_report,
    install_daemon,
    install_init,
    publish,
    report_path,
)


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
    return realpath(mkdtemp())


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _read(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def _mode(path: String) raises -> Int:
    return lstat(path).value().mode & 0o777


struct TestFill(Fill, Movable):
    """A writer of a test: it counts its runs, writes `bytes`, may list a
    directory and remove a file while the staged file is open, and may fail
    at the end."""

    var bytes: List[UInt8]
    var ran: Int
    var list_dir: String
    var seen: List[String]
    var remove_path: String
    var fail: Bool

    def __init__(
        out self,
        var bytes: List[UInt8],
        var list_dir: String = "",
        var remove_path: String = "",
        fail: Bool = False,
    ):
        self.bytes = bytes^
        self.ran = 0
        self.list_dir = list_dir^
        self.seen = List[String]()
        self.remove_path = remove_path^
        self.fail = fail

    def fill(mut self, fd: Int32) raises InstallError:
        self.ran += 1
        try:
            _ = write_all_fd(fd, Span(self.bytes), "the test")
            if self.list_dir.byte_length() > 0:
                self.seen = listdir(self.list_dir)
            if self.remove_path.byte_length() > 0:
                unlinkat(at_cwd(), self.remove_path, False)
        except e:
            raise InstallError(InstallErrorKind.IO, String(e))
        if self.fail:
            raise InstallError(InstallErrorKind.IO, "the writer failed")


def test_the_init_is_installed_executable_by_others_and_replaced_atomically() raises:
    # Catches an init the container's user cannot execute (a mode without the
    # others' bits: the job's ids are not the daemon's), one that is not the
    # bytes given, a second install failing on the first's file, a staged file
    # left behind, a report file that is not emptied each time, and a build
    # without an init (a target that runs no containers) installing an empty
    # file the container would fail to start on.
    var scratch = _scratch()
    var init = _bytes("#!init\nbytes")
    var first = install_init(scratch, init.copy(), 4242)
    assert_equal(first, scratch + "/oci-bin/js-init")
    assert_equal(_mode(first), 0o755)
    assert_equal(_mode(scratch + "/oci-bin"), 0o755)
    assert_true(_read(first) == init, "the bytes given")
    var again = install_init(scratch, _bytes("second"), 4242)
    assert_equal(again, first)
    assert_true(_read(first) == _bytes("second"), "replaced")
    var names = listdir(scratch + "/oci-bin")
    assert_equal(len(names), 1)
    assert_equal(names[0], "js-init", "no staged file left")
    var lease = scratch + "/lease"
    mkdir(lease)
    _put(report_path(lease), "left over")
    var report = create_report(lease)
    assert_equal(len(_read(report_path(lease))), 0, "emptied")
    _ = report.raw()
    var missing = False
    try:
        _ = create_report(scratch + "/gone")
    except e:
        missing = e.kind == InstallErrorKind.IO and (scratch + "/gone/init-report: ") in String(e)
    assert_true(missing, "an error naming the report file")
    var empty = False
    try:
        _ = install_init(scratch, List[UInt8](), 4242)
    except e:
        empty = e.kind == InstallErrorKind.NO_INIT and "no container init" in String(e)
        assert_equal(
            String(e),
            "this build has no container init: containers run on Linux only",
        )
    assert_true(empty)
    assert_equal(DEFAULT_DEST, "/dev/js-init")
    assert_equal(report_path("/l"), "/l/init-report")
    _remove_tree(scratch)


def test_the_directory_is_made_0755_whatever_it_was_and_the_staged_name_is_the_pid() raises:
    # Catches an install directory left at the mode it had (the container's
    # user could not reach the init), and a staged name that is not the dot,
    # the name, a dash and the process id.
    var scratch = _scratch()
    mkdir(scratch + "/oci-bin", 0o700)
    assert_equal(_mode(scratch + "/oci-bin"), 0o700)
    var fill = TestFill(_bytes("x"), scratch + "/oci-bin")
    var path = publish(scratch, "prog", 77, fill)
    assert_equal(path, scratch + "/oci-bin/prog")
    assert_equal(_mode(scratch + "/oci-bin"), 0o755)
    assert_equal(len(fill.seen), 1)
    assert_equal(fill.seen[0], ".prog-77", "the staged file while it is open")
    assert_false(exists(scratch + "/oci-bin/.prog-77"))
    _remove_tree(scratch)


def test_a_write_that_fails_keeps_the_installed_program_and_no_staged_file() raises:
    # Catches a failed write that replaces the program with a partial one, and
    # a staged file left behind; the error is the writer's.
    var scratch = _scratch()
    var good = TestFill(_bytes("old program"))
    _ = publish(scratch, "prog", 5, good)
    var bad = TestFill(_bytes("half of the new"), "", "", True)
    var failed = False
    try:
        _ = publish(scratch, "prog", 5, bad)
    except e:
        failed = e.kind == InstallErrorKind.IO and String(e) == "the writer failed"
    assert_true(failed)
    assert_true(_read(scratch + "/oci-bin/prog") == _bytes("old program"))
    assert_equal(len(listdir(scratch + "/oci-bin")), 1)
    _remove_tree(scratch)


def test_a_directory_that_cannot_be_made_fails_before_the_writer_runs() raises:
    # Catches a writer that runs when there is nowhere to put its file.
    var scratch = _scratch()
    _put(scratch + "/file", "x")
    var fill = TestFill(_bytes("x"))
    var failed = False
    try:
        _ = publish(scratch + "/file", "prog", 5, fill)
    except e:
        failed = e.kind == InstallErrorKind.IO
    assert_true(failed)
    assert_equal(fill.ran, 0)
    _remove_tree(scratch)


def test_a_staged_file_that_cannot_be_made_fails_with_its_own_error() raises:
    # Catches a staged name that is a directory being written through, the
    # installed program touched, the writer run, and the directory removed.
    var scratch = _scratch()
    var first = TestFill(_bytes("old program"))
    _ = publish(scratch, "prog", 5, first)
    mkdir(scratch + "/oci-bin/.prog-6")
    var fill = TestFill(_bytes("new"))
    var failed = False
    try:
        _ = publish(scratch, "prog", 6, fill)
    except e:
        failed = e.kind == InstallErrorKind.IO and "Is a directory" in String(e)
    assert_true(failed, "the open's own error")
    assert_equal(fill.ran, 0)
    assert_true(_read(scratch + "/oci-bin/prog") == _bytes("old program"))
    assert_true(isdir(scratch + "/oci-bin/.prog-6"), "the directory is left")
    _remove_tree(scratch)


def test_a_staged_file_that_cannot_be_made_executable_fails_and_keeps_the_program() raises:
    # Catches a failure of the chmod step hidden, the program replaced by a
    # file that was not made executable, and a partial install reported done.
    var scratch = _scratch()
    var first = TestFill(_bytes("old program"))
    _ = publish(scratch, "prog", 5, first)
    var fill = TestFill(_bytes("new"), "", scratch + "/oci-bin/.prog-5")
    var failed = False
    try:
        _ = publish(scratch, "prog", 5, fill)
    except e:
        failed = e.kind == InstallErrorKind.IO and "No such file or directory" in String(e)
    assert_true(failed)
    assert_true(_read(scratch + "/oci-bin/prog") == _bytes("old program"))
    assert_equal(len(listdir(scratch + "/oci-bin")), 1)
    _remove_tree(scratch)


def test_a_first_install_that_cannot_be_renamed_leaves_no_staged_file() raises:
    # Catches a rename onto a directory that leaves the staged file behind, and
    # one that takes the directory's contents.
    var scratch = _scratch()
    makedirs(scratch + "/oci-bin/prog/inside")
    var fill = TestFill(_bytes("new"))
    var failed = False
    try:
        _ = publish(scratch, "prog", 5, fill)
    except e:
        failed = e.kind == InstallErrorKind.IO
    assert_true(failed)
    assert_false(exists(scratch + "/oci-bin/.prog-5"), "the staged file is removed")
    assert_true(isdir(scratch + "/oci-bin/prog/inside"), "the directory is untouched")
    _remove_tree(scratch)


def test_a_daemon_that_cannot_be_read_installs_nothing() raises:
    # Catches an unreadable daemon installed as an empty program (every
    # supervisor start would then fail), and a staged file left behind.
    var scratch = _scratch()
    var failed = False
    try:
        _ = install_daemon(scratch, scratch + "/absent", 9)
    except e:
        failed = e.kind == InstallErrorKind.IO and (scratch + "/absent") in String(e)
    assert_true(failed)
    assert_equal(len(listdir(scratch + "/oci-bin")), 0, "the directory holds nothing")
    _put(scratch + "/the-daemon", "daemon bytes")
    var path = install_daemon(scratch, scratch + "/the-daemon", 9)
    assert_equal(path, scratch + "/oci-bin/daemon")
    assert_true(_read(path) == _bytes("daemon bytes"))
    assert_equal(_mode(path), 0o755)
    _remove_tree(scratch)


def main() raises:
    test_the_init_is_installed_executable_by_others_and_replaced_atomically()
    test_the_directory_is_made_0755_whatever_it_was_and_the_staged_name_is_the_pid()
    test_a_write_that_fails_keeps_the_installed_program_and_no_staged_file()
    test_a_directory_that_cannot_be_made_fails_before_the_writer_runs()
    test_a_staged_file_that_cannot_be_made_fails_with_its_own_error()
    test_a_staged_file_that_cannot_be_made_executable_fails_and_keeps_the_program()
    test_a_first_install_that_cannot_be_renamed_leaves_no_staged_file()
    test_a_daemon_that_cannot_be_read_installs_nothing()
    print("test_init_install: PASS")
