# =============================================================================
# store.mojo: the `store` setting (`--store`, `server.store`) and its SQLite
# gate (`--allow-sqlite-store`, `server.allow_sqlite_store`).
#
# The port of `crates/js-lease-server/src/config/store.rs`. The setting is the
# path of a file that holds the store's connection and nothing else, as the
# other secret-bearing settings are: the file holds the secret, never the flag.
# The file is one line, `postgres://...` or `postgresql://...` for Postgres, or
# `sqlite:<path>` for the SQLite backend, which is for tests and single-node
# development and is refused unless the gate is on. A file other users can
# read is refused as the token files are.
#
# No refusal repeats the file's content: a connection URL carries a password.
#
# What the port does differently from Rust: this release serves the SQLite
# store only. A line of either Postgres scheme is refused by name (`--store`
# or `server.store`: `a postgres:// store is not served by this release yet;
# ...`), after the file has been read and found to be one line; the reader of
# the URL is js_state's, a later step. The clock Rust's setting can carry (a
# simulation's) and the hook's reading of the target are not ported.
# =============================================================================

from js_config.refusal import StartupError, not_served
from js_config.secret import SecretFiles, is_utf8

comptime ONE_LINE: StaticString = "must hold one line: postgres://..., postgresql://... or sqlite:<absolute path>"
"""What the file must hold, said by every refusal of its shape."""

comptime _SQLITE_FOR = "SQLite is for tests and single-node development"


@fieldwise_init
struct StoreSetting(Copyable, Movable, Equatable):
    """The store the setting names: a SQLite file, the only store this
    release takes."""

    var sqlite_path: String
    """The absolute path of the SQLite file."""

    def __eq__(self, other: Self) -> Bool:
        return self.sqlite_path == other.sqlite_path

    def __ne__(self, other: Self) -> Bool:
        return self.sqlite_path != other.sqlite_path


def _refuse(from_flags: Bool, reason: String) -> StartupError:
    """A refusal of the store setting, naming the flag or the key."""
    if from_flags:
        return StartupError.new("--store", reason)
    return StartupError.at("server.store", reason)


def _name(from_flags: Bool) -> String:
    """What a refusal calls the setting."""
    if from_flags:
        return String("--store")
    return String("server.store")


def _lines(bytes: List[UInt8]) -> List[String]:
    """The lines of `bytes` (valid UTF-8), each trimmed, without the empty
    ones: Rust's `text.lines().map(str::trim).filter(non-empty)`."""
    var out = List[String]()
    var current = List[UInt8]()
    for i in range(len(bytes) + 1):
        if i == len(bytes) or bytes[i] == UInt8(ord("\n")):
            var line = String(unsafe_from_utf8=Span(current))
            var trimmed = String(line.strip())
            if len(trimmed.as_bytes()) > 0:
                out.append(trimmed^)
            current = List[UInt8]()
        else:
            current.append(bytes[i])
    return out^


def _after_prefix(text: String, skip: Int) -> String:
    """The bytes of `text` after its first `skip` bytes (an ASCII prefix)."""
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    for i in range(skip, len(bytes)):
        out.append(bytes[i])
    return String(unsafe_from_utf8=Span(out))


def _parse(
    bytes: List[UInt8], path: String, allow_sqlite: Bool, from_flags: Bool
) raises StartupError -> StoreSetting:
    """The setting the content `bytes` of the store file `path` names: one
    line, blank lines and the whitespace around it aside. A `sqlite:` store
    needs `allow_sqlite`."""
    var shape = path + " " + String(ONE_LINE)
    if not is_utf8(bytes):
        raise _refuse(from_flags, shape)
    var lines = _lines(bytes)
    if len(lines) != 1:
        raise _refuse(from_flags, shape)
    var line = lines[0].copy()
    if line.startswith("sqlite:"):
        if not allow_sqlite:
            var gate = String("server.allow_sqlite_store = true")
            if from_flags:
                gate = String("--allow-sqlite-store")
            raise _refuse(
                from_flags,
                path
                + " names a sqlite: store, which is accepted only with "
                + gate
                + ": "
                + String(_SQLITE_FOR),
            )
        var file = _after_prefix(line, 7)
        if not file.startswith("/"):
            raise _refuse(from_flags, shape)
        return StoreSetting(file^)
    if line.startswith("postgres://") or line.startswith("postgresql://"):
        raise not_served(_name(from_flags), "a postgres:// store")
    raise _refuse(from_flags, shape)


def store_from_flags[
    F: SecretFiles
](
    store: Optional[String], allow_sqlite: Bool, files: F
) raises StartupError -> Optional[StoreSetting]:
    """The store `--store` names, read as `--token-file` is (owner-only); none
    without the flag. `--allow-sqlite-store` without `--store` is refused: it
    would do nothing. A refusal names the file and never its content."""
    if not store:
        if allow_sqlite:
            raise StartupError.new("--allow-sqlite-store", "requires --store")
        return None
    var path = store.value().copy()
    var bytes = List[UInt8]()
    try:
        bytes = files.read_private(path)
    except e:
        raise StartupError.new("--store", e.reason)
    return Optional[StoreSetting](_parse(bytes, path, allow_sqlite, True))


def store_from_file[
    F: SecretFiles
](
    store: Optional[String], allow_sqlite: Bool, files: F
) raises StartupError -> Optional[StoreSetting]:
    """The store `server.store` names, read through `files` as the file's
    other secrets are; none when the key is absent (the file reader refuses
    `allow_sqlite_store = true` without it)."""
    if not store:
        return None
    var path = store.value().copy()
    var bytes = List[UInt8]()
    try:
        bytes = files.read_private(path)
    except e:
        raise StartupError.at("server.store", e.reason)
    return Optional[StoreSetting](_parse(bytes, path, allow_sqlite, False))
