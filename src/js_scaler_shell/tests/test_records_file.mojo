# =============================================================================
# test_records_file.mojo: the scaler's records file: written whole, owner-only,
# renamed into place, and read back; and what a reader refuses.
#
# The port of crates/js-lease-server/tests/scaler/records_file.rs and of the
# texts of crates/js-lease-server/src/scaler/store.rs: `load`, `load_existing`
# (a live pool that is not at its first start does not take a missing file for
# one) and `import_text` (the file's text, read and checked, for the first start
# over a store).
#
# The records' own format is held by crates/js-scaler's goldens in the tests of
# the package js_scaler; here the text is what `encode_records` writes. A refusal
# of the reader reads `--state-file: <path> is not a valid scaler records file:
# <why>`, with the reason of `decode_records` (`records: ...`) as it is.
#
# Catches: a file others can read (it names the machines the scaler pays for), a
# write in place (a crash would leave half of it), a reader that takes the
# temporary file, and a start with no records after a file that cannot be read,
# which would launch again for machines that already exist.
# =============================================================================

from std.os import listdir, mkdir, remove
from std.os.path import exists
from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat
from libc.path_calls import lstat
from runtime_paths import test_tmpdir

from js_scaler import Phase, Records, encode_records
from js_scaler.fixtures import record
from js_scaler_shell.records_file import RecordsFile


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


def _sample() raises -> Records:
    var records = Records()
    var one = record(Phase.Booting, 60, 0)
    one.name = String("js-one")
    var two = record(Phase.Releasing, 90, 1000)
    two.name = String("js-two")
    records.instances.append(one^)
    records.instances.append(two^)
    return records^


def _refusal(file: RecordsFile) -> String:
    """The text of the error `load` raises, empty when it reads."""
    try:
        _ = file.load()
    except e:
        return String(e)
    return String()


def _missing(path: String) -> String:
    return (
        "--state-file: "
        + path
        + ' is missing, and a pool with launch = "live" does not start without'
        " its scaler records: it would launch again for machines that may"
        " already exist and forget the day's spend. Restore the file; if this"
        " is the first start of the pool, start once with --boot initialise"
        ' (boot = "initialise" in the file)'
    )


def test_the_records_are_written_whole_owner_only_and_read_back() raises:
    """(ported) What is written is the whole text of the records, in a file only
    its owner can use, with no temporary file left beside it; reading it back
    gives the same records; a half-made temporary file with a mode anyone can
    read is never read in place of the file, and a second save replaces the file
    whole and renames the temporary file away."""
    var dir = _dir("records_posture")
    var path = dir + "/state.scaler"
    var file = RecordsFile(path)
    assert_true(file.load() == Records())

    file.save(_sample())
    assert_equal(_text(path), encode_records(_sample()))
    assert_equal(_mode(path), 0o600)
    var beside = listdir(dir)
    assert_equal(len(beside), 1)
    assert_equal(beside[0], "state.scaler")
    assert_true(file.load() == _sample())

    var stale = path + ".tmp"
    _put(stale, _bytes("{ half of a file"), 0o644)
    assert_true(file.load() == _sample())

    var changed = Records()
    var gone = record(Phase.Gone, 60, 0)
    gone.name = String("js-one")
    changed.instances.append(gone^)
    file.save(changed)
    assert_true(file.load() == changed)
    assert_equal(_mode(path), 0o600)
    assert_false(exists(stale))


def test_a_save_that_cannot_be_made_is_an_error() raises:
    """(ported) A save into a directory that is not there fails and says so, so
    the shell does not run the call the records describe."""
    var dir = _dir("records_missing_dir")
    var file = RecordsFile(dir + "/absent/state.scaler")
    var failed = False
    try:
        file.save(_sample())
    except:
        failed = True
    assert_true(failed)
    assert_equal(len(listdir(dir)), 0)


