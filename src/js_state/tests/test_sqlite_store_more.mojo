# =============================================================================
# test_sqlite_store_more.mojo: what the SQLite store promises beyond the
# conformance clauses, second half: the commit metrics, the syncs of a lone
# write and of a group that writes nothing, deletes and checks, the store's
# description, the files a crash leaves, and the expiry boundary.
#
# The ported tests of crates/js-state/tests/sqlite_store.rs
# (`commit_latency_is_measured`, `a_lone_write_is_its_own_group`,
# `a_group_that_writes_nothing_syncs_nothing`,
# `deletes_and_checks_follow_their_preconditions`, `a_store_describes_itself`,
# `the_files_a_crash_leaves_hold_every_acknowledged_write`,
# `a_key_expires_at_exactly_its_ttl`). The first half is test_sqlite_store.mojo.
#
# Differences from the Rust tests:
# - `commit_latency_is_measured` is ported as `commit_metrics_count_groups`: it
#   asserts the group count and the largest group only. Latency and over-limit
#   figures depend on the machine, and a test asserts no timing.
# - The two files of the crash test are copied by bytes with `Path`.
# - Every test makes its own directory with `mkdtemp()`.
# - The restore tests of sqlite_store.rs belong to the tests of restore, not here.
# =============================================================================

from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_state import Cond, Revision, Txn
from js_state.sqlite import Options, SqliteStore

comptime _Db = SqliteStore[ManualClock]
comptime _SEC = UInt64(1_000_000_000)


def _dir() raises -> String:
    """A fresh directory of this test."""
    return mkdtemp()


def _file(dir: String) -> String:
    """The state file in `dir`."""
    return dir + "/state.db"


def _open(dir: String, clock: ManualClock, options: Options) raises -> _Db:
    """Opens the state file of `dir` on a copy of `clock`."""
    return _Db.open(_file(dir), clock.copy(), options)


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _put(store: _Db, key: String, value: String) raises:
    """An unconditional put that must commit."""
    var outcome = store.txn(Txn().put(key, value, Cond.any()))
    assert_true(outcome.is_ok(), "an unconditional put commits: " + String(outcome))


def _has(store: _Db, key: String) raises -> Bool:
    """Whether `key` holds a live row."""
    var row = store.get(key)
    if row:
        return True
    return False


def _digits2(n: Int) -> String:
    """`n` (0..99) as two digits."""
    if n < 10:
        return "0" + String(n)
    return String(n)


def test_commit_metrics_count_groups() raises:
    """Nothing is counted before the first write; two lone writes are two groups
    of one transaction each."""
    var dir = _dir()
    var clock = ManualClock()
    var store = _open(dir, clock, Options.default())
    assert_equal(
        store.commit_metrics().groups,
        UInt64(0),
        "nothing is counted before the first write",
    )
    _put(store, "a", "1")
    _put(store, "b", "2")
    var metrics = store.commit_metrics()
    assert_equal(metrics.groups, UInt64(2), "two lone writes are two groups")
    assert_equal(metrics.largest_group, UInt64(1), "each group holds one write")


def test_a_lone_write_is_its_own_group() raises:
    """Five sequential writes are five transactions and five syncs."""
    var dir = _dir()
    var clock = ManualClock()
    var store = _open(dir, clock, Options.default())
    var before = store.commit_stats()
    for n in range(5):
        _put(store, "k" + String(n), "v")
    var stats = store.commit_stats()
    assert_equal(stats.txns - before.txns, UInt64(5), "five transactions")
    assert_equal(
        stats.syncs - before.syncs,
        UInt64(5),
        "a sequential caller gets a commit per write",
    )


def test_a_group_that_writes_nothing_syncs_nothing() raises:
    """A put refused by its condition and an empty batch move neither the
    transaction count nor the sync count."""
    var dir = _dir()
    var clock = ManualClock()
    var store = _open(dir, clock, Options.default())
    _put(store, "k", "v")
    var before = store.commit_stats()
    var refused = store.txn(Txn().put("k", "other", Cond.absent()))
    assert_true(refused.is_err(), "k exists, so Absent fails")
    assert_equal(refused.conflict().index, 0, "the first operation failed")
    assert_equal(refused.conflict().key, "k", "the key of the failed operation")
    var empty = store.apply_batch(List[Txn]())
    assert_equal(len(empty), 0, "an empty batch has no outcomes")
    var after = store.commit_stats()
    assert_equal(after.syncs, before.syncs, "a rolled-back group is not a sync")
    assert_equal(after.txns, before.txns, "no transaction was committed")


