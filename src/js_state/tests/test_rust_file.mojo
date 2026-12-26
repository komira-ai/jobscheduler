# =============================================================================
# test_rust_file.mojo: a SQLite file the Rust store wrote opens here, holds what
# the Rust side put in it, and the store goes on from it.
#
# The file is `golden/state_db.hex` (the hex of `crates/js-state/tests/golden/
# state_db.hex`, which this package's BUCK file names in `test_data`, so it is
# in the test's current directory). The Rust test `the_golden_is_the_file_the_
# store_writes` (crates/js-state/tests/mojo_fixture/mod.rs) keeps it equal to what
# the Rust store writes, and the Rust test `the_golden_opens_and_holds_the_
# fixture` asserts the same content as the first test here.
#
# What the file holds: the Rust writer made it with a clock at 1000 s and put
# `a/1` = "one" (revision 1), `a/2` = "" (2), `a/3` = the bytes 0x00 to 0x0f (3),
# `t/live` = "stays" with a time to live of 3600 s (4, expires at 4600 s) and
# `t/gone` = "goes" with one of 1 s (5, expires at 1001 s); took the counter
# `jobs` three times (no revision); deleted `a/1` (6); moved the clock to 1002 s
# and reaped (revision 7, the expiry of `t/gone`); and trimmed the feed before
# revision 1 (feed row 1 removed). So it holds head 7, epoch 1, the keys `a/2`
# (version 2), `a/3` (3) and `t/live` (4), the counter `jobs` = 3, and the feed
# rows 2 to 7 (floor 1). A store opened on it at 1002 s has epoch 2.
#
# Differences from the Rust tests: the Rust test also writes the fixture again
# and compares it with the golden; that is the Rust side's job alone. The
# directory a test makes is removed when it ends; one that fails leaves it.
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import isdir, islink
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_state import Change, Cond, Revision, StoreError, Txn
from js_state.sqlite import Options, SqliteStore

# The clock reading of the fixture's last write and of every open here, in
# nanoseconds (1002 s).
comptime _LAST_NS = UInt64(1_002_000_000_000)

# The expiry of `t/live` (4600 s), in nanoseconds.
comptime _LIVE_EXPIRES_NS = UInt64(4_600_000_000_000)

# Where the BUCK file puts the golden, from the test's current directory.
comptime _GOLDEN = "golden/state_db.hex"


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _sixteen() -> List[UInt8]:
    """The sixteen bytes 0x00 to 0x0f (the length SQLite's driver reads as a
    UUID)."""
    var out = List[UInt8]()
    for i in range(16):
        out.append(UInt8(i))
    return out^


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


def _decode(text: String) raises -> List[UInt8]:
    """The bytes of a hex text, upper or lower case, whitespace and newlines
    ignored."""
    var out = List[UInt8]()
    var raw = text.as_bytes()
    var high = -1
    for i in range(len(raw)):
        var byte = Int(raw[i])
        if byte == 32 or byte == 9 or byte == 10 or byte == 13:
            continue
        var digit = -1
        if byte >= 48 and byte <= 57:
            digit = byte - 48
        elif byte >= 97 and byte <= 102:
            digit = byte - 87
        elif byte >= 65 and byte <= 70:
            digit = byte - 55
        else:
            raise Error("byte " + String(i) + " of the hex is not a hex digit")
        if high < 0:
            high = digit
        else:
            out.append(UInt8(high * 16 + digit))
            high = -1
    if high >= 0:
        raise Error("the hex has an odd number of digits")
    return out^


def _golden() raises -> List[UInt8]:
    """The bytes of the golden file."""
    var bytes = _decode(Path(_GOLDEN).read_text())
    if len(bytes) == 0:
        raise Error(
            _GOLDEN
            + " is empty: fill it with the hex the Rust test"
            " `the_golden_is_the_file_the_store_writes` prints when it fails"
        )
    return bytes^


def _open_golden(dir: String) raises -> SqliteStore[ManualClock]:
    """A store on a copy of the golden in `dir`, on a clock at the fixture's
    last reading."""
    var golden = _golden()
    Path(dir + "/state.db").write_bytes(Span(golden))
    return _open(dir + "/state.db", ManualClock(_LAST_NS))


def _open(path: String, clock: ManualClock) raises -> SqliteStore[ManualClock]:
    """A store on `path` with default options."""
    return SqliteStore[ManualClock].open(path, clock.copy(), Options.default())


