# =============================================================================
# test_kept.mojo: where the scaler's records and the hosts the registry refused
# to remove are kept: the two files beside the state file, or two keys of the
# state store.
#
# The port of the unit tests of crates/js-lease-server/src/scaler/kept.rs (over
# the in-memory store wrapped in `Interfere`, which fails the next commit or the
# n-th read) and of `import` for the first start over a store. Every refusal is
# compared by its whole text, in the order the Rust `read` makes them.
#
# Catches: a save that writes another format than the files' (whose goldens
# describe the records), a read that takes an empty store for a damaged one, a
# save that swallows a failed commit (the shell would call the provider for a
# record that is not in the store), a damaged or missing key read as an empty
# memory (which would launch again for machines in flight), a first start over a
# store that imports a file nobody checked, and an import that keeps an empty list
# of hosts as a key.
# =============================================================================

from std.memory import ArcPointer
from std.os import mkdir
from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from runtime_paths import test_tmpdir

from js_jobs_suite.interfere import INJECTED, Interfere
from js_scaler import Phase, Records, encode_records
from js_scaler.fixtures import record
from js_scaler_shell.kept import RECORDS, ScalerKeeper, UNREMOVED, commit_put, import_pair, read
from js_scaler_shell.records_file import RecordsFile
from js_scaler_shell.unremoved import UnremovedFile
from js_state import Cond, Fake, Flaw, Store, Txn


