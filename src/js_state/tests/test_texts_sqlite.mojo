# =============================================================================
# test_texts_sqlite.mojo: the text form (`Writable`) of the values of the
# SQLite back end and of the writer lock that have no exact-text test
# elsewhere: `SqliteError` (every kind), `Summary`, `Options`, `CommitMetrics`,
# `SqliteStore`, `LockRefused` and `WriterLock`, each compared as a whole text.
#
# The texts follow Rust's `Display` of `SqliteError` and `LockRefused` and
# Rust's `Debug` of the rest (crates/js-state/src/sqlite). Differences from the
# Rust text, declared in the banners of the modules: `Options` and
# `CommitMetrics` write their durations as nanosecond counts under `_ns`
# names, and `Options` has no `window` field; a `Locked` error ends with the
# fixed words `(operation would block)` where Rust ends with the I/O error of
# the lock call; there is no `NetworkFs` kind.
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import isdir, islink
from std.tempfile import mkdtemp
from std.testing import assert_equal

from clock import ManualClock
from js_state import LockRefused, WriterLock
from js_state.sqlite import CommitMetrics, Options, SqliteError, SqliteStore, Summary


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


def test_a_locked_error_names_the_file_and_the_lock_file() raises:
    """A locked error writes the state file, the lock file and the question
    to the operator. Catches the two paths swapped."""
    assert_equal(
        String(SqliteError.locked(String("/s/state.db"), String("/s/state.db.lock"))),
        "state file /s/state.db: could not take /s/state.db.lock; is another"
        " kbf process using it? (operation would block)",
        "locked",
    )


def test_a_hard_linked_error_names_the_file_and_its_link_count() raises:
    """A hard-linked error writes the file and the number of its names.
    Catches the count dropped or the file left out."""
    assert_equal(
        String(SqliteError.hard_linked(String("/s/state.db"), UInt64(3))),
        "state file /s/state.db has 3 names (hard links); give the file one"
        " name, so one lock covers it",
        "hard linked",
    )


def test_a_foreign_lock_error_names_the_file_and_its_own_lock() raises:
    """A foreign-lock error writes the file and the lock file the file is
    locked on. Catches the two paths swapped."""
    assert_equal(
        String(
            SqliteError.not_this_files_lock(
                String("/s/b.db"), String("/s/b.db.lock")
            )
        ),
        "state file /s/b.db: the writer lock given is not this file's lock"
        " (/s/b.db.lock)",
        "not this file's lock",
    )


def test_the_kinds_with_a_message_write_the_message_and_at_prefixes_the_path() raises:
    """A not-a-state-store, an I/O and a SQLite error write their message
    alone; `at` puts `<path>: ` in front of each, and leaves the other kinds as
    they are. Catches a message wrapped in a sentence of another kind, and an
    `at` that changes a locked error."""
    assert_equal(
        String(SqliteError.not_a_state_store(String("not a database"))),
        "not a database",
        "not a state store",
    )
    assert_equal(String(SqliteError.io(String("no such file"))), "no such file", "io")
    assert_equal(
        String(SqliteError.sqlite(String("disk full"))), "disk full", "sqlite"
    )
    assert_equal(
        String(SqliteError.io(String("no such file")).at("/s/x.db")),
        "/s/x.db: no such file",
        "io at a path",
    )
    assert_equal(
        String(SqliteError.sqlite(String("disk full")).at("/s/x.db")),
        "/s/x.db: disk full",
        "sqlite at a path",
    )
    assert_equal(
        String(SqliteError.not_a_state_store(String("bad")).at("/s/x.db")),
        "/s/x.db: bad",
        "not a state store at a path",
    )
    assert_equal(
        String(SqliteError.hard_linked(String("/s/x.db"), UInt64(2)).at("/o")),
        "state file /s/x.db has 2 names (hard links); give the file one name,"
        " so one lock covers it",
        "a kind without a message keeps its text",
    )


def test_a_summary_writes_its_epoch_head_and_key_count() raises:
    """A summary writes its three numbers under their names. Catches two of
    them swapped."""
    assert_equal(
        String(Summary(UInt64(2), UInt64(7), UInt64(3))),
        "Summary { epoch: 2, head: 7, keys: 3 }",
        "a summary",
    )


def test_options_and_commit_metrics_write_their_fields() raises:
    """The default options write the group size and latency limit in
    nanoseconds; metrics write all five figures in order. Catches a figure
    written under another figure's name."""
    assert_equal(
        String(Options.default()),
        "Options { max_group: 4096, latency_limit_ns: 100000000 }",
        "the defaults",
    )
    assert_equal(
        String(Options(3, UInt64(5))),
        "Options { max_group: 3, latency_limit_ns: 5 }",
        "chosen options",
    )
    assert_equal(
        String(
            CommitMetrics(
                UInt64(1), UInt64(2), UInt64(3), UInt64(4), UInt64(5)
            )
        ),
        "CommitMetrics { groups: 1, largest_group: 2, total_latency_ns: 3,"
        " max_latency_ns: 4, over_limit: 5 }",
        "metrics",
    )


def test_a_store_writes_its_quoted_path_and_its_epoch() raises:
    """An open store writes its path in quotes and its epoch, and `..` for the
    rest; a second open of the file writes the next epoch. Catches a path left
    unquoted and an epoch that does not move."""
    var dir = mkdtemp()
    var db = dir + "/state.db"
    var clock = ManualClock()
    var first = SqliteStore[ManualClock].open(db, clock.copy(), Options.default())
    assert_equal(
        String(first),
        'SqliteStore { path: "' + db + '", epoch: 1, .. }',
        "the first open",
    )
    _ = first^
    var second = SqliteStore[ManualClock].open(db, clock.copy(), Options.default())
    assert_equal(
        String(second),
        'SqliteStore { path: "' + db + '", epoch: 2, .. }',
        "the second open",
    )
    _ = second^
    _remove_tree(dir)


def test_a_lock_refusal_and_a_held_lock_write_their_sentences() raises:
    """A held refusal writes that another process holds the lock, a failed one
    the sentence round its message; an acquired lock writes
    `WriterLock { backend: "sqlite", .. }`. Catches the two refusals written
    alike and a lock that writes its path."""
    assert_equal(
        String(LockRefused.held()),
        "another process holds the store's writer lock",
        "held",
    )
    assert_equal(
        String(LockRefused.failed(String("/s/state.db: no such file"))),
        "the store's writer lock could not be taken: /s/state.db: no such file",
        "failed",
    )
    var dir = mkdtemp()
    var lock = WriterLock.acquire(dir + "/state.db")
    assert_equal(
        String(lock), 'WriterLock { backend: "sqlite", .. }', "an acquired lock"
    )
    _ = lock^
    _remove_tree(dir)


def main() raises:
    test_a_locked_error_names_the_file_and_the_lock_file()
    test_a_hard_linked_error_names_the_file_and_its_link_count()
    test_a_foreign_lock_error_names_the_file_and_its_own_lock()
    test_the_kinds_with_a_message_write_the_message_and_at_prefixes_the_path()
    test_a_summary_writes_its_epoch_head_and_key_count()
    test_options_and_commit_metrics_write_their_fields()
    test_a_store_writes_its_quoted_path_and_its_epoch()
    test_a_lock_refusal_and_a_held_lock_write_their_sentences()
    print("test_texts_sqlite: PASS")
