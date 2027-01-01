# =============================================================================
# test_replace.mojo: the file posture of the shell's two state files, in one
# place: a file replaced whole, readable by its owner only, and read back.
#
# The port of the posture cases of crates/js-lease-server/tests/scaler/
# unremoved_file.rs and records_file.rs, and of `replace` and `read_if_present`
# of crates/js-lease-server/src/agent_state.rs: the whole text goes to a new
# file beside the file that only the owner can use, which is synced, renamed over
# the old one, and the directory synced.
#
# The error text of a step that failed is `<path>: <step>: <errno text>`. The
# path is the temporary file's (`<file>.tmp`) for a step on it, so a missing
# directory is `<file>.tmp: open: ...`.
#
# Catches: a file others can read (it names the machines the scaler pays for), a
# write in place (a crash would leave half of it), a half-made temporary file read
# in place of the file or its mode kept, a second save that does not replace the
# first whole (an empty one included), a failed write that says nothing, and a
# reader that takes a directory or a file others can read for the file.
# =============================================================================

from std.os import listdir, mkdir
from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat
from libc.path_calls import lstat
from runtime_paths import test_tmpdir

from js_scaler_shell.replace import _directory_of, read_if_present, replace


def _dir(name: String) raises -> String:
    """A new directory of this test's own under the run's scratch directory."""
    var path = test_tmpdir() + "/" + name
    mkdir(path)
    return path^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _mode(path: String) raises -> Int:
    var entry = lstat(path)
    assert_true(Bool(entry))
    return Int(entry.value().mode & 0o777)


def _put(path: String, bytes: List[UInt8], mode: Int) raises:
    """A file at `path` with `bytes` and the mode `mode`, as a crash or another
    program could have left it."""
    Path(path).write_bytes(Span(bytes))
    fchmodat(at_cwd(), path, mode)


def test_a_replaced_file_is_whole_and_owner_only() raises:
    """(new) A replaced file holds the bytes given, in a file only its owner can
    use, with no temporary file left beside it."""
    var dir = _dir("replace_whole")
    var path = dir + "/state"
    replace(path, _bytes("{\"version\":1}"))
    assert_equal(String(unsafe_from_utf8=Span(Path(path).read_bytes())), "{\"version\":1}")
    assert_equal(_mode(path), 0o600)
    var beside = listdir(dir)
    assert_equal(len(beside), 1)
    assert_equal(beside[0], "state")


def test_a_second_replace_is_whole_even_when_empty() raises:
    """(new) A second replace gives the file the new bytes only, and an empty one
    leaves an empty file (not a missing one), still owner-only."""
    var dir = _dir("replace_twice")
    var path = dir + "/state"
    replace(path, _bytes("a longer first text"))
    replace(path, _bytes("short"))
    assert_equal(String(unsafe_from_utf8=Span(Path(path).read_bytes())), "short")
    replace(path, List[UInt8]())
    var read = read_if_present(path)
    assert_true(Bool(read))
    assert_equal(len(read.value()), 0)
    assert_equal(_mode(path), 0o600)
    assert_equal(len(listdir(dir)), 1)


def test_a_half_made_temporary_with_another_mode_is_replaced_by_an_owner_only_one() raises:
    """(new) A half-made file a crash left under the temporary name, with a mode
    anyone can read, is never read in place of the file and is replaced by a new
    owner-only file that is renamed into place."""
    var dir = _dir("replace_stale")
    var path = dir + "/state"
    _put(path + ".tmp", _bytes("{ half of a file"), 0o644)
    assert_equal(_mode(path + ".tmp"), 0o644)
    assert_false(Bool(read_if_present(path)))
    replace(path, _bytes("whole"))
    assert_equal(String(unsafe_from_utf8=Span(Path(path).read_bytes())), "whole")
    assert_equal(_mode(path), 0o600)
    var beside = listdir(dir)
    assert_equal(len(beside), 1)
    assert_equal(beside[0], "state")


