# =============================================================================
# test_sqlite_guard.mojo: the one name of a state file (`canonical_db`), and
# the lock files that cannot be opened or tried.
#
# Tests of crates/js-state/src/sqlite/guard.rs that the ported tests of
# test_sqlite_backup.mojo and test_writer_lock.mojo do not reach: a name read
# as the components of a Rust path (trailing slashes and dots, `..`, the root),
# a link to an absolute target, a loop of links, and a lock file that is a
# directory or a link to nothing.
#
# Differences from the Rust tests: the text of an I/O failure is komira's or
# the standard library's, so these tests pin the sentence of this package round
# it (and that it is an `IO` failure), not the operating system's words; a test
# removes its directory when it ends; one that fails leaves it.
# =============================================================================

from std.os import listdir, mkdir, remove, rmdir, symlink
from std.os.path import exists, isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_state.sqlite import SqliteError, StoreLock
from js_state.sqlite.`guard` import canonical_db, canonical_lock, dir_part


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


def _scratch() raises -> String:
    """A new, empty directory of this test's own, by its resolved name."""
    return realpath(mkdtemp())


def _canonical_refusal(db: String) -> Optional[SqliteError]:
    """Why `canonical_db` of `db` fails, or `None` when it answers."""
    try:
        _ = canonical_db(db)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _take_refusal(db: String) -> Optional[SqliteError]:
    """Why the tool lock of `db` is not given, or `None` when it is."""
    try:
        var lock = StoreLock.take(db)
        _ = lock^
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _held_refusal(db: String) -> Optional[SqliteError]:
    """Why `StoreLock.is_held` of `db` fails, or `None` when it answers."""
    try:
        _ = StoreLock.is_held(db)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _need(refused: Optional[SqliteError], what: String) raises -> SqliteError:
    """The refusal in `refused`; the test fails, naming `what`, when the call
    that should have been refused succeeded."""
    if not refused:
        raise Error(what + ": expected a refusal, the call succeeded")
    return refused.value().copy()


def test_a_name_is_read_as_the_components_of_a_path() raises:
    """Trailing slashes and `.` components are not part of a file's name, `..`
    and the root have no name and resolve as directories, and the directory a
    name is in is the text before its last slash. Catches a name `sub/` or
    `sub/.` that is taken for a file called `` or `.` (a lock beside the wrong
    name, so two spellings of one file hold two locks)."""
    var dir = _scratch()
    mkdir(dir + "/sub")
    var want = dir + "/sub"
    assert_equal(canonical_db(dir + "/sub/"), want, "one trailing slash")
    assert_equal(canonical_db(dir + "/sub//"), want, "two trailing slashes")
    assert_equal(canonical_db(dir + "/sub/."), want, "a trailing dot")
    assert_equal(canonical_db(dir + "/sub/./."), want, "two trailing dots")
    assert_equal(canonical_db(dir + "/sub/./"), want, "a dot and a slash")
    assert_equal(canonical_db(dir + "/sub/.."), dir, "a parent component")
    assert_equal(canonical_db("/"), "/", "the root")
    assert_equal(canonical_db("/."), "/", "the root, dotted")
    assert_equal(canonical_db("/./"), "/", "the root, dotted and slashed")
    assert_equal(
        canonical_lock(dir + "/sub/"), want + ".lock", "the lock of a trimmed name"
    )
    assert_equal(dir_part("/state.db"), "/", "the directory of a root name")
    assert_equal(dir_part("state.db"), ".", "the directory of a bare name")
    assert_equal(dir_part("a/b/c"), "a/b", "the directory of a path")
    _remove_tree(dir)


def test_a_name_without_a_directory_part_is_in_the_root_or_the_working_directory() raises:
    """A name in the root directory and a bare name (in the working directory)
    resolve to their directory and their own name, and make nothing. Catches a
    root name that is joined to its directory with a doubled slash, and a bare
    name that is left bare (its lock beside a name that changes with the
    working directory)."""
    var root_name = "/js_state_guard_name_that_is_not_there"
    assert_equal(canonical_db(root_name), root_name, "a name in the root")
    assert_false(exists(root_name), "resolving makes nothing")
    var bare = "js_state_guard_name_that_is_not_there"
    var here = realpath(".")
    var want = here + "/" + bare
    if here == "/":
        want = "/" + bare
    assert_equal(canonical_db(bare), want, "a name in the working directory")
    assert_false(exists(bare), "resolving makes nothing")