def _store() -> ArcPointer[Interfere[Fake]]:
    return ArcPointer[Interfere[Fake]](
        Interfere[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    )


def _dir(name: String) raises -> String:
    var path = test_tmpdir() + "/" + name
    mkdir(path)
    return path^


def _hosts() -> List[String]:
    var out = List[String]()
    out.append("js-a")
    out.append("js-b")
    return out^


def _sample() raises -> Records:
    var records = Records()
    var one = record(Phase.Booting, 60, 0)
    one.name = String("js-one")
    records.instances.append(one^)
    return records^


def _text(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _left(store: ArcPointer[Interfere[Fake]], key: String, value: List[UInt8]) raises:
    """Puts `value` at `key` of `store`, as a value another build could have
    left."""
    var made = store[].txn(Txn().put(key, value.copy(), Cond.any()))
    assert_true(made.is_ok())


def _stored(store: ArcPointer[Interfere[Fake]], key: String) raises -> Optional[String]:
    var row = store[].get(key)
    if not row:
        return Optional[String]()
    return Optional[String](_text(row.value().value))


def _refusal(store: ArcPointer[Interfere[Fake]], existing: Bool) -> String:
    """The text `read` raises for `store`, empty when it reads."""
    try:
        _ = read(store[], existing)
    except e:
        return String(e)
    return String()


def _missing() -> String:
    return (
        "acquires/scaler/records is missing from the store, and a pool with"
        ' launch = "live" does not start without its scaler records: it would'
        " launch again for machines that may already exist and forget the"
        " day's spend. If this is the first start of the pool, start once with"
        ' --boot initialise (boot = "initialise" in the file)'
    )


def test_the_records_and_the_hosts_round_trip_through_their_keys() raises:
    """(ported) The records and the hosts are each put whole at their key, in
    their own format (the records file's text and the unremoved file's), in one
    transaction each, and read back as written; with no key a store reads as no
    records and no hosts."""
    var store = _store()
    var empty = read(store[], False)
    assert_true(empty.records == Records())
    assert_equal(len(empty.unremoved), 0)
    var kept = ScalerKeeper[Interfere[Fake]].in_store(store.copy())
    var records = _sample()
    kept.save(records)
    kept.save_unremoved(_hosts())
    assert_equal(store[].commit_stats().txns, 2)
    assert_equal(RECORDS, "acquires/scaler/records")
    assert_equal(UNREMOVED, "acquires/scaler/unremoved")
    assert_equal(_stored(store, RECORDS).value(), encode_records(records))
    assert_equal(_stored(store, UNREMOVED).value(), '{"version":1,"hosts":["js-a","js-b"]}')
    var again = read(store[], True)
    assert_true(again.records == records)
    assert_equal(len(again.unremoved), 2)
    assert_equal(again.unremoved[0], "js-a")
    assert_equal(again.unremoved[1], "js-b")


def test_a_commit_that_fails_is_a_failed_save() raises:
    """(ported) A commit that fails is the save's error, with the store's reason,
    for the records and for the hosts, and leaves what the keys held (nothing
    here)."""
    var store = _store()
    var kept = ScalerKeeper[Interfere[Fake]].in_store(store.copy())
    store[].fail_next()
    var failed = String()
    try:
        kept.save(Records())
    except e:
        failed = e.text.copy()
    assert_true(failed.find(INJECTED).or_else(-1) >= 0)
    store[].fail_next()
    failed = String()
    try:
        kept.save_unremoved(_hosts())
    except e:
        failed = e.text.copy()
    assert_true(failed.find(INJECTED).or_else(-1) >= 0)
    assert_false(Bool(_stored(store, RECORDS)))
    assert_false(Bool(_stored(store, UNREMOVED)))


def test_a_store_that_cannot_be_read_as_written_is_refused() raises:
    """(ported) Each refusal of the read at start, by its whole text or its whole
    beginning: no records key for a live pool that is not at its first start, a
    value that is not text, records that are not records, hosts that are not a
    list, and a read that fails (the hosts key's read first, then the records
    key's, with the store's reason)."""
    var store = _store()
    var refused = _refusal(store, True)
    assert_equal(refused, _missing())
    assert_true(refused.startswith("acquires/scaler/records is missing from the store"))
    assert_true(refused.find("--boot initialise").or_else(-1) >= 0)
    assert_equal(_refusal(store, False), "")

    var odd = List[UInt8]()
    odd.append(0xFF)
    _left(store, RECORDS, odd)
    assert_equal(_refusal(store, False), "acquires/scaler/records is not text")
    _left(store, RECORDS, _bytes("{}"))
    assert_true(
        _refusal(store, False).startswith(
            "acquires/scaler/records does not hold valid scaler records: "
        )
    )

    _left(store, RECORDS, _bytes(encode_records(Records())))
    _left(store, UNREMOVED, _bytes('{"version":2,"hosts":[]}'))
    assert_equal(
        _refusal(store, False),
        "acquires/scaler/unremoved does not hold a valid list of hosts: version Some(2), this reader reads 1",
    )

    _left(store, UNREMOVED, _bytes('{"version":1,"hosts":[]}'))
    store[].fail_read_after(1)
    var second = _refusal(store, False)
    assert_true(second.startswith("acquires/scaler/unremoved could not be read: "))
    assert_true(second.find(INJECTED).or_else(-1) >= 0)
    store[].fail_read_after(0)
    var first = _refusal(store, False)
    assert_true(first.startswith("acquires/scaler/records could not be read: "))
    assert_true(first.find(INJECTED).or_else(-1) >= 0)


def test_the_files_keeper_writes_its_two_files() raises:
    """(ported) A keeper over files writes the records file and the unremoved
    file, each whole, and no key of any store."""
    var dir = _dir("kept_files")
    var records_path = dir + "/state.scaler"
    var unremoved_path = dir + "/state.scaler.unremoved"
    var kept = ScalerKeeper[Interfere[Fake]].files(
        RecordsFile(records_path), UnremovedFile(unremoved_path)
    )
    kept.save(_sample())
    kept.save_unremoved(_hosts())
    assert_equal(String(unsafe_from_utf8=Span(Path(records_path).read_bytes())), encode_records(_sample()))
    assert_equal(
        String(unsafe_from_utf8=Span(Path(unremoved_path).read_bytes())),
        '{"version":1,"hosts":["js-a","js-b"]}',
    )


def test_import_pair_returns_each_key_only_when_it_has_content() raises:
    """(ported) The keys the first start over a store imports from the two files:
    the records file's text as written (read and checked), when there is a file,
    and the hosts of the unremoved file, when it lists any; none for no file, and
    a live pool not at its first start is refused when there is no records file,
    before anything is imported."""
    var dir = _dir("kept_import")
    var records = RecordsFile(dir + "/state.scaler")
    var unremoved = UnremovedFile(dir + "/state.scaler.unremoved")
    assert_equal(len(import_pair(records, unremoved, False)), 0)

    unremoved.save(_hosts())
    var only_hosts = import_pair(records, unremoved, False)
    assert_equal(len(only_hosts), 1)
    assert_equal(only_hosts[0][0], UNREMOVED)
    assert_equal(_text(only_hosts[0][1]), '{"version":1,"hosts":["js-a","js-b"]}')

    records.save(_sample())
    var both = import_pair(records, unremoved, True)
    assert_equal(len(both), 2)
    assert_equal(both[0][0], RECORDS)
    assert_equal(_text(both[0][1]), encode_records(_sample()))
    assert_equal(both[1][0], UNREMOVED)

    unremoved.save(List[String]())
    var only_records = import_pair(records, unremoved, False)
    assert_equal(len(only_records), 1)
    assert_equal(only_records[0][0], RECORDS)

    var absent = RecordsFile(dir + "/absent.scaler")
    var refused = String()
    try:
        _ = import_pair(absent, unremoved, True)
    except e:
        refused = String(e)
    assert_true(refused.startswith("--state-file: " + dir + "/absent.scaler is missing, and a pool with launch = "))


def test_commit_put_puts_one_key_whole_whatever_the_row_holds() raises:
    """(new, `host_keys::commit` for one put) The put has no condition: a key
    that holds a value is overwritten whole, in one transaction, and a commit that
    fails is an error with the store's reason."""
    var store = _store()
    commit_put(store[], "acquires/scaler/x", "first")
    commit_put(store[], "acquires/scaler/x", "second")
    assert_equal(_stored(store, "acquires/scaler/x").value(), "second")
    assert_equal(store[].commit_stats().txns, 2)
    store[].fail_next()
    var failed = String()
    try:
        commit_put(store[], "acquires/scaler/x", "third")
    except e:
        failed = e.text.copy()
    assert_true(failed.find(INJECTED).or_else(-1) >= 0)
    assert_equal(_stored(store, "acquires/scaler/x").value(), "second")


def main() raises:
    test_the_records_and_the_hosts_round_trip_through_their_keys()
    print("test_the_records_and_the_hosts_round_trip_through_their_keys: PASS")
    test_a_commit_that_fails_is_a_failed_save()
    print("test_a_commit_that_fails_is_a_failed_save: PASS")
    test_a_store_that_cannot_be_read_as_written_is_refused()
    print("test_a_store_that_cannot_be_read_as_written_is_refused: PASS")
    test_the_files_keeper_writes_its_two_files()
    print("test_the_files_keeper_writes_its_two_files: PASS")
    test_import_pair_returns_each_key_only_when_it_has_content()
    print("test_import_pair_returns_each_key_only_when_it_has_content: PASS")
    test_commit_put_puts_one_key_whole_whatever_the_row_holds()
    print("test_commit_put_puts_one_key_whole_whatever_the_row_holds: PASS")
