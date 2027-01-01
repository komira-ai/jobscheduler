# =============================================================================
# test_seams.mojo: the machine's own files, as `SystemFiles` reads them.
#
# Every file is written in a private scratch directory of its own; nothing
# reads a fixed path of the host.
# =============================================================================

from std.os.path import realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat
from libc.process_calls import geteuid

from js_agent_host.seams import FileReader, ReadFailed, SystemFiles, read_file_facts


def _chmod(path: String, mode: Int) raises:
    """Give `path` exactly `mode`."""
    try:
        fchmodat(at_cwd(), path, mode)
    except e:
        raise Error("test: chmod failed for '" + path + "': " + String(e))


def _scratch() raises -> String:
    """A new private directory, as its real path."""
    var dir = realpath(mkdtemp())
    _chmod(dir, 0o700)
    return dir^


def _write_bytes(path: String, bytes: List[UInt8]) raises:
    """Write `bytes` to `path`."""
    with open(path, "w") as f:
        f.write_bytes(Span(bytes))


def _text(bytes: List[UInt8]) -> String:
    """The text of `bytes`, which are UTF-8."""
    return String(unsafe_from_utf8=Span(bytes))


def _read_said(files: SystemFiles, path: String) -> String:
    """What `files.read(path)` gives: the text, or `refused: <why>`."""
    try:
        return files.read(path)
    except e:
        return "refused: " + e.message


def _read_through[R: FileReader](files: R, path: String) raises -> String:
    """The text of `path` read through the `FileReader` seam."""
    try:
        return files.read(path)
    except e:
        raise Error(e.message)


def test_the_system_reads_a_file_as_its_text() raises:
    """`SystemFiles.read` gives the whole text of a file, through the seam as
    well as directly, and the empty file as the empty text.

    Catches: a read that drops a final line, or stops at the first one."""
    var dir = _scratch()
    var path = dir + "/meminfo"
    with open(path, "w") as f:
        f.write("MemTotal: 16 kB\nSwapTotal: 0 kB\n")
    var files = SystemFiles()
    assert_equal(_read_said(files, path), "MemTotal: 16 kB\nSwapTotal: 0 kB\n")
    assert_equal(_read_through(files, path), "MemTotal: 16 kB\nSwapTotal: 0 kB\n")
    var empty = dir + "/empty"
    with open(empty, "w") as f:
        f.write("")
    assert_equal(_read_said(files, empty), "")


def test_the_system_refuses_a_file_that_is_not_utf8_by_its_path() raises:
    """A file holding a byte that is not UTF-8 is refused with its path and
    Rust's words, `stream did not contain valid UTF-8`, and no byte of it.

    Catches: bytes that are not text handed on as a string."""
    var dir = _scratch()
    var path = dir + "/binary"
    var bytes: List[UInt8] = [UInt8(0x61), UInt8(0xFF), UInt8(0x62)]
    _write_bytes(path, bytes)
    assert_equal(
        _read_said(SystemFiles(), path),
        "refused: " + path + ": stream did not contain valid UTF-8",
    )


def test_the_system_refuses_a_missing_file_by_its_path() raises:
    """A file that is not there is refused with its path first.

    Catches: a missing file read as the empty text."""
    var path = _scratch() + "/absent"
    var said = _read_said(SystemFiles(), path)
    assert_true(said.startswith("refused: " + path + ": "), said)


def test_the_facts_of_a_file_are_its_kind_mode_owner_and_bytes() raises:
    """`SystemFiles.facts` of a file of mode 0640 says it is regular, its
    mode, its owner (the user running the test) and its bytes.

    Catches: the mode read with its file type bits, or the owner of another
    file."""
    var dir = _scratch()
    var path = dir + "/flags"
    with open(path, "w") as f:
        f.write("--pool=p\n")
    _chmod(path, 0o640)
    var facts = SystemFiles().facts(path)
    assert_true(facts.regular)
    assert_equal(facts.mode, 0o640)
    assert_equal(Int(facts.uid), Int(geteuid()))
    assert_equal(_text(facts.bytes), "--pool=p\n")


def test_the_facts_of_a_file_hold_one_byte_past_the_cap() raises:
    """`read_file_facts` with a cap of 4 holds 5 bytes of a 10-byte file (one
    past the cap, so the caller sees it is larger), and all of a file of 4.

    Catches: a file taken for the part of it that fits the cap."""
    var dir = _scratch()
    var ten = dir + "/ten"
    with open(ten, "w") as f:
        f.write("0123456789")
    assert_equal(_text(read_file_facts(ten, 4).bytes), "01234")
    var four = dir + "/four"
    with open(four, "w") as f:
        f.write("0123")
    assert_equal(_text(read_file_facts(four, 4).bytes), "0123")


def test_the_facts_of_a_directory_say_it_is_not_regular() raises:
    """A directory is not a regular file, and nothing of it is read.

    Catches: a directory taken for a flags file, or read."""
    var dir = _scratch()
    var facts = SystemFiles().facts(dir)
    assert_false(facts.regular)
    assert_equal(len(facts.bytes), 0)
    assert_equal(facts.mode, 0o700)


def test_the_facts_of_a_missing_file_are_refused() raises:
    """A file that is not there cannot be looked at: the failure names the
    call.

    Catches: a missing file taken for an empty one."""
    var path = _scratch() + "/absent"
    var said = String("read")
    try:
        _ = read_file_facts(path, 16)
    except e:
        said = e.message.copy()
    assert_true(said.find("ENOENT").or_else(-1) >= 0, said)


def main() raises:
    test_the_system_reads_a_file_as_its_text()
    test_the_system_refuses_a_file_that_is_not_utf8_by_its_path()
    test_the_system_refuses_a_missing_file_by_its_path()
    test_the_facts_of_a_file_are_its_kind_mode_owner_and_bytes()
    test_the_facts_of_a_file_hold_one_byte_past_the_cap()
    test_the_facts_of_a_directory_say_it_is_not_regular()
    test_the_facts_of_a_missing_file_are_refused()
    print("test_seams: PASS")
