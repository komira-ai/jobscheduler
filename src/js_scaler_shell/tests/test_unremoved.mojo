# =============================================================================
# test_unremoved.mojo: the file of hosts the registry refused to remove: its
# format, how it is written, and what a reader refuses.
#
# The port of crates/js-lease-server/tests/scaler/unremoved_file.rs, with the
# golden file of the Rust crate (`golden/unremoved_v1.json`, which the Rust
# reader reads and the Mojo writer writes byte for byte), and of `encode` and
# `decode` of crates/js-lease-server/src/scaler/unremoved.rs.
#
# A refusal of the reader reads `--state-file: <path> is not a valid scaler
# unremoved-hosts file: <why>`. The reasons the Rust reader takes from serde
# (not JSON, a hosts value that is not a list, a missing hosts key) are the Mojo
# reader's own words: the tests hold them to name the key and to be there.
#
# Catches: a change of the format that a file written by an earlier release would
# not survive (a renamed field, another order, a new version number), a file
# others can read, a write in place, a reader that takes a temporary file, a
# missing file refused at start (a pool that never had a refusal would not
# start), a save that cannot fail, and a damaged file read as an empty list,
# which would drop the retries without a word.
# =============================================================================

from std.os import listdir, mkdir, remove
from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat
from libc.path_calls import lstat
from runtime_paths import test_tmpdir

from js_scaler_shell.unremoved import UnremovedFile, decode, encode


def _dir(name: String) raises -> String:
    var path = test_tmpdir() + "/" + name
    mkdir(path)
    return path^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _text(path: String) raises -> String:
    return String(unsafe_from_utf8=Span(Path(path).read_bytes()))


def _put(path: String, bytes: List[UInt8], mode: Int) raises:
    Path(path).write_bytes(Span(bytes))
    fchmodat(at_cwd(), path, mode)


def _mode(path: String) raises -> Int:
    var entry = lstat(path)
    assert_true(Bool(entry))
    return Int(entry.value().mode & 0o777)


def _hosts(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name.copy())
    return out^


def _load_refusal(file: UnremovedFile) -> String:
    """The text of the error `load` raises, empty when it reads."""
    try:
        _ = file.load()
    except e:
        return String(e)
    return String()


def _decode_refusal(text: String) -> String:
    try:
        _ = decode(text)
    except e:
        return String(e)
    return String()


def test_version_one_is_the_golden_text() raises:
    """(ported) The text of the file is exactly the golden, with the hosts in
    order whatever order they were given, and the golden reads back as the same
    hosts."""
    var dir = _dir("unremoved_golden")
    var path = dir + "/state.scaler.unremoved"
    var file = UnremovedFile(path)
    file.save(_hosts("js-burst-0002", "js-burst-0001"))
    var golden = _text("golden/unremoved_v1.json")
    assert_equal(golden, '{"version":1,"hosts":["js-burst-0001","js-burst-0002"]}')
    assert_equal(_text(path), golden)

    _put(path, _bytes(golden), 0o600)
    var loaded = file.load()
    assert_equal(len(loaded), 2)
    assert_equal(loaded[0], "js-burst-0001")
    assert_equal(loaded[1], "js-burst-0002")


def test_the_hosts_are_written_whole_owner_only_and_read_back() raises:
    """(ported) The file is written owner-only with no temporary file left beside
    it, a second save replaces it whole (an empty set included), and a half-made
    file a crash left under the temporary name, with a mode anyone can read, is
    replaced by a new owner-only one and never read in place of the file."""
    var dir = _dir("unremoved_posture")
    var path = dir + "/state.scaler.unremoved"
    var file = UnremovedFile(path)
    var stale = path + ".tmp"
    _put(stale, _bytes("{ half of a file"), 0o644)

    file.save(_hosts("js-a"))
    assert_equal(_mode(path), 0o600)
    var beside = listdir(dir)
    assert_equal(len(beside), 1)
    assert_equal(beside[0], "state.scaler.unremoved")
    var loaded = file.load()
    assert_equal(len(loaded), 1)
    assert_equal(loaded[0], "js-a")

    file.save(List[String]())
    assert_equal(len(file.load()), 0)
    assert_equal(_text(path), '{"version":1,"hosts":[]}')
    assert_equal(_mode(path), 0o600)


def test_a_missing_file_is_an_empty_list() raises:
    """(ported) No file is an empty list, not a refusal."""
    var dir = _dir("unremoved_missing")
    var file = UnremovedFile(dir + "/state.scaler.unremoved")
    assert_equal(len(file.load()), 0)


def test_a_save_that_cannot_be_made_is_an_error() raises:
    """(ported) A save into a directory that is not there is an error, and makes
    no file."""
    var dir = _dir("unremoved_absent")
    var absent = UnremovedFile(dir + "/absent/state.scaler.unremoved")
    var failed = False
    try:
        absent.save(_hosts("js-a"))
    except:
        failed = True
    assert_true(failed)
    assert_equal(len(listdir(dir)), 0)


