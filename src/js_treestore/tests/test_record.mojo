# =============================================================================
# test_record.mojo: the record `trees/<hex>.sealed`, byte for byte.
#
# There is no Rust test file for the record: the Rust tests read it through
# `serde_json` in `ensure.rs`, `restart.rs` and `review.rs`. These tests pin the
# bytes serde_json writes, so a Mojo store and a Rust store read each other's
# records (the compatibility B8 asks for), and the refusals of `read`.
# =============================================================================

from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_treestore import Record


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _id() -> String:
    return "sha256:" + String("ab") * 32


def _blob() -> String:
    return "sha256:" + String("cd") * 32


def _text() -> String:
    return (
        '{"diff_id":"' + _id() + '","blob":"' + _blob()
        + '","extractor_version":1,"bytes":15}'
    )


def test_a_record_is_written_as_serde_json_writes_it() raises:
    """The record's bytes are compact JSON with the members in the order
    diff_id, blob, extractor_version, bytes, no space and no trailing newline.
    Catches a field order or spacing a Rust store would not read back as
    written."""
    var record = Record(_id(), _blob(), 1, 15)
    assert_equal(String(unsafe_from_utf8=record.to_bytes()), _text())


def test_a_record_reads_back_what_was_written() raises:
    """`parse` of `to_bytes` is the same record, including the largest version
    and size. Catches a number that loses a digit."""
    var record = Record(_id(), _blob(), UInt32.MAX, UInt64.MAX)
    var back = Record.parse(record.to_bytes())
    assert_true(Bool(back))
    assert_true(back.value() == record)
    assert_true(back.value() != Record(_id(), _blob(), 1, 15))


def test_a_record_that_does_not_fit_is_not_read() raises:
    """Text that is not JSON, not an object, short of a member, with a repeated
    or unknown member, a member of another type, a non-integral or out-of-range
    number, or a byte outside ASCII reads as no record. Catches a record taken
    on trust."""
    var bad: List[String] = [
        "not json",
        "[]",
        "{}",
        '{"diff_id":"x","blob":"y","extractor_version":1}',
        '{"diff_id":"x","blob":"y","extractor_version":1,"bytes":1,"extra":2}',
        '{"diff_id":"x","blob":"y","extractor_version":1,"extractor_version":2,"bytes":1}',
        '{"diff_id":"x","blob":"y","extractor_version":1,"other":1}',
        '{"diff_id":1,"blob":"y","extractor_version":1,"bytes":1}',
        '{"diff_id":"x","blob":2,"extractor_version":1,"bytes":1}',
        '{"diff_id":"x","blob":"y","extractor_version":1.5,"bytes":1}',
        '{"diff_id":"x","blob":"y","extractor_version":1,"bytes":-1}',
        '{"diff_id":"x","blob":"y","extractor_version":4294967296,"bytes":1}',
        '{"diff_id":"é","blob":"y","extractor_version":1,"bytes":1}',
    ]
    for text in bad:
        assert_false(Bool(Record.parse(_bytes(String(text)))))
    var raw = _bytes('{"diff_id":"x","blob":"y","extractor_version":1,"bytes":1}')
    raw[2] = 0xC3
    assert_false(Bool(Record.parse(raw)))


def test_a_record_file_is_read_only_when_it_names_the_tree() raises:
    """`read` answers the record in a file that parses and names the diff id
    asked for, and nothing for a missing file, a file that does not parse and a
    file that names another tree. Catches a record of one tree taken for
    another's."""
    var dir = mkdtemp()
    Path(dir + "/ok").write_text(_text())
    var found = Record.read(dir + "/ok", _id())
    assert_true(Bool(found))
    assert_equal(found.value().bytes, UInt64(15))
    assert_false(Bool(Record.read(dir + "/ok", "sha256:" + String("00") * 32)))
    assert_false(Bool(Record.read(dir + "/missing", _id())))
    Path(dir + "/junk").write_text("{")
    assert_false(Bool(Record.read(dir + "/junk", _id())))


def main() raises:
    test_a_record_is_written_as_serde_json_writes_it()
    test_a_record_reads_back_what_was_written()
    test_a_record_that_does_not_fit_is_not_read()
    test_a_record_file_is_read_only_when_it_names_the_tree()
    print("test_record: PASS")