def test_a_link_to_an_absolute_target_names_the_target() raises:
    """A link whose target is an absolute path resolves to that target's own
    name, through a chain of links, also when the target does not exist yet.
    Catches an absolute target joined to the link's directory (a path that is
    not the file's, so a lock that covers nothing)."""
    var dir = _scratch()
    mkdir(dir + "/real")
    var target = dir + "/real/state.db"
    symlink(target, dir + "/first.db")
    symlink(dir + "/first.db", dir + "/second.db")
    assert_equal(canonical_db(dir + "/second.db"), target, "two links to a target")
    assert_equal(canonical_lock(dir + "/first.db"), target + ".lock", "its lock")
    _remove_tree(dir)


def test_a_loop_of_links_is_an_io_failure_that_names_the_file() raises:
    """Two links to each other are an `IO` failure of the name, with the text
    `<file>: more than 40 symbolic links follow one another`; the lock of such a
    name is not given and is not reported free; and `is_held` names the lock it
    could not find. Catches a loop followed for ever, and one reported as a file
    that has no lock holder."""
    var dir = _scratch()
    var one = dir + "/one.db"
    symlink(dir + "/two.db", one)
    symlink(one, dir + "/two.db")
    var sentence = ": more than 40 symbolic links follow one another"
    var refused = _need(_canonical_refusal(one), "a loop")
    assert_true(refused.is_io(), "got " + String(refused))
    assert_equal(refused.message, one + sentence, "the text of the loop")
    var taken = _need(_take_refusal(one), "the lock of a loop")
    assert_true(taken.is_io(), "got " + String(taken))
    assert_equal(taken.message, one + sentence, "the text of the lock's loop")
    var held = _need(_held_refusal(one), "is_held of a loop")
    assert_true(held.is_io(), "got " + String(held))
    assert_equal(
        held.message,
        "the lock of " + one + ": " + one + sentence,
        "is_held names the lock",
    )
    _remove_tree(dir)


def test_a_lock_file_that_cannot_be_opened_is_an_io_failure() raises:
    """A directory where the lock file should be, and a link to nothing there,
    are `IO` failures of the lock; `is_held` of a directory there fails too,
    and of a link to nothing answers free (there is no lock file to try); and
    the link's target is not made. Catches a lock file that cannot be opened
    reported as held (a restore would wait for a holder that is not there) and
    a create that follows a dangling link and makes the file it names."""
    var dir = _scratch()
    var db = dir + "/state.db"
    mkdir(db + ".lock")
    var as_directory = _need(_take_refusal(db), "a directory for a lock file")
    assert_true(as_directory.is_io(), "got " + String(as_directory))
    var held = _need(_held_refusal(db), "is_held of a directory")
    assert_true(held.is_io(), "got " + String(held))
    assert_true(
        held.message.startswith("the lock of " + db + ": "),
        "names the lock: " + held.message,
    )
    rmdir(db + ".lock")

    var nowhere = dir + "/nowhere"
    symlink(nowhere, db + ".lock")
    var dangling = _need(_take_refusal(db), "a link to nothing for a lock file")
    assert_true(dangling.is_io(), "got " + String(dangling))
    assert_false(exists(nowhere), "the link's target was not made")
    assert_false(StoreLock.is_held(db), "no lock file to try")
    _remove_tree(dir)


def main() raises:
    test_a_name_is_read_as_the_components_of_a_path()
    test_a_name_without_a_directory_part_is_in_the_root_or_the_working_directory()
    test_a_link_to_an_absolute_target_names_the_target()
    test_a_loop_of_links_is_an_io_failure_that_names_the_file()
    test_a_lock_file_that_cannot_be_opened_is_an_io_failure()
    print("test_sqlite_guard: PASS")