def test_a_file_that_cannot_be_read_stops_the_start() raises:
    """(ported) Each refusal of the reader is a start-up error that names the
    flag and the file: a file others can read (naming the mode 0600), one that is
    not text, one that is not JSON, one of another version or of none (with the
    Rust spelling `Some(2)` and `None`), one whose hosts are not a list, one
    without hosts, and a directory where the file should be."""
    var dir = _dir("unremoved_refused")
    var path = dir + "/state.scaler.unremoved"
    var file = UnremovedFile(path)
    var named = "--state-file: " + path + " is not a valid scaler unremoved-hosts file: "

    _put(path, _bytes('{"version":1,"hosts":["js-a"]}'), 0o644)
    var readable = _load_refusal(file)
    assert_true(readable.find(path).or_else(-1) >= 0)
    assert_true(readable.find("0600").or_else(-1) >= 0)
    assert_true(readable.startswith("--state-file: "))

    var not_text = List[UInt8]()
    not_text.append(0xFF)
    not_text.append(0xFE)
    not_text.append(0)
    _put(path, not_text, 0o600)
    assert_equal(_load_refusal(file), named + "it is not text")

    _put(path, _bytes("not json"), 0o600)
    var damaged = _load_refusal(file)
    assert_true(damaged.startswith(named))
    assert_true(damaged.byte_length() > named.byte_length())

    _put(path, _bytes('{"version":2,"hosts":[]}'), 0o600)
    assert_equal(_load_refusal(file), named + "version Some(2), this reader reads 1")

    _put(path, _bytes('{"hosts":[]}'), 0o600)
    assert_equal(_load_refusal(file), named + "version None, this reader reads 1")

    _put(path, _bytes('{"version":1,"hosts":"js-a"}'), 0o600)
    var scalar = _load_refusal(file)
    assert_true(scalar.startswith(named))
    assert_true(scalar.find("hosts").or_else(-1) >= 0)

    _put(path, _bytes('{"version":1}'), 0o600)
    var absent = _load_refusal(file)
    assert_true(absent.startswith(named))
    assert_true(absent.find("hosts").or_else(-1) >= 0)

    remove(path)
    mkdir(path)
    assert_true(_load_refusal(file).byte_length() > 0)


def test_encode_sorts_and_drops_duplicates() raises:
    """(ported, encode and decode of scaler/unremoved.rs) The text lists the hosts
    in order, each once, with no space and a quote escaped as JSON does; decode
    reads such a text back as a sorted list without duplicates, and gives the
    reasons the reader prints."""
    assert_equal(encode(_hosts("js-b", "js-a", "js-b")), '{"version":1,"hosts":["js-a","js-b"]}')
    assert_equal(encode(List[String]()), '{"version":1,"hosts":[]}')
    assert_equal(encode(_hosts('a"b')), '{"version":1,"hosts":["a\\"b"]}')
    var read = decode('{"version":1,"hosts":["js-b","js-a","js-b"]}')
    assert_equal(len(read), 2)
    assert_equal(read[0], "js-a")
    assert_equal(read[1], "js-b")
    var round = decode(encode(_hosts('a"b', "js-é")))
    assert_equal(len(round), 2)
    assert_equal(round[0], 'a"b')
    assert_equal(round[1], "js-é")
    assert_equal(_decode_refusal('{"version":2,"hosts":[]}'), "version Some(2), this reader reads 1")
    assert_equal(_decode_refusal("[]"), "version None, this reader reads 1")
    assert_true(_decode_refusal("not json").byte_length() > 0)
    assert_equal(_decode_refusal('{"version":1,"hosts":[]}'), "")
    assert_equal(_decode_refusal('{"version":"1","hosts":[]}'), "version None, this reader reads 1")
    assert_equal(
        _decode_refusal('{"version":1,"hosts":"js-a"}'), "invalid type: `hosts` is not a list of text"
    )
    assert_equal(
        _decode_refusal('{"version":1,"hosts":["js-a",1]}'), "invalid type: `hosts` is not a list of text"
    )
    assert_equal(_decode_refusal('{"version":1}'), "missing field `hosts`")


def main() raises:
    test_version_one_is_the_golden_text()
    print("test_version_one_is_the_golden_text: PASS")
    test_the_hosts_are_written_whole_owner_only_and_read_back()
    print("test_the_hosts_are_written_whole_owner_only_and_read_back: PASS")
    test_a_missing_file_is_an_empty_list()
    print("test_a_missing_file_is_an_empty_list: PASS")
    test_a_save_that_cannot_be_made_is_an_error()
    print("test_a_save_that_cannot_be_made_is_an_error: PASS")
    test_a_file_that_cannot_be_read_stops_the_start()
    print("test_a_file_that_cannot_be_read_stops_the_start: PASS")
    test_encode_sorts_and_drops_duplicates()
    print("test_encode_sorts_and_drops_duplicates: PASS")
