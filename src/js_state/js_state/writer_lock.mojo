# =============================================================================
# writer_lock.mojo: the one writer of a SQLite store: the lock the process
# holds for its life.
#
# The port of `WriterLock::acquire`, `LockRefused` and the `Debug` text of
# `WriterLock` of crates/js-state/src/writer.rs. A SQLite file is written by
# one process, so it takes the `flock` on `<file>.lock` while it is open
# (`StoreLock`); `SqliteStore.open_locked` opens the store under a lock taken
# here, so the lock is held from before the open until the store is dropped.
# `acquire` tries once and never waits: whether to refuse to start or to try
# again later is the caller's decision.
#
# Not ported: `WriterLock.probe`, `LockState`, `LockHolder`, `ProbeFailed` and
# `WriterTarget` (the root package builds on no Postgres client, and the
# target has a Postgres arm). The two halves of the probe are
# `js_state.sqlite.guard.recorded_holder` and `js_state.postgres.serving.probe`,
# which the update hook calls; the lock holds a `StoreLock` only, as Rust's
# `Held` has one variant.
#
# Differences from the Rust code: `WriterLock` has no public field; the store
# takes the lock apart with `into_store_lock`.
# =============================================================================

from .sqlite.error import SqliteError
from .sqlite.`guard` import StoreLock


struct LockRefused(Copyable, Movable, Equatable, Writable):
    """Why `WriterLock.acquire` did not take the lock: `HELD` (another process
    holds it: another writer is running on the store) or `FAILED` (the lock
    could not be tried: a file call failed, and `message` says which)."""

    # Another process holds the lock.
    comptime HELD: UInt8 = 0
    # The lock could not be tried.
    comptime FAILED: UInt8 = 1

    var kind: UInt8
    var message: String

    def __init__(out self, kind: UInt8, var message: String):
        self.kind = kind
        self.message = message^

    @staticmethod
    def held() -> Self:
        """Another process holds the lock."""
        return Self(Self.HELD, String(""))

    @staticmethod
    def failed(var message: String) -> Self:
        """The lock could not be tried; `message` says which call failed."""
        return Self(Self.FAILED, message^)

    def is_held(self) -> Bool:
        """Whether this is `HELD`."""
        return self.kind == Self.HELD

    def is_failed(self) -> Bool:
        """Whether this is `FAILED`."""
        return self.kind == Self.FAILED

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the refusal's message, as the Rust error's `Display`."""
        if self.kind == Self.HELD:
            writer.write("another process holds the store's writer lock")
        else:
            writer.write(
                "the store's writer lock could not be taken: ", self.message
            )


struct WriterLock(Movable, Writable):
    """The lock of the one writer of a SQLite store, held until this value is
    dropped. Its text form is `WriterLock { backend: "sqlite", .. }`."""

    var _lock: StoreLock

    def __init__(out self, var lock: StoreLock):
        self._lock = lock^

    @staticmethod
    def acquire(path: String) raises LockRefused -> WriterLock:
        """Takes the writer lock of the SQLite state file at `path`, once,
        without waiting. Raises `LockRefused.held` when another holder has it
        and `LockRefused.failed` when it could not be tried."""
        try:
            return WriterLock(StoreLock.take(path))
        except e:
            raise _refused(path, e)

    def into_store_lock(deinit self) -> StoreLock:
        """The `StoreLock` this holds, for the store that adopts it: the lock
        stays held."""
        return self._lock^

    def write_to(self, mut writer: Some[Writer]):
        """Writes `WriterLock { backend: "sqlite", .. }`."""
        writer.write('WriterLock { backend: "sqlite", .. }')


def _refused(path: String, error: SqliteError) -> LockRefused:
    """The refusal for the lock of the state file `path` that could not be
    taken: held by another descriptor, or a failed call (a file call's text is
    given the path it was about)."""
    if error.is_locked():
        return LockRefused.held()
    if error.is_io():
        return LockRefused.failed(path + ": " + error.message)
    return LockRefused.failed(String(error))
