# =============================================================================
# test_fixtures.mojo: the exit record, byte for byte, against the fixture files
# the Rust crate `js-supervise` holds under crates/js-supervise/tests/fixtures/
# (BUCK `test_data` stages them in this test's directory).
#
# The Rust tests of crates/js-supervise/tests/fixtures.rs make the same values
# with the Rust writer and check the same bytes, and read the same files back:
#   the_writer_makes_the_bytes_of_each_fixture,
#   each_fixture_reads_as_the_record_it_was_made_from,
#   a_record_with_members_a_later_form_adds_is_read and
#   a_version_2_record_is_refused;
# each is ported here, the first two as three checks of each file: the writer
# makes the file's bytes (`encode_record` and `write_record`), the reader reads
# the file as its value, and the record read is written again as the same bytes.
#
# Differences from the Rust tests: the refusal of a version 2 record is asserted
# by the whole text with this package's path in it.
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_true

from js_supervise import (
    ExitRecord,
    LogTail,
    RunEnd,
    StreamTail,
    decode_record,
    encode_record,
    exit_record_path,
    read_exit_record,
    write_record,
)

# Where the BUCK file puts the fixtures, from the test's current directory.
comptime _DIR: String = "src/js_supervise/tests/fixtures/"


def _remove_tree(path: String):
    """Removes `path` and everything under it; what cannot be removed is
    left."""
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


def _file(name: String) raises -> List[UInt8]:
    """The bytes of the fixture file `name`."""
    with open(_DIR + name, "r") as f:
        return f.read_bytes()


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _stream(bytes: List[UInt8], total: UInt64, cut: Bool) -> StreamTail:
    return StreamTail(bytes.copy(), total, cut)


def _exited() -> ExitRecord:
    """The record of `exited.json`, which `unknown_members.json` reads as."""
    return ExitRecord(
        RunEnd.Exited(7),
        LogTail(_stream(_bytes("out\n"), 4, False), _stream(_bytes("err\n"), 9, True)),
        UInt64(1234),
    )


def _every_byte() -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(256):
        out.append(UInt8(i))
    return out^


def _failed_text() -> String:
    """The text of `failed_escapes.json`: a quote, a newline, a letter outside
    ASCII, a tab, a backslash, controls that have a short escape and ones that
    have a `\\u00xx`, and DEL."""
    return (
        'crun run: "quoted"'
        + chr(10)
        + "second line "
        + chr(0xE9)
        + chr(9)
        + "\\ "
        + chr(1)
        + chr(8)
        + chr(12)
        + chr(31)
        + chr(13)
        + chr(127)
    )


def _written_names() -> List[String]:
    """The fixtures that are what the writer makes of a value, in the order
    of `_written_values`."""
    var names = List[String]()
    names.append("exited.json")
    names.append("exited_negative.json")
    names.append("failed_escapes.json")
    names.append("tails.json")
    names.append("file_cut.json")
    return names^


def _written_values() -> List[ExitRecord]:
    """The values whose bytes the fixtures are."""
    var values = List[ExitRecord]()
    values.append(_exited())
    values.append(ExitRecord(RunEnd.Exited(-1), LogTail(), UInt64(0)))
    values.append(
        ExitRecord(
            RunEnd.Failed(_failed_text()),
            LogTail(_stream(_every_byte(), UInt64.MAX, True), StreamTail()),
            UInt64.MAX,
        )
    )
    var odd = List[UInt8]()
    odd.append(0xFF)
    odd.append(0xFE)
    odd.append(0x00)
    odd.append(0x80)
    odd.append(UInt8(ord("a")))
    values.append(
        ExitRecord(
            RunEnd.Exited(0),
            LogTail(_stream(odd, 5, False), StreamTail()),
            UInt64(1_700_000_000_000),
        )
    )
    values.append(
        ExitRecord(
            RunEnd.Exited(0),
            LogTail(
                _stream(_bytes("tail"), UInt64(5_000_000_000), True),
                _stream(_bytes("e"), 1, True),
            ),
            UInt64(42),
        )
    )
    return values^


def test_the_writer_makes_the_bytes_of_each_fixture() raises:
    """Each fixture is what `encode_record` makes of its value and what
    `write_record` leaves in the lease directory (keys in sorted order, no
    spaces, the tail in lowercase hex, `\\u00xx` for control characters, other
    text as it is), and nothing else is left beside it."""
    var names = _written_names()
    var values = _written_values()
    var lease = realpath(mkdtemp())
    for i in range(len(names)):
        var file = _file(names[i])
        assert_true(encode_record(values[i]) == file, names[i] + ": the encoding differs from the file")
        write_record(lease, values[i])
        with open(exit_record_path(lease), "r") as f:
            assert_true(f.read_bytes() == file, names[i] + ": the written file differs from the fixture")
        assert_equal(len(listdir(lease)), 1)
    _remove_tree(lease)
    print("  test_the_writer_makes_the_bytes_of_each_fixture: PASS")


def test_each_fixture_reads_as_the_record_it_was_made_from() raises:
    """Each fixture file is read as its value, by the decoder and from a lease
    directory, and the record read is written again as the same bytes."""
    var names = _written_names()
    var values = _written_values()
    var lease = realpath(mkdtemp())
    for i in range(len(names)):
        var file = _file(names[i])
        assert_true(decode_record(file) == values[i], names[i] + ": the decoded value differs")
        with open(exit_record_path(lease), "w") as f:
            f.write_bytes(Span(file))
        var read = read_exit_record(lease)
        assert_true(Bool(read), names[i] + ": no record")
        assert_true(read.value() == values[i], names[i] + ": the value read differs")
        assert_true(encode_record(read.value()) == file, names[i] + ": read then written differs")
    _remove_tree(lease)
    print("  test_each_fixture_reads_as_the_record_it_was_made_from: PASS")


def test_a_record_with_members_a_later_form_adds_is_read() raises:
    """A file with members the form does not know, in another order and with
    spaces between tokens and a newline at its end, is read as the record it
    holds, and written as the canonical bytes of `exited.json`."""
    var file = _file("unknown_members.json")
    var record = decode_record(file)
    assert_true(record == _exited())
    assert_true(encode_record(record) == _file("exited.json"))
    var lease = realpath(mkdtemp())
    with open(exit_record_path(lease), "w") as f:
        f.write_bytes(Span(file))
    assert_true(read_exit_record(lease).value() == _exited())
    _remove_tree(lease)
    print("  test_a_record_with_members_a_later_form_adds_is_read: PASS")


def test_a_version_2_record_is_refused() raises:
    """A version 2 record is refused, and the refusal says which version it saw
    and names the file."""
    var lease = realpath(mkdtemp())
    with open(exit_record_path(lease), "w") as f:
        f.write_bytes(Span(_file("version_2.json")))
    var why = String()
    try:
        _ = read_exit_record(lease)
    except e:
        why = String(e)
    assert_equal(why, exit_record_path(lease) + ": the form version is Some(2), not 1")
    var bare = String()
    try:
        _ = decode_record(_file("version_2.json"))
    except e:
        bare = String(e)
    assert_equal(bare, "the form version is Some(2), not 1")
    _remove_tree(lease)
    print("  test_a_version_2_record_is_refused: PASS")


def main() raises:
    test_the_writer_makes_the_bytes_of_each_fixture()
    test_each_fixture_reads_as_the_record_it_was_made_from()
    test_a_record_with_members_a_later_form_adds_is_read()
    test_a_version_2_record_is_refused()
    print("test_fixtures: PASS")