def test_a_replace_in_a_missing_directory_is_an_error_naming_the_step() raises:
    """(new) A replace in a directory that is not there is an error that names
    the temporary file and the step that failed, and makes nothing."""
    var dir = _dir("replace_missing")
    var path = dir + "/absent/state"
    var text = String()
    try:
        replace(path, _bytes("x"))
    except e:
        text = e.text.copy()
    assert_true(text.startswith(path + ".tmp: open: "))
    assert_true(text.find("ENOENT").or_else(-1) >= 0)
    assert_equal(len(listdir(dir)), 0)


def test_read_if_present_is_none_for_a_missing_file() raises:
    """(new) No file is none, not an error."""
    var dir = _dir("read_missing")
    assert_false(Bool(read_if_present(dir + "/state")))


def test_read_if_present_reads_the_bytes() raises:
    """(new) The bytes of an owner-only file come back as they are, bytes that
    are not text included."""
    var dir = _dir("read_bytes")
    var path = dir + "/state"
    var odd = List[UInt8]()
    odd.append(0xFF)
    odd.append(0xFE)
    odd.append(0)
    replace(path, odd)
    var read = read_if_present(path)
    assert_true(Bool(read))
    assert_equal(len(read.value()), 3)
    assert_equal(read.value()[0], 0xFF)
    assert_equal(read.value()[1], 0xFE)
    assert_equal(read.value()[2], 0)


def _refusal(path: String) -> String:
    """The text of the error `read_if_present` raises for `path`, empty when it
    reads."""
    try:
        _ = read_if_present(path)
    except e:
        return e.text.copy()
    return String()


def test_read_if_present_refuses_a_file_others_can_read() raises:
    """(new) A file that is not owner-only is refused by an error that names the
    file and the mode it must have (0600), as the Rust readers refuse it."""
    var dir = _dir("read_readable")
    var path = dir + "/state"
    _put(path, _bytes("{}"), 0o644)
    var text = _refusal(path)
    assert_true(text.startswith(path + " must be a regular file"))
    assert_true(text.find("0600").or_else(-1) >= 0)


def test_read_if_present_refuses_a_directory() raises:
    """(new) A directory where the file should be is an error naming it, not an
    empty file and not none."""
    var dir = _dir("read_directory")
    var path = dir + "/state"
    mkdir(path)
    var text = _refusal(path)
    assert_true(text.startswith(path + " must be a regular file"))
    assert_true(text.byte_length() > path.byte_length() + 2)


def test_the_directory_of_a_path_is_what_comes_before_its_last_slash() raises:
    """(new) The directory a replaced file is synced through is the path before
    its last `/`; `.` for a bare name and `/` for a file of the root."""
    assert_equal(_directory_of("/a/b/c"), "/a/b")
    assert_equal(_directory_of("name"), ".")
    assert_equal(_directory_of("/name"), "/")


def main() raises:
    test_a_replaced_file_is_whole_and_owner_only()
    print("test_a_replaced_file_is_whole_and_owner_only: PASS")
    test_a_second_replace_is_whole_even_when_empty()
    print("test_a_second_replace_is_whole_even_when_empty: PASS")
    test_a_half_made_temporary_with_another_mode_is_replaced_by_an_owner_only_one()
    print("test_a_half_made_temporary_with_another_mode_is_replaced_by_an_owner_only_one: PASS")
    test_a_replace_in_a_missing_directory_is_an_error_naming_the_step()
    print("test_a_replace_in_a_missing_directory_is_an_error_naming_the_step: PASS")
    test_read_if_present_is_none_for_a_missing_file()
    print("test_read_if_present_is_none_for_a_missing_file: PASS")
    test_read_if_present_reads_the_bytes()
    print("test_read_if_present_reads_the_bytes: PASS")
    test_read_if_present_refuses_a_file_others_can_read()
    print("test_read_if_present_refuses_a_file_others_can_read: PASS")
    test_read_if_present_refuses_a_directory()
    print("test_read_if_present_refuses_a_directory: PASS")
    test_the_directory_of_a_path_is_what_comes_before_its_last_slash()
    print("test_the_directory_of_a_path_is_what_comes_before_its_last_slash: PASS")
