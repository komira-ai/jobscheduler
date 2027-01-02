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
# What the port does differently from Rust: the clock Rust's setting can carry
# (a simulation's) is not ported. A Postgres line is read here by js_state's
# `PostgresConfig.parse` (the server layer builds on the runtime layer) and
# given the application name `js-lease-server`, as Rust does; a URL that does
# not parse is refused at configuration time by kind (`the connection URL does
# not parse`), never by the parser's text, and the setting never prints the
# URL. `hook_store_target` is the update hook's reading of the same line
# (`sqlite:` accepted, a Postgres line returned as text, for the hook's
# package to parse with js_state).
# =============================================================================

from js_config.refusal import StartupError
from js_config.secret import SecretFiles, is_utf8
from js_state.postgres import PostgresConfig
from js_state.postgres.config import ConfigError

comptime ONE_LINE: StaticString = "must hold one line: postgres://..., postgresql://... or sqlite:<absolute path>"
"""What the file must hold, said by every refusal of its shape."""

comptime _SQLITE_FOR = "SQLite is for tests and single-node development"


comptime APPLICATION_NAME: StaticString = "js-lease-server"
"""The name the server gives its Postgres connections, as `pg_stat_activity`
shows it."""


struct StoreSetting(Copyable, Movable, Equatable):
    """The store the setting names: a SQLite file, or a Postgres database
    with the application name `js-lease-server`. It prints nothing (it has no
    `Writable`): a Postgres URL carries a password."""

    var sqlite_path: String
    """The absolute path of the SQLite file; empty for a Postgres store."""
    var postgres: Optional[PostgresConfig]
    """The Postgres connection, parsed and named `js-lease-server`; none for
    a SQLite store."""

    def __init__(out self, var sqlite_path: String):
        """A SQLite store at the absolute path `sqlite_path`."""
        self.sqlite_path = sqlite_path^
        self.postgres = Optional[PostgresConfig]()

    def __init__(out self, *, var postgres: PostgresConfig):
        """A Postgres store with the connection `postgres`."""
        self.sqlite_path = String()
        self.postgres = Optional[PostgresConfig](postgres^)

    def is_postgres(self) -> Bool:
        """Whether the store is Postgres (else a SQLite file)."""
        return Bool(self.postgres)

    def __eq__(self, other: Self) -> Bool:
        if self.is_postgres() != other.is_postgres():
            return False
        if not self.is_postgres():
            return self.sqlite_path == other.sqlite_path
        ref a = self.postgres.value()
        ref b = other.postgres.value()
        return (
            a.host() == b.host()
            and a.port() == b.port()
            and a.user() == b.user()
            and a.dbname() == b.dbname()
            and a.schema() == b.schema()
            and a.application_name() == b.application_name()
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _refuse(from_flags: Bool, reason: String) -> StartupError:
    """A refusal of the store setting, naming the flag or the key."""
    if from_flags:
        return StartupError.new("--store", reason)
    return StartupError.at("server.store", reason)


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


def _one_line(
    bytes: List[UInt8], path: String, from_flags: Bool
) raises StartupError -> String:
    """The one line the content `bytes` of the store file `path` holds: blank
    lines and the whitespace around it aside."""
    var shape = path + " " + String(ONE_LINE)
    if not is_utf8(bytes):
        raise _refuse(from_flags, shape)
    var lines = _lines(bytes)
    if len(lines) != 1:
        raise _refuse(from_flags, shape)
    return lines[0].copy()


def _sqlite_file(
    line: String, path: String, from_flags: Bool
) raises StartupError -> String:
    """The absolute path of the SQLite file a `sqlite:` line names."""
    var file = _after_prefix(line, 7)
    if not file.startswith("/"):
        raise _refuse(from_flags, path + " " + String(ONE_LINE))
    return file^


def _postgres(
    line: String, path: String, from_flags: Bool
) raises StartupError -> StoreSetting:
    """The Postgres store a `postgres://` or `postgresql://` line names, named
    `js-lease-server`. A URL that does not parse is refused by kind, without
    any part of it."""
    try:
        var config = PostgresConfig.parse(line)
        return StoreSetting(
            postgres=config^.with_application_name(String(APPLICATION_NAME))
        )
    except e:
        var why = String("the connection URL does not parse")
        if not e.is_invalid():
            why = String(e)
        raise _refuse(from_flags, path + ": " + why)


def _parse(
    bytes: List[UInt8], path: String, allow_sqlite: Bool, from_flags: Bool
) raises StartupError -> StoreSetting:
    """The setting the content `bytes` of the store file `path` names: one
    line, blank lines and the whitespace around it aside. A `sqlite:` store
    needs `allow_sqlite`."""
    var line = _one_line(bytes, path, from_flags)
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
        return StoreSetting(_sqlite_file(line, path, from_flags))
    if line.startswith("postgres://") or line.startswith("postgresql://"):
        return _postgres(line, path, from_flags)
    raise _refuse(from_flags, path + " " + String(ONE_LINE))


@fieldwise_init
struct HookStore(Copyable, Movable, Equatable):
    """The store a store file names, as the update hook reads it: a SQLite
    file, or a Postgres connection URL that the hook's own package parses
    (js_config builds on no Postgres client)."""

    var is_sqlite: Bool
    """Whether the store is a SQLite file."""
    var value: String
    """The absolute path of the SQLite file, or the Postgres URL (the line of
    the file, trimmed)."""

    def __eq__(self, other: Self) -> Bool:
        return self.is_sqlite == other.is_sqlite and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def hook_store_target(
    bytes: List[UInt8], path: String
) raises StartupError -> HookStore:
    """The store the content `bytes` of the store file `path` names, read for
    the update hook (`hook_store_target` of crates/js-lease-server/src/config/
    store.rs): as `--store` reads it, a `sqlite:` store accepted (the hook only
    probes a store, and the server's own start holds it to the gate), a line
    of either Postgres scheme returned as it is. A refusal names `--store` and
    the path, never the content.

    Differs from Rust: the Postgres URL is not parsed here, so a URL that does
    not parse is refused by the caller."""
    var line = _one_line(bytes, path, True)
    if line.startswith("sqlite:"):
        return HookStore(True, _sqlite_file(line, path, True))
    if line.startswith("postgres://") or line.startswith("postgresql://"):
        return HookStore(False, line^)
    raise _refuse(True, path + " " + String(ONE_LINE))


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
