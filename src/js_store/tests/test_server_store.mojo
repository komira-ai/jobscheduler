# =============================================================================
# test_server_store.mojo: the open of a SQLite store (js_store.server_store,
# js_store.names).
#
# The tests of the SQLite arm of `ServerStore::open`
# (crates/js-lease-server/src/store.rs). The cases:
#   * a store at a file that is not there is opened: the file is made with
#     mode 0600, the store holds the writer lock (`is_locked`), it is the one
#     the server's calls run on, and the open says `the store is open and its
#     file lock is held`;
#   * a second open while the first holds the lock is refused with the one line
#     `--store: another process holds the store's writer lock` (or
#     `server.store: ...` for a setting of the configuration file), the lock is
#     tried once and not waited for, and once the first store is let go the
#     open succeeds;
#   * a file already there with a wider mode is made owner-only, and its
#     content is kept;
#   * a file that is not a state store, a name that is a directory, and a name
#     whose directory is missing are each refused naming the store's flag, with
#     the reason `the store could not be opened: ...` (or the lock's own
#     refusal), and the file that was not a state store is left as it was;
#   * `StoreNames` names the flag or the key.
#
# Differences from the Rust code: the text of an operating system failure is
# komira's (see the header of js_store.server_store); the tests assert the
# prefix and the path they name.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs._log import LogSink
from js_state import Cond, Txn
from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.path_calls import lstat
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_store.names import StoreNames
from js_store.server_store import ServerStore, open_sqlite, owner_only

comptime _OPEN_LINE = "INFO the store is open and its file lock is held"


def _scratch(name: String) raises -> String:
    """A new directory of this test program's own, named `name`."""
    var dir = test_tmpdir() + "/" + name
    _ = mkdirat(at_cwd(), dir, 0o700)
    return dir


def _mode(path: String) raises -> Int:
    """The permission bits of the file at `path`."""
    return lstat(path).value().mode & 0o777


def _refused(file: String, names: StoreNames) raises -> String:
    """What the open of `file` is refused with; the test fails when the store
    opens."""
    try:
        var store = open_sqlite(file, names, ManualClock(), LogSink())
        _ = store^
    except refused:
        return String(refused)
    raise Error("the store opened where it should be refused")


def test_a_sqlite_store_is_made_owner_only_and_holds_its_lock() raises:
    """The file is made with mode 0600, the store is locked, serves a
    transaction, and says that it is open."""
    var file = _scratch("opened") + "/state.db"
    var sink = LogSink.capturing()
    var store = open_sqlite(file, StoreNames.flags(), ManualClock(), sink)
    assert_equal(_mode(file), 0o600)
    assert_true(store.is_locked())
    assert_false(Bool(store.shared))
    assert_true(store.store()[].txn(Txn().put("k", "v", Cond.any())).is_ok())
    assert_equal(sink.text(), String(_OPEN_LINE) + "\n")
    assert_equal(
        String(store.refuse("the file cannot be read as written")),
        "--store: the file cannot be read as written",
    )


def test_a_second_open_is_refused_while_the_first_holds_the_lock() raises:
    """Another open of the file is refused at once with one line naming the
    setting, and succeeds once the first store is let go."""
    var file = _scratch("locked") + "/state.db"
    var first = open_sqlite(file, StoreNames.flags(), ManualClock(), LogSink())
    assert_equal(
        _refused(file, StoreNames.flags()),
        "--store: another process holds the store's writer lock",
    )
    assert_equal(
        _refused(file, StoreNames.file()),
        "server.store: another process holds the store's writer lock",
    )
    _ = first^
    var again = open_sqlite(file, StoreNames.flags(), ManualClock(), LogSink())
    assert_true(again.is_locked())


def test_a_file_with_a_wider_mode_is_made_owner_only_and_keeps_its_content() raises:
    """A file already there, mode 0644, is opened, and is 0600 after; the
    mode is set again and the content is kept."""
    var file = _scratch("wider") + "/state.db"
    var made = RawWriteFd.open_create_exclusive(file)
    fchmod(made.raw(), 0o644)
    made.close()
    assert_equal(_mode(file), 0o644)
    var store = open_sqlite(file, StoreNames.flags(), ManualClock(), LogSink())
    assert_equal(_mode(file), 0o600)
    assert_true(store.store()[].txn(Txn().put("k", "v", Cond.any())).is_ok())
    _ = store^
    owner_only(file)
    assert_equal(_mode(file), 0o600)
    var again = open_sqlite(file, StoreNames.flags(), ManualClock(), LogSink())
    assert_true(Bool(again.store()[].get("k")))


def test_a_file_that_is_not_a_state_store_is_refused_and_left_as_it_was() raises:
    """The open is refused with `the store could not be opened: ` and the
    path, and the file's bytes are as they were; the lock is let go."""
    var file = _scratch("garbage") + "/state.db"
    var text = "this is not a SQLite database, and it is long enough"
    with open(file, "w") as f:
        f.write(text)
    var refused = _refused(file, StoreNames.flags())
    assert_true(
        refused.startswith("--store: the store could not be opened: "), refused
    )
    assert_true(file in refused, refused)
    with open(file, "r") as f:
        assert_equal(f.read(), text)
    assert_equal(_refused(file, StoreNames.flags()), refused)


def test_a_directory_in_the_files_place_is_refused() raises:
    """A directory where the file goes is refused naming the setting and the
    path."""
    var dir = _scratch("directory")
    var file = dir + "/state.db"
    _ = mkdirat(at_cwd(), file, 0o700)
    var refused = _refused(file, StoreNames.flags())
    assert_true(refused.startswith("--store: "), refused)
    assert_true(file in refused, refused)


def test_a_file_in_a_missing_directory_is_refused() raises:
    """No directory, no file: the lock cannot be tried, and the refusal says
    so, naming the setting and the path."""
    var file = test_tmpdir() + "/missing-directory/state.db"
    var refused = _refused(file, StoreNames.file())
    assert_true(refused.startswith("server.store: "), refused)
    assert_true(file in refused, refused)


def test_the_names_say_the_flag_or_the_key() raises:
    """`--store` for the flag, `server.store` for the file's key."""
    assert_equal(String(StoreNames.flags().refuse("why")), "--store: why")
    assert_equal(String(StoreNames.file().refuse("why")), "server.store: why")


def main() raises:
    test_a_sqlite_store_is_made_owner_only_and_holds_its_lock()
    test_a_second_open_is_refused_while_the_first_holds_the_lock()
    test_a_file_with_a_wider_mode_is_made_owner_only_and_keeps_its_content()
    test_a_file_that_is_not_a_state_store_is_refused_and_left_as_it_was()
    test_a_directory_in_the_files_place_is_refused()
    test_a_file_in_a_missing_directory_is_refused()
    test_the_names_say_the_flag_or_the_key()
    print("test_server_store: PASS")