def _one(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _two(a: String, b: String) -> List[String]:
    var out = _one(a)
    out.append(b)
    return out^


def _three(a: String, b: String, c: String) -> List[String]:
    var out = _two(a, b)
    out.append(c)
    return out^


def _expect_row(
    store: SqliteStore[ManualClock],
    key: String,
    value: List[UInt8],
    version: UInt64,
    expires_ns: Optional[UInt64],
) raises:
    """`key` is live with `value`, `version` and the expiry `expires_ns`."""
    var row = store.get(key)
    assert_true(Bool(row), key + " is live")
    var got = row.value().copy()
    assert_true(got.value == value, key + ": the value")
    assert_equal(got.version.n, version, key + ": the version")
    if expires_ns:
        assert_true(Bool(got.expires_at), key + ": has an expiry")
        assert_equal(
            got.expires_at.value().ns, expires_ns.value(), key + ": the expiry"
        )
    else:
        assert_false(Bool(got.expires_at), key + ": has no expiry")


def _expect_keys(
    store: SqliteStore[ManualClock], prefix: String, want: List[String]
) raises:
    """The live keys under `prefix`, in order, are `want`."""
    var rows = store.scan_prefix(prefix)
    var what = "the keys under " + prefix + " are " + String(len(want))
    assert_equal(len(rows), len(want), what)
    for i in range(len(want)):
        assert_equal(rows[i].key, want[i], what)


def _expect_change(
    row: Change,
    revision: UInt64,
    key: String,
    kind: String,
    value: List[UInt8],
) raises:
    """A feed row at `revision` for `key`, of kind "put" (with `value`),
    "delete" or "expire"."""
    var what = "feed row " + String(revision)
    assert_equal(row.revision.n, revision, what + ": the revision")
    assert_equal(row.key, key, what + ": the key")
    if kind == "put":
        assert_true(row.event.is_put(), what + ": a put")
        assert_true(row.event.value() == value, what + ": the value")
    elif kind == "delete":
        assert_true(row.event.is_delete(), what + ": a delete")
    else:
        assert_true(row.event.is_expire(), what + ": an expiry")


def _changes_refusal(
    store: SqliteStore[ManualClock], after: Revision
) -> Optional[StoreError]:
    """Why the feed read after `after` is refused, or `None`."""
    try:
        _ = store.changes(after, 100)
    except e:
        return Optional[StoreError](e.copy())
    return None


def test_the_golden_opens_and_holds_the_fixture() raises:
    """The file the Rust store wrote opens at epoch 2 (the file's 1 and one),
    and holds: `a/1` deleted and `t/gone` reaped; `a/2` empty at version 2 with
    no expiry; `a/3` of sixteen bytes at version 3; `t/live` at version 4
    expiring at 4600 s; the keys under `a/`, under `t/` and all of them in
    order; the feed after revision 1 as six rows (puts of `a/2`, `a/3`,
    `t/live`, `t/gone`, the delete of `a/1`, the expiry of `t/gone`) ending at
    cursor 7; and a feed read after revision 0 refused as trimmed through
    revision 1. Catches a store that reads the Rust layout wrongly: a 16-byte
    value read back as text, an empty value as a missing one, an expiry in
    other units, or a floor that is not derived from the feed."""
    var dir = mkdtemp()
    var store = _open_golden(dir)
    assert_equal(store.epoch(), UInt64(2), "the fixture's epoch 1, bumped")
    assert_false(Bool(store.get("a/1")), "a/1 was deleted")
    _expect_row(store, "a/2", List[UInt8](), 2, Optional[UInt64]())
    _expect_row(store, "a/3", _sixteen(), 3, Optional[UInt64]())
    _expect_row(
        store, "t/live", _bytes("stays"), 4, Optional[UInt64](_LIVE_EXPIRES_NS)
    )
    assert_false(Bool(store.get("t/gone")), "t/gone expired and was reaped")

    _expect_keys(store, "a/", _two("a/2", "a/3"))
    _expect_keys(store, "t/", _one("t/live"))
    _expect_keys(store, "", _three("a/2", "a/3", "t/live"))

    var page = store.changes(Revision(1), 100)
    assert_equal(len(page.rows), 6, "the feed rows 2 to 7")
    assert_equal(page.cursor.n, UInt64(7), "the cursor is the head")
    _expect_change(page.rows[0], 2, "a/2", "put", List[UInt8]())
    _expect_change(page.rows[1], 3, "a/3", "put", _sixteen())
    _expect_change(page.rows[2], 4, "t/live", "put", _bytes("stays"))
    _expect_change(page.rows[3], 5, "t/gone", "put", _bytes("goes"))
    _expect_change(page.rows[4], 6, "a/1", "delete", List[UInt8]())
    _expect_change(page.rows[5], 7, "t/gone", "expire", List[UInt8]())

    var stale = _changes_refusal(store, Revision(0))
    assert_true(Bool(stale), "a read after revision 0 is refused")
    assert_true(stale.value().is_stale_cursor(), "got " + String(stale.value()))
    assert_equal(stale.value().after.n, UInt64(0), "the cursor asked after 0")
    assert_equal(stale.value().floor.n, UInt64(1), "the feed is trimmed through 1")
    assert_equal(
        String(stale.value()),
        "the change feed was trimmed through revision 1: a read after 0 would"
        " miss rows",
        "the text of the refusal",
    )
    _ = store^
    _remove_tree(dir)


def test_counters_and_revisions_continue_from_the_fixture() raises:
    """On the opened fixture the counter `jobs` continues at 4 and takes no
    revision (the commit names revision 7, the head); a put takes revision 8,
    reads back at version 8 and is the only feed row after 7; and reopening the
    file the Mojo store wrote opens at epoch 3, still holds `a/4` at version 8,
    and the counter goes on at 5. Catches a store that restarts the counter or
    the revisions, or that cannot open a file it wrote over the Rust one."""
    var dir = mkdtemp()
    var store = _open_golden(dir)
    var counted = store.txn(Txn().next("jobs"))
    assert_true(counted.is_ok(), "the counter commits")
    var first = counted.commit()
    assert_equal(len(first.counters), 1, "one counter value")
    assert_equal(first.counters[0], UInt64(4), "the counter continues after 3")
    assert_equal(first.revision.n, UInt64(7), "a counter takes no revision")

    var written = store.txn(Txn().put("a/4", _bytes("four"), Cond.absent()))
    assert_true(written.is_ok(), "the put commits")
    assert_equal(written.commit().revision.n, UInt64(8), "the next revision")
    _expect_row(store, "a/4", _bytes("four"), 8, Optional[UInt64]())
    var page = store.changes(Revision(7), 100)
    assert_equal(len(page.rows), 1, "one row after 7")
    _expect_change(page.rows[0], 8, "a/4", "put", _bytes("four"))
    assert_equal(page.cursor.n, UInt64(8), "the cursor moved to the put")
    _ = store^

    var again = _open(dir + "/state.db", ManualClock(_LAST_NS))
    assert_equal(again.epoch(), UInt64(3), "the file's second open here")
    _expect_row(again, "a/4", _bytes("four"), 8, Optional[UInt64]())
    var counted_again = again.txn(Txn().next("jobs"))
    assert_true(counted_again.is_ok(), "the counter commits again")
    assert_equal(
        counted_again.commit().counters[0], UInt64(5), "the counter goes on"
    )
    _ = again^
    _remove_tree(dir)


def test_the_golden_is_a_wal_mode_sqlite_file_the_rust_store_left() raises:
    """The golden starts with the SQLite header text and records the WAL journal
    mode (bytes 18 and 19 are 2 and 2), as the file of a Rust store that was
    closed. Catches a golden that is not the Rust store's own file (a copy
    taken through a backup is in a rollback journal mode)."""
    var golden = _golden()
    var magic = _bytes("SQLite format 3")
    assert_true(len(golden) > 100, "a header and pages")
    for i in range(len(magic)):
        assert_equal(golden[i], magic[i], "the header text, byte " + String(i))
    assert_equal(golden[15], UInt8(0), "the header text ends with a zero")
    assert_equal(golden[18], UInt8(2), "the file write version is WAL")
    assert_equal(golden[19], UInt8(2), "the file read version is WAL")


def main() raises:
    test_the_golden_opens_and_holds_the_fixture()
    test_counters_and_revisions_continue_from_the_fixture()
    test_the_golden_is_a_wal_mode_sqlite_file_the_rust_store_left()
    print("test_rust_file: PASS")
