# =============================================================================
# test_holder.mojo: who holds a SQLite store's writer lock, read from the token
# in `<file>.lock` without taking the lock (js_state.sqlite.guard:
# `recorded_holder` and `live_holder`).
#
# The ported tests of crates/js-state/tests/sqlite_writer_lock.rs that read the
# probe (`a_probe_of_a_lock_nobody_holds_is_free`,
# `a_probe_of_a_held_lock_names_the_holding_process`,
# `a_probe_of_a_token_whose_process_is_gone_is_free`,
# `probing_a_held_lock_does_not_disturb_its_holder`,
# `a_probe_that_cannot_read_the_lock_file_fails_and_names_the_file`), without
# `WriterLock.probe` and `WriterTarget`, which this port does not have: the
# update hook calls `recorded_holder` itself.
#
# Differences from the Rust tests:
# - a process is live when `/proc/<pid>` is there (komira's `libc` has no
#   `kill(pid, 0)`), so the probe is Linux's;
# - the token written by the holder is read back with the standard library, and
#   the process id in it is this process's, read from `/proc/self`;
# - the text of a lock file that cannot be read is the text of the call that
#   failed (the Rust test pins the operating system's `Is a directory (os
#   error 21)`): the test pins the sentence round it, which names the file;
# - a test removes its directory when it ends; one that fails leaves it.
# =============================================================================

from std.os import listdir, mkdir, remove, rmdir
from std.os.path import isdir, islink, realpath
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.path_calls import readlink

from js_state.sqlite import SqliteError, StoreLock
from js_state.sqlite.`guard` import live_holder, recorded_holder

comptime _NO_SUCH_PID = "2147483647"


def _scratch() raises -> String:
    """A new, empty directory of this test's own."""
    return realpath(mkdtemp())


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


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _read(path: String) raises -> String:
    return Path(path).read_text()


def _holder(db: String) raises -> String:
    """The holder of `db`, which must read as held."""
    var found = recorded_holder(db)
    assert_true(Bool(found), "the lock reads as free")
    return found.value()


def _my_pid() raises -> String:
    return String(Int(readlink("/proc/self")))


def test_a_probe_of_a_lock_nobody_holds_is_free() raises:
    """A missing directory, no lock file and an empty one (what a drop leaves) all read as free."""
    var dir = _scratch()
    assert_false(Bool(recorded_holder(dir + "/absent/state.db")))
    var db = dir + "/state.db"
    assert_false(Bool(recorded_holder(db)), "no lock file yet")
    var held = StoreLock.take(db)
    _ = held^
    assert_equal(_read(db + ".lock"), "")
    assert_false(Bool(recorded_holder(db)), "an empty lock file")
    _remove_tree(dir)


def test_a_probe_of_a_held_lock_names_the_holding_process() raises:
    """A held lock is `<pid>@<micros>` of the holding process (this one), the same through another spelling of the path, and the whole file is the token and a newline."""
    var dir = _scratch()
    var db = dir + "/state.db"
    _write(db + ".lock", "2147483647@99999999999999999999999999\n")
    var held = StoreLock.take(db)
    var holder = _holder(db)
    var at = holder.find("@").or_else(-1)
    assert_true(at > 0, holder)
    assert_equal(String(holder[byte=0:at]), _my_pid())
    var micros = String(holder[byte = at + 1 :])
    assert_equal(micros.byte_length(), 16)
    for b in micros.as_bytes():
        assert_true(b >= UInt8(ord("0")) and b <= UInt8(ord("9")), holder)
    assert_equal(_read(db + ".lock"), holder + "\n")
    assert_equal(_holder(dir + "/./state.db"), holder)
    _ = held^
    assert_false(Bool(recorded_holder(db)))
    _remove_tree(dir)


def test_a_probe_of_a_token_whose_process_is_gone_is_free() raises:
    """A token of a process that does not exist reads as free, with or without its stamp; one whose process id cannot be read is kept as it is, not called free."""
    var dir = _scratch()
    var db = dir + "/state.db"
    _write(db + ".lock", _NO_SUCH_PID + "@1762426458155219\n")
    assert_false(Bool(recorded_holder(db)))
    _write(db + ".lock", _NO_SUCH_PID)
    assert_false(Bool(recorded_holder(db)))
    for unreadable in ["not-a-pid@1", "0@1", "-1@1", "99999999999@1", "@1"]:
        _write(db + ".lock", String(unreadable))
        assert_equal(_holder(db), String(unreadable))
    # A token of a live process, with white space around it, is trimmed.
    _write(db + ".lock", "  " + _my_pid() + "@7 \n\n")
    assert_equal(_holder(db), _my_pid() + "@7")
    _remove_tree(dir)


def test_live_holder_reads_the_token_alone() raises:
    """`live_holder` is nothing for an empty or blank token, and the trimmed token for a live process or an unreadable id."""
    assert_false(Bool(live_holder("")))
    assert_false(Bool(live_holder(" \n")))
    assert_false(Bool(live_holder(_NO_SUCH_PID + "@5")))
    assert_equal(live_holder(_my_pid() + "@5\n").value(), _my_pid() + "@5")
    assert_equal(live_holder("abc").value(), "abc")


def test_probing_a_held_lock_does_not_disturb_its_holder() raises:
    """Probing a held lock leaves its token as it was and its lock taken: the holder is the same every time, and a second take is still refused."""
    var dir = _scratch()
    var db = dir + "/state.db"
    var held = StoreLock.take(db)
    var before = _read(db + ".lock")
    var holder = _holder(db)
    for _ in range(3):
        assert_equal(_holder(db), holder)
    assert_equal(_read(db + ".lock"), before)
    var refused = False
    try:
        _ = StoreLock.take(db)
    except e:
        refused = e.is_locked()
    assert_true(refused)
    _ = held^
    assert_false(Bool(recorded_holder(db)))
    _remove_tree(dir)


def test_a_probe_that_cannot_read_the_lock_file_fails_and_names_the_file() raises:
    """A lock file that cannot be read (a directory in its place) is an error that names the state file, not a free lock."""
    var dir = _scratch()
    var db = dir + "/state.db"
    mkdir(db + ".lock")
    var said = String()
    try:
        _ = recorded_holder(db)
    except e:
        assert_true(e.is_io())
        said = String(e)
    assert_true(said.startswith("the lock of " + db + ": "), said)
    _remove_tree(dir)


def main() raises:
    test_a_probe_of_a_lock_nobody_holds_is_free()
    test_a_probe_of_a_held_lock_names_the_holding_process()
    test_a_probe_of_a_token_whose_process_is_gone_is_free()
    test_live_holder_reads_the_token_alone()
    test_probing_a_held_lock_does_not_disturb_its_holder()
    test_a_probe_that_cannot_read_the_lock_file_fails_and_names_the_file()
    print("test_holder: PASS")
