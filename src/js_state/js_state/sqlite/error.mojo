# =============================================================================
# error.mojo: why a SQLite state store could not be opened, or a backup
# restored.
#
# The port of `SqliteError` (crates/js-state/src/sqlite/error.rs). A failure of
# a call on an open store is a `StoreError` instead.
#
# Differences from the Rust code:
# - The variants are kinds of one struct (`LOCKED`, `HARD_LINKED`,
#   `NOT_THIS_FILES_LOCK`, `NOT_A_STATE_STORE`, `IO`, `SQLITE`), built by the
#   functions of the same names; a field a kind does not carry is empty or 0.
# - `NetworkFs` is not ported: komira's `libc` has no `statfs`, so the network
#   filesystem refusal does not exist in this port.
# - `Locked` carries no `io::Error`: the only source it ever holds is the
#   would-block error, so its text is written as Rust writes it.
# - The `From<io::Error>` and `From<rusqlite::Error>` conversions are the
#   callers' `SqliteError.io(String(e))` and `SqliteError.sqlite(String(e))`
#   of the driver's `Error`.
# =============================================================================


struct SqliteError(Copyable, Movable, Equatable, Writable):
    """Why a SQLite state store could not be opened, or a backup restored.
    `kind` is one of the kind constants of this struct; `path` and `lock` are
    the state file and its lock file of the kinds that name them, `links` is
    the link count of `HARD_LINKED`, `message` the text of the kinds that
    carry text. Its text form is the Rust error's `Display`."""

    # Another process (or another store in this one) holds the lock beside the
    # file.
    comptime LOCKED: UInt8 = 0
    # The state file has more than one name.
    comptime HARD_LINKED: UInt8 = 1
    # An `open_locked` was given the lock of another state file.
    comptime NOT_THIS_FILES_LOCK: UInt8 = 2
    # The file is not a state store this program reads, or cannot be kept in
    # WAL mode.
    comptime NOT_A_STATE_STORE: UInt8 = 3
    # A filesystem call failed.
    comptime IO: UInt8 = 4
    # SQLite refused.
    comptime SQLITE: UInt8 = 5

    var kind: UInt8
    var path: String
    var lock: String
    var links: UInt64
    var message: String

    def __init__(
        out self,
        kind: UInt8,
        var path: String,
        var lock: String,
        links: UInt64,
        var message: String,
    ):
        self.kind = kind
        self.path = path^
        self.lock = lock^
        self.links = links
        self.message = message^

    @staticmethod
    def locked(var path: String, var lock: String) -> Self:
        """Another process holds the lock beside the state file `path`; `lock`
        is the lock file."""
        return Self(Self.LOCKED, path^, lock^, 0, String(""))

    @staticmethod
    def hard_linked(var path: String, links: UInt64) -> Self:
        """The state file `path` has `links` names (hard links)."""
        return Self(Self.HARD_LINKED, path^, String(""), links, String(""))

    @staticmethod
    def not_this_files_lock(var path: String, var lock: String) -> Self:
        """The writer lock given for `path` is not that file's lock; `lock` is
        the file's own lock file."""
        return Self(Self.NOT_THIS_FILES_LOCK, path^, lock^, 0, String(""))

    @staticmethod
    def not_a_state_store(var message: String) -> Self:
        """The file is not a state store this program reads (`message` says
        why)."""
        return Self(Self.NOT_A_STATE_STORE, String(""), String(""), 0, message^)

    @staticmethod
    def io(var message: String) -> Self:
        """A filesystem call failed; `message` names the failure."""
        return Self(Self.IO, String(""), String(""), 0, message^)

    @staticmethod
    def sqlite(var message: String) -> Self:
        """SQLite refused; `message` is its text."""
        return Self(Self.SQLITE, String(""), String(""), 0, message^)

    def at(self, path: String) -> Self:
        """The error with `<path>: ` put in front of the text of the kinds
        that carry text (`NOT_A_STATE_STORE`, `IO`, `SQLITE`); any other kind
        is returned as it is."""
        if (
            self.kind == Self.NOT_A_STATE_STORE
            or self.kind == Self.IO
            or self.kind == Self.SQLITE
        ):
            var out = self.copy()
            out.message = path + ": " + self.message
            return out^
        return self.copy()

    def is_locked(self) -> Bool:
        """Whether this is `LOCKED`."""
        return self.kind == Self.LOCKED

    def is_hard_linked(self) -> Bool:
        """Whether this is `HARD_LINKED`."""
        return self.kind == Self.HARD_LINKED

    def is_not_this_files_lock(self) -> Bool:
        """Whether this is `NOT_THIS_FILES_LOCK`."""
        return self.kind == Self.NOT_THIS_FILES_LOCK

    def is_not_a_state_store(self) -> Bool:
        """Whether this is `NOT_A_STATE_STORE`."""
        return self.kind == Self.NOT_A_STATE_STORE

    def is_io(self) -> Bool:
        """Whether this is `IO`."""
        return self.kind == Self.IO

    def is_sqlite(self) -> Bool:
        """Whether this is `SQLITE`."""
        return self.kind == Self.SQLITE

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.path == other.path
            and self.lock == other.lock
            and self.links == other.links
            and self.message == other.message
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message, as the Rust error's `Display`."""
        if self.kind == Self.LOCKED:
            writer.write(
                "state file ",
                self.path,
                ": could not take ",
                self.lock,
                "; is another kbf process using it? (operation would block)",
            )
        elif self.kind == Self.HARD_LINKED:
            writer.write(
                "state file ",
                self.path,
                " has ",
                self.links,
                " names (hard links); give the file one name, so one lock"
                " covers it",
            )
        elif self.kind == Self.NOT_THIS_FILES_LOCK:
            writer.write(
                "state file ",
                self.path,
                ": the writer lock given is not this file's lock (",
                self.lock,
                ")",
            )
        else:
            writer.write(self.message)
