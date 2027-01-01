# =============================================================================
# test_store_hook.mojo: the store file as the update hook reads it
# (js_config.secret.read_hook_store_file and js_config.store.hook_store_target).
#
# The ported cases of crates/js-lease-server/tests/update_hook/machine.rs:
# `an_owner_only_sqlite_file_names_the_store`,
# `an_owner_only_postgres_file_names_the_store` and the file half of
# `a_store_file_that_is_not_private_or_not_one_line_is_refused` (a file others
# can read, a directory, a missing file, a file that is not one store line),
# and of config/store.rs `hook_store_target` (a `sqlite:` store accepted
# without the gate, as `--store` reads it, its refusals naming `--store`).
#
# The Postgres URL of a line is not parsed here (js_config builds on no
# Postgres client): the hook package parses it with js_state. The tests write
# real files in a directory of their own and set their modes with `chmod`.
# =============================================================================

# FFI-BOUNDARY: `chmod` is given the NUL-terminated path of a local `String`
# that outlives the synchronous call; libc keeps no pointer.

from std.ffi import external_call
from std.os import remove, rmdir
from std.os.path import realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_config.refusal import BadValue, StartupError
from js_config.secret import (
    HOOK_STORE_MAX,
    HOOK_STORE_NOT_PRIVATE,
    read_hook_store_file,
)
from js_config.store import ONE_LINE, HookStore, hook_store_target

comptime SHAPE = "--store: /etc/js/store must hold one line: postgres://..., postgresql://... or sqlite:<absolute path>"


def _scratch() raises -> String:
    return realpath(mkdtemp())


def _chmod(path: String, mode: Int) raises:
    var p = path
    # SAFETY: `p` owns the NUL-terminated path and outlives this synchronous
    # call; chmod reads it and keeps no pointer.
    var rc = external_call["chmod", Int32](p.as_c_string_span().ptr(), Int32(mode))
    if rc != 0:
        raise Error("test: chmod failed for '" + path + "'")


def _write(path: String, text: String, mode: Int) raises:
    with open(path, "w") as f:
        f.write(text)
    _chmod(path, mode)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _reason(path: String) -> String:
    try:
        _ = read_hook_store_file(path)
    except e:
        return e.reason.copy()
    return String("accepted")


def _refusal(text: String) -> String:
    try:
        _ = hook_store_target(_bytes(text), "/etc/js/store")
    except e:
        return String(e)
    return String("accepted")


def test_an_owner_only_sqlite_file_names_the_store() raises:
    """A 0600 file holding `sqlite:<absolute path>` is read and names that SQLite file, with no gate."""
    var dir = _scratch()
    var file = dir + "/store"
    _write(file, "sqlite:/abs/path/state.db\n", 0o600)
    var store = hook_store_target(read_hook_store_file(file), file)
    assert_true(store.is_sqlite)
    assert_equal(store.value, "/abs/path/state.db")
    remove(file)
    rmdir(dir)


def test_an_owner_only_postgres_file_names_the_store() raises:
    """A line of either Postgres scheme, with blank lines and white space around it, names a Postgres store: the URL is the trimmed line."""
    for text in [
        "postgres://js:pw@127.0.0.1:5432/js\n",
        "postgresql://js:pw@127.0.0.1:5432/js",
        "\n  postgres://js:pw@127.0.0.1:5432/js  \n\n",
    ]:
        var store = hook_store_target(_bytes(String(text)), "/etc/js/store")
        assert_false(store.is_sqlite)
        assert_true(store.value.startswith("postgres"))
        assert_true(store.value.endswith("/js"))
        assert_false(store.value.startswith(" "))


def test_a_file_of_another_shape_is_refused_by_what_it_must_hold() raises:
    """Empty, two lines, another scheme, bytes that are not UTF-8 and a relative or empty SQLite path are each refused as `--store: <path> must hold one line: ...`, without the content."""
    for text in [
        "",
        "\n \n",
        "sqlite:/a\nsqlite:/b\n",
        "mysql://nope\n",
        "sqlite:relative/state.db\n",
        "sqlite:\n",
    ]:
        assert_equal(_refusal(String(text)), SHAPE)
    var bad = List[UInt8]()
    bad.append(0xFF)
    bad.append(0x0A)
    var refused = String()
    try:
        _ = hook_store_target(bad, "/etc/js/store")
    except e:
        refused = String(e)
    assert_equal(refused, SHAPE)
    assert_equal(ONE_LINE, "must hold one line: postgres://..., postgresql://... or sqlite:<absolute path>")
    assert_false("mysql" in _refusal("mysql://secret-word\n"))


def test_a_store_file_others_can_read_or_write_is_refused() raises:
    """A file with any group or other permission bit, and a directory, are refused by the exact words; a 0400 and a 0700 file are not."""
    var dir = _scratch()
    var file = dir + "/store"
    _write(file, "sqlite:/abs/x\n", 0o644)
    assert_equal(_reason(file), HOOK_STORE_NOT_PRIVATE)
    assert_equal(HOOK_STORE_NOT_PRIVATE, "must be a regular file that only its owner can read or write")
    for mode in [0o640, 0o604, 0o660, 0o606, 0o601, 0o610]:
        _chmod(file, mode)
        assert_equal(_reason(file), HOOK_STORE_NOT_PRIVATE)
    for mode in [0o600, 0o400, 0o700]:
        _chmod(file, mode)
        assert_equal(_reason(file), "accepted")
    remove(file)
    rmdir(dir)
    # A directory, even one only its owner can reach.
    var folder = _scratch()
    _chmod(folder, 0o700)
    assert_equal(_reason(folder), HOOK_STORE_NOT_PRIVATE)
    rmdir(folder)


def test_a_missing_store_file_is_refused_with_the_systems_words() raises:
    """A path nothing is at is refused as `No such file or directory (os error 2)`."""
    var dir = _scratch()
    assert_equal(_reason(dir + "/missing"), "No such file or directory (os error 2)")
    rmdir(dir)


def test_a_store_file_is_read_up_to_64_kib() raises:
    """A file longer than 64 KiB is read as its first 64 KiB and no further."""
    var dir = _scratch()
    var file = dir + "/store"
    _write(file, String("a") * (HOOK_STORE_MAX + 100), 0o600)
    assert_equal(HOOK_STORE_MAX, 65536)
    assert_equal(len(read_hook_store_file(file)), HOOK_STORE_MAX)
    _write(file, "sqlite:/abs/x\n", 0o600)
    assert_equal(len(read_hook_store_file(file)), 14)
    remove(file)
    rmdir(dir)


def main() raises:
    test_an_owner_only_sqlite_file_names_the_store()
    test_an_owner_only_postgres_file_names_the_store()
    test_a_file_of_another_shape_is_refused_by_what_it_must_hold()
    test_a_store_file_others_can_read_or_write_is_refused()
    test_a_missing_store_file_is_refused_with_the_systems_words()
    test_a_store_file_is_read_up_to_64_kib()
    print("test_store_hook: PASS")