def test_deletes_and_checks_follow_their_preconditions() raises:
    """Deleting a missing key commits at the head and writes no feed row; a check
    holds or refuses its transaction; a delete at the current version removes the
    key and the feed ends with a delete event."""
    var dir = _dir()
    var clock = ManualClock()
    var store = _open(dir, clock, Options.default())
    _put(store, "k", "v")
    var version = store.get("k").value().version

    var absent = store.txn(Txn().delete("missing", Cond.any()))
    assert_true(absent.is_ok(), "deleting nothing commits")
    assert_true(
        absent.commit().revision == Revision(UInt64(1)),
        "it wrote no row, so it reports the head",
    )
    assert_equal(
        len(store.changes(Revision.ZERO, 10).rows),
        1,
        "the delete of nothing wrote no feed row",
    )

    var held = store.txn(
        Txn().check("k", Cond.version(version)).put("held", "1", Cond.absent())
    )
    assert_true(held.is_ok(), "the check holds: " + String(held))
    var refused = store.txn(
        Txn().check("k", Cond.absent()).put("never", "1", Cond.any())
    )
    assert_true(refused.is_err(), "k exists, so the check fails")
    assert_equal(refused.conflict().index, 0, "the check is operation 0")
    assert_equal(refused.conflict().key, "k", "the key of the failed check")
    assert_false(_has(store, "never"), "a failed check writes nothing")

    var deleted = store.txn(Txn().delete("k", Cond.version(version)))
    assert_true(deleted.is_ok(), "the version is current: " + String(deleted))
    assert_false(_has(store, "k"), "the key is gone")
    var feed = store.changes(Revision.ZERO, 10).rows.copy()
    assert_true(len(feed) > 0, "the feed has rows")
    var last = feed[len(feed) - 1].copy()
    assert_true(last.event.is_delete(), "the last feed row is a delete")
    assert_equal(last.key, "k", "the delete is of k")


def test_a_store_describes_itself() raises:
    """The description of a store names the type and the file."""
    var dir = _dir()
    var clock = ManualClock()
    var store = _open(dir, clock, Options.default())
    var text = String(store)
    assert_true("SqliteStore" in text, "got " + text)
    assert_true("state.db" in text, "got " + text)


def test_the_files_a_crash_leaves_hold_every_acknowledged_write() raises:
    """The state file and its journal, copied by bytes while the store is open,
    open as a store holding every acknowledged write and the same feed."""
    var dir = _dir()
    var clock = ManualClock()
    var store = _open(dir, clock, Options.default())
    for n in range(20):
        _put(store, "k" + _digits2(n), "v" + String(n))
    var head = store.changes(Revision.ZERO, 100).cursor

    var after_crash = _dir()
    var names = List[String]()
    names.append("state.db")
    names.append("state.db-wal")
    for name in names:
        var bytes = Path(dir + "/" + name).read_bytes()
        Path(after_crash + "/" + name).write_bytes(Span(bytes))
    var copy = _open(after_crash, ManualClock(), Options.default())
    for n in range(20):
        var found = copy.get("k" + _digits2(n))
        assert_true(Bool(found), "k" + _digits2(n) + " was kept")
        assert_true(
            found.value().value == _bytes("v" + String(n)),
            "the value of k" + _digits2(n),
        )
    assert_true(
        copy.changes(Revision.ZERO, 100).cursor == head,
        "the feed is the one that was acknowledged",
    )
    _ = store^


def test_a_key_expires_at_exactly_its_ttl() raises:
    """A key lives one nanosecond before its ttl and is gone at the ttl, in a
    read, a scan and the reaper, which records an expire event."""
    var dir = _dir()
    var clock = ManualClock()
    var store = _open(dir, clock, Options.default())
    var ttl = UInt64(10) * _SEC
    var outcome = store.txn(Txn().put_ttl("lease", "x", ttl, Cond.any()))
    assert_true(outcome.is_ok(), "the ttl put commits: " + String(outcome))

    clock.advance_ns(ttl - UInt64(1))
    assert_true(_has(store, "lease"), "one nanosecond before the ttl it lives")
    assert_equal(len(store.scan_prefix("lea")), 1, "the scan shows it")
    assert_equal(store.reap_expired(), 0, "nothing is due yet")

    clock.advance_ns(UInt64(1))
    assert_false(_has(store, "lease"), "at the ttl it is gone")
    assert_equal(len(store.scan_prefix("lea")), 0, "the scan hides it")
    assert_equal(store.reap_expired(), 1, "the reaper removes it")
    var feed = store.changes(Revision.ZERO, 10).rows.copy()
    assert_true(len(feed) > 0, "the feed has rows")
    assert_true(
        feed[len(feed) - 1].event.is_expire(), "the expiry is in the feed"
    )


def main() raises:
    test_commit_metrics_count_groups()
    test_a_lone_write_is_its_own_group()
    test_a_group_that_writes_nothing_syncs_nothing()
    test_deletes_and_checks_follow_their_preconditions()
    test_a_store_describes_itself()
    test_the_files_a_crash_leaves_hold_every_acknowledged_write()
    test_a_key_expires_at_exactly_its_ttl()
    print("test_sqlite_store_more: PASS")