def test_a_file_that_cannot_be_read_as_records_stops_the_start() raises:
    """(ported) Each refusal of the reader names the flag and the file: a file
    others can read (naming the mode 0600), one that is not text, one that is not
    records, one of another version, and a directory where the file should be."""
    var dir = _dir("records_refused")
    var path = dir + "/state.scaler"
    var file = RecordsFile(path)
    var named = "--state-file: " + path + " is not a valid scaler records file: "

    _put(path, _bytes(encode_records(_sample())), 0o644)
    var readable = _refusal(file)
    assert_true(readable.startswith("--state-file: "))
    assert_true(readable.find(path).or_else(-1) >= 0)
    assert_true(readable.find("0600").or_else(-1) >= 0)

    var not_text = List[UInt8]()
    not_text.append(0xFF)
    not_text.append(0xFE)
    not_text.append(0)
    _put(path, not_text, 0o600)
    assert_equal(_refusal(file), named + "it is not text")

    _put(path, _bytes("not json"), 0o600)
    var damaged = _refusal(file)
    assert_true(damaged.startswith(named + "records:"))

    _put(path, _bytes('{"version": 99, "instances": [], "cooldowns": {}}'), 0o600)
    var versioned = _refusal(file)
    assert_true(versioned.startswith(named + "records:"))
    assert_true(versioned.find("version").or_else(-1) >= 0)

    remove(path)
    mkdir(path)
    assert_true(_refusal(file).byte_length() > 0)


def test_load_of_a_missing_file_is_empty_records() raises:
    """(ported, the first start of a pool) No file is the default records, not a
    refusal."""
    var dir = _dir("records_load_missing")
    assert_true(RecordsFile(dir + "/state.scaler").load() == Records())


def test_load_existing_of_a_missing_file_names_boot_initialise() raises:
    """(ported) A live pool that is not at its first start does not take a
    missing file for one: the refusal names the flag, the file and the remedy,
    word for word; a file that is there reads as `load` reads it."""
    var dir = _dir("records_existing")
    var path = dir + "/state.scaler"
    var file = RecordsFile(path)
    var refused = String()
    try:
        _ = file.load_existing()
    except e:
        refused = String(e)
    assert_equal(refused, _missing(path))
    file.save(_sample())
    assert_true(file.load_existing() == _sample())


def test_import_text_returns_the_text_as_written_and_refuses_a_missing_file_when_existing() raises:
    """(ported) The text for the first start over a store is the file's text as
    written, none when there is no file unless the pool is not at its first start
    (then the same refusal as `load_existing`), and a file that cannot be read as
    records is refused as `load` refuses it."""
    var dir = _dir("records_import")
    var path = dir + "/state.scaler"
    var file = RecordsFile(path)
    assert_false(Bool(file.import_text(False)))
    var refused = String()
    try:
        _ = file.import_text(True)
    except e:
        refused = String(e)
    assert_equal(refused, _missing(path))

    file.save(_sample())
    var kept = file.import_text(False)
    assert_true(Bool(kept))
    assert_equal(kept.value(), encode_records(_sample()))
    assert_equal(file.import_text(True).value(), encode_records(_sample()))

    _put(path, _bytes("not json"), 0o600)
    var damaged = String()
    try:
        _ = file.import_text(False)
    except e:
        damaged = String(e)
    assert_true(damaged.startswith("--state-file: " + path + " is not a valid scaler records file: records:"))


def main() raises:
    test_the_records_are_written_whole_owner_only_and_read_back()
    print("test_the_records_are_written_whole_owner_only_and_read_back: PASS")
    test_a_save_that_cannot_be_made_is_an_error()
    print("test_a_save_that_cannot_be_made_is_an_error: PASS")
    test_a_file_that_cannot_be_read_as_records_stops_the_start()
    print("test_a_file_that_cannot_be_read_as_records_stops_the_start: PASS")
    test_load_of_a_missing_file_is_empty_records()
    print("test_load_of_a_missing_file_is_empty_records: PASS")
    test_load_existing_of_a_missing_file_names_boot_initialise()
    print("test_load_existing_of_a_missing_file_names_boot_initialise: PASS")
    test_import_text_returns_the_text_as_written_and_refuses_a_missing_file_when_existing()
    print("test_import_text_returns_the_text_as_written_and_refuses_a_missing_file_when_existing: PASS")
