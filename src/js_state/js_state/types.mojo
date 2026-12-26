# =============================================================================
# types.mojo: the values the state store trait speaks: versions, revisions,
# transactions, and the rows of the change feed.
#
# The port of `js_state::types` (crates/js-state/src/types.rs), and of the two
# constants of `js_state` (crates/js-state/src/lib.rs). The scan values
# (`Direction`, `ScanRange`, `ResumeToken`, `ScanPage`) are in `scan.mojo`.
#
# Differences from the Rust code: Rust enums are tagged structs (a `UInt8`
# kind and the payload fields; build one with the static method of its name,
# ask with `is_<name>`). Durations are `UInt64` nanoseconds with `_ns` names
# (`Op.ttl_ns`, `GROUP_COMMIT_WINDOW_NS`). `Op` is one struct whose `kind` says
# which fields mean something; `Op.key` is the counter's name for `NEXT`.
# `Txn.ops` is a public field (Rust has an accessor). `Outcome` is Rust's
# `Result<Commit, Conflict>`. `Writable` writes the Rust `Debug` form where
# the value has one (`Revision(3)`, `Versioned { value: [1], version:
# Version(1), expires_at: None }`), except that `StoreTime` is `StoreTime(<n>ns)`
# and a time to live is `Some(<n>ns)`; `Conflict` and `StoreError` write their
# Rust `Display` text, and `Outcome` writes `Ok(<commit>)` or `Err(<the
# conflict text>)`.
# =============================================================================

from std.os import abort

from ._debug import debug_bytes, debug_quoted
from .clock import StoreTime

# The longest a write may wait for the group it commits with (target 5 ms),
# in nanoseconds.
comptime GROUP_COMMIT_WINDOW_NS: UInt64 = 5_000_000

# The write rate the store must sustain in bursts: a burst of 300 actions a
# second at about five durable writes each.
comptime TARGET_WRITES_PER_SECOND: UInt64 = 1500


struct Revision(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable
):
    """The position of a change in the store's total order. Revision 0 is
    before every change. Each row written or removed gets its own revision."""

    # The position.
    var n: UInt64

    # Before every change: the feed position of a poller that has seen
    # nothing.
    comptime ZERO = Revision(UInt64(0))

    def __init__(out self, n: UInt64):
        self.n = n

    def __eq__(self, other: Self) -> Bool:
        return self.n == other.n

    def __ne__(self, other: Self) -> Bool:
        return self.n != other.n

    def __lt__(self, other: Self) -> Bool:
        return self.n < other.n

    def __le__(self, other: Self) -> Bool:
        return self.n <= other.n

    def __gt__(self, other: Self) -> Bool:
        return self.n > other.n

    def __ge__(self, other: Self) -> Bool:
        return self.n >= other.n

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Revision(<n>)`."""
        writer.write("Revision(", self.n, ")")


struct Version(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable
):
    """The identity of one value of one key, for compare-and-set. It is the
    revision of the write that stored the value, so a version is never
    reissued: a key deleted and created again has a new version, and a stale
    holder of the old one cannot match it."""

    # The version's number.
    var n: UInt64

    def __init__(out self, n: UInt64):
        self.n = n

    def __eq__(self, other: Self) -> Bool:
        return self.n == other.n

    def __ne__(self, other: Self) -> Bool:
        return self.n != other.n

    def __lt__(self, other: Self) -> Bool:
        return self.n < other.n

    def __le__(self, other: Self) -> Bool:
        return self.n <= other.n

    def __gt__(self, other: Self) -> Bool:
        return self.n > other.n

    def __ge__(self, other: Self) -> Bool:
        return self.n >= other.n

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Version(<n>)`."""
        writer.write("Version(", self.n, ")")


@fieldwise_init
struct Versioned(Copyable, Movable, Equatable, Writable):
    """A stored value with its version and expiry."""

    # The bytes stored.
    var value: List[UInt8]
    # The version of this value.
    var version: Version
    # When the store's clock expires the key, if it has a time to live. The
    # key is live until the clock reads this and expired from that reading on.
    var expires_at: Optional[StoreTime]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.value == other.value
            and self.version == other.version
            and self.expires_at == other.expires_at
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Versioned { value: [..], version: Version(<n>), expires_at:
        None }`."""
        writer.write(
            "Versioned { value: ",
            debug_bytes(self.value),
            ", version: ",
            self.version,
            ", expires_at: ",
        )
        if self.expires_at:
            writer.write("Some(", self.expires_at.value(), ")")
        else:
            writer.write("None")
        writer.write(" }")


@fieldwise_init
struct Entry(Copyable, Movable, Equatable, Writable):
    """A key with its row: Rust's `(String, Versioned)`, one row of a scan."""

    # The key.
    var key: String
    # The value stored under it.
    var row: Versioned

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.row == other.row

    def write_to(self, mut writer: Some[Writer]):
        """Writes `(<key quoted>, <row>)`."""
        writer.write("(", debug_quoted(self.key), ", ", self.row, ")")


# The tags of `Cond`.
comptime _COND_ANY: UInt8 = 0
comptime _COND_ABSENT: UInt8 = 1
comptime _COND_VERSION: UInt8 = 2


struct Cond(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What a key must look like for an operation to proceed: `Cond.any()`
    (no requirement), `Cond.absent()` (the key must not exist; an expired key
    does not exist) or `Cond.version(v)` (the key must exist with exactly
    this version)."""

    var _tag: UInt8
    # The version of `Cond.version`; zero otherwise.
    var _version: UInt64

    def __init__(out self, tag: UInt8, version: UInt64):
        self._tag = tag
        self._version = version

    @staticmethod
    def any() -> Cond:
        """No requirement."""
        return Cond(_COND_ANY, UInt64(0))

    @staticmethod
    def absent() -> Cond:
        """The key must not exist (an expired key does not exist)."""
        return Cond(_COND_ABSENT, UInt64(0))

    @staticmethod
    def version(v: Version) -> Cond:
        """The key must exist with exactly the version `v`."""
        return Cond(_COND_VERSION, v.n)

    def is_any(self) -> Bool:
        """Whether this is `Cond.any()`."""
        return self._tag == _COND_ANY

    def is_absent(self) -> Bool:
        """Whether this is `Cond.absent()`."""
        return self._tag == _COND_ABSENT

    def is_version(self) -> Bool:
        """Whether this is a `Cond.version`."""
        return self._tag == _COND_VERSION

    def version_value(self) -> Version:
        """The version of a `Cond.version`; `Version(0)` for the others."""
        return Version(self._version)

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self._version == other._version

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Any`, `Absent` or `Version(Version(<n>))`."""
        if self._tag == _COND_ANY:
            writer.write("Any")
        elif self._tag == _COND_ABSENT:
            writer.write("Absent")
        else:
            writer.write("Version(", Version(self._version), ")")


def _write_ttl(mut writer: Some[Writer], ttl_ns: Optional[UInt64]):
    """Writes `None` or `Some(<n>ns)`."""
    if ttl_ns:
        writer.write("Some(", ttl_ns.value(), "ns)")
    else:
        writer.write("None")


struct Op(Copyable, Movable, Equatable, Writable):
    """One operation of a `Txn`: a put, a delete, a check or an increment of a
    counter. `kind` is `Op.PUT`, `Op.DELETE`, `Op.CHECK` or `Op.NEXT`; the
    fields a kind does not use are empty (`cond` is `Cond.any()` for `NEXT`)."""

    # Store `value` under `key`, with an optional time to live counted from
    # the commit.
    comptime PUT: UInt8 = 0
    # Remove `key` (removing an absent key under `Cond.any()` changes
    # nothing).
    comptime DELETE: UInt8 = 1
    # Change nothing; fail the transaction unless `key` meets `cond`.
    comptime CHECK: UInt8 = 2
    # Increment the named counter and return its new value in
    # `Commit.counters`.
    comptime NEXT: UInt8 = 3

    # Which operation this is.
    var kind: UInt8
    # The key; the counter's name for `NEXT`.
    var key: String
    # The bytes to store (`PUT`); empty otherwise.
    var value: List[UInt8]
    # How long the store's clock keeps the key, in nanoseconds (`PUT`).
    var ttl_ns: Optional[UInt64]
    # The precondition on the key; `Cond.any()` for `NEXT`.
    var cond: Cond

    def __init__(
        out self,
        kind: UInt8,
        var key: String,
        var value: List[UInt8],
        ttl_ns: Optional[UInt64],
        cond: Cond,
    ):
        self.kind = kind
        self.key = key^
        self.value = value^
        self.ttl_ns = ttl_ns
        self.cond = cond

    @staticmethod
    def put(
        var key: String,
        var value: List[UInt8],
        ttl_ns: Optional[UInt64],
        cond: Cond,
    ) -> Op:
        """A put of `value` under `key`, expiring `ttl_ns` after the commit
        when given."""
        return Op(Op.PUT, key^, value^, ttl_ns, cond)

    @staticmethod
    def delete(var key: String, cond: Cond) -> Op:
        """A delete of `key`."""
        return Op(Op.DELETE, key^, List[UInt8](), Optional[UInt64](), cond)

    @staticmethod
    def check(var key: String, cond: Cond) -> Op:
        """A precondition on `key`, writing nothing."""
        return Op(Op.CHECK, key^, List[UInt8](), Optional[UInt64](), cond)

    @staticmethod
    def next(var counter: String) -> Op:
        """An increment of the counter named `counter`."""
        return Op(
            Op.NEXT,
            counter^,
            List[UInt8](),
            Optional[UInt64](),
            Cond.any(),
        )

    def is_put(self) -> Bool:
        """Whether this is a put."""
        return self.kind == Op.PUT

    def is_delete(self) -> Bool:
        """Whether this is a delete."""
        return self.kind == Op.DELETE

    def is_check(self) -> Bool:
        """Whether this is a check."""
        return self.kind == Op.CHECK

    def is_next(self) -> Bool:
        """Whether this is an increment of a counter."""
        return self.kind == Op.NEXT

    def has_cond(self) -> Bool:
        """Whether the operation has a key and a precondition (Rust's
        `key_cond().is_some()`): every kind but `NEXT`."""
        return self.kind != Op.NEXT

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.key == other.key
            and self.value == other.value
            and self.ttl_ns == other.ttl_ns
            and self.cond == other.cond
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Debug` form, `Put { key: "k", value: [1], ttl:
        None, cond: Any }`, `Delete { .. }`, `Check { .. }` or `Next {
        counter: "c" }`."""
        if self.kind == Op.PUT:
            writer.write(
                "Put { key: ",
                debug_quoted(self.key),
                ", value: ",
                debug_bytes(self.value),
                ", ttl: ",
            )
            _write_ttl(writer, self.ttl_ns)
            writer.write(", cond: ", self.cond, " }")
        elif self.kind == Op.DELETE:
            writer.write(
                "Delete { key: ",
                debug_quoted(self.key),
                ", cond: ",
                self.cond,
                " }",
            )
        elif self.kind == Op.CHECK:
            writer.write(
                "Check { key: ",
                debug_quoted(self.key),
                ", cond: ",
                self.cond,
                " }",
            )
        else:
            writer.write("Next { counter: ", debug_quoted(self.key), " }")


def _bytes_of(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


struct Txn(Copyable, Movable, Equatable, Writable):
    """Operations that commit together or not at all. Every precondition is
    judged against the store as it was before the transaction; the operations
    then apply in order. Each builder method takes the transaction and returns
    it with the operation added."""

    # The operations, in order.
    var ops: List[Op]

    def __init__(out self):
        """An empty transaction."""
        self.ops = List[Op]()

    def put(
        var self, var key: String, var value: List[UInt8], cond: Cond
    ) -> Txn:
        """Adds a put with no time to live."""
        self.ops.append(Op.put(key^, value^, Optional[UInt64](), cond))
        return self^

    def put(var self, var key: String, value: String, cond: Cond) -> Txn:
        """Adds a put of the UTF-8 bytes of `value` with no time to live."""
        self.ops.append(
            Op.put(key^, _bytes_of(value), Optional[UInt64](), cond)
        )
        return self^

    def put_ttl(
        var self,
        var key: String,
        var value: List[UInt8],
        ttl_ns: UInt64,
        cond: Cond,
    ) -> Txn:
        """Adds a put whose key the store's clock expires `ttl_ns`
        nanoseconds after the commit."""
        self.ops.append(Op.put(key^, value^, Optional[UInt64](ttl_ns), cond))
        return self^

    def put_ttl(
        var self, var key: String, value: String, ttl_ns: UInt64, cond: Cond
    ) -> Txn:
        """Adds a put of the UTF-8 bytes of `value` whose key the store's
        clock expires `ttl_ns` nanoseconds after the commit."""
        self.ops.append(
            Op.put(key^, _bytes_of(value), Optional[UInt64](ttl_ns), cond)
        )
        return self^

    def delete(var self, var key: String, cond: Cond) -> Txn:
        """Adds a delete."""
        self.ops.append(Op.delete(key^, cond))
        return self^

    def check(var self, var key: String, cond: Cond) -> Txn:
        """Adds a precondition on a key the transaction does not write."""
        self.ops.append(Op.check(key^, cond))
        return self^

    def next(var self, var counter: String) -> Txn:
        """Adds an increment of a counter."""
        self.ops.append(Op.next(counter^))
        return self^

    def change_count(self) -> UInt64:
        """How many operations can write a feed row (puts and deletes)."""
        var n = UInt64(0)
        for i in range(len(self.ops)):
            if self.ops[i].is_put() or self.ops[i].is_delete():
                n += 1
        return n

    def __eq__(self, other: Self) -> Bool:
        return self.ops == other.ops

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Txn { ops: [<op>, ..] }`."""
        writer.write("Txn { ops: [")
        for i in range(len(self.ops)):
            if i > 0:
                writer.write(", ")
            writer.write(self.ops[i])
        writer.write("] }")


def _write_counters(mut writer: Some[Writer], counters: List[UInt64]):
    """Writes `[1, 2]`."""
    writer.write("[")
    for i in range(len(counters)):
        if i > 0:
            writer.write(", ")
        writer.write(counters[i])
    writer.write("]")


@fieldwise_init
struct Commit(Copyable, Movable, Equatable, Writable):
    """A committed transaction, durable when this is returned."""

    # The highest revision the transaction wrote, or the store's head when it
    # wrote no row.
    var revision: Revision
    # The new value of each `Op.NEXT`, in operation order.
    var counters: List[UInt64]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.revision == other.revision
            and self.counters == other.counters
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Commit { revision: Revision(<n>), counters: [..] }`."""
        writer.write("Commit { revision: ", self.revision, ", counters: ")
        _write_counters(writer, self.counters)
        writer.write(" }")


@fieldwise_init
struct Conflict(Copyable, Movable, Equatable, Writable):
    """A transaction that did not apply because a precondition failed.
    Nothing was written."""

    # Which operation of the transaction.
    var index: Int
    # The key it named.
    var key: String

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index and self.key == other.key

    def write_to(self, mut writer: Some[Writer]):
        """Writes `operation <index> on <key quoted> failed its
        precondition`."""
        writer.write(
            "operation ",
            self.index,
            " on ",
            debug_quoted(self.key),
            " failed its precondition",
        )


struct Outcome(Copyable, Movable, Equatable, Writable):
    """What a transaction came to: a `Commit` or, when a precondition failed,
    a `Conflict` (Rust's `Result<Commit, Conflict>`). Build one with
    `Outcome.ok` or `Outcome.err`."""

    var _ok: Bool
    # The commit of `ok`; empty for `err`.
    var _commit: Commit
    # The conflict of `err`; empty for `ok`.
    var _conflict: Conflict

    def __init__(out self, ok: Bool, var commit: Commit, var conflict: Conflict):
        self._ok = ok
        self._commit = commit^
        self._conflict = conflict^

    @staticmethod
    def ok(var commit: Commit) -> Outcome:
        """The transaction committed."""
        return Outcome(True, commit^, Conflict(0, String()))

    @staticmethod
    def err(var conflict: Conflict) -> Outcome:
        """The transaction did not apply: a precondition failed."""
        return Outcome(
            False, Commit(Revision.ZERO, List[UInt64]()), conflict^
        )

    def is_ok(self) -> Bool:
        """Whether the transaction committed."""
        return self._ok

    def is_err(self) -> Bool:
        """Whether a precondition failed."""
        return not self._ok

    def commit(self) -> Commit:
        """A copy of the commit; aborts when the outcome is a conflict (the
        caller checked `is_ok`)."""
        if not self._ok:
            abort("Outcome.commit called on a conflict")
        return self._commit.copy()

    def conflict(self) -> Conflict:
        """A copy of the conflict; aborts when the outcome is a commit (the
        caller checked `is_err`)."""
        if self._ok:
            abort("Outcome.conflict called on a commit")
        return self._conflict.copy()

    def __eq__(self, other: Self) -> Bool:
        if self._ok != other._ok:
            return False
        if self._ok:
            return self._commit == other._commit
        return self._conflict == other._conflict

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Ok(<commit>)` or `Err(<the conflict text>)`."""
        if self._ok:
            writer.write("Ok(", self._commit, ")")
        else:
            writer.write("Err(", self._conflict, ")")


struct StoreError(Copyable, Movable, Equatable, Writable):
    """The store itself failed (as opposed to a `Conflict`, which is an
    answer). `kind` is `StoreError.FAILED`, `DISCONNECTED`, `UNAVAILABLE` or
    `STALE_CURSOR`. It writes the Rust `Display` text."""

    # The backend could not complete the call; the message says why.
    comptime FAILED: UInt8 = 0
    # The connection to the store was gone, and so was the one new connection
    # the call was run again on (or the call was a transaction already under
    # way, which is not run again). A later call can succeed once the store is
    # back. A read wrote nothing. A write wrote nothing unless the connection
    # was lost at its commit, when whether the commit happened is not known: a
    # caller that writes again guards the write with its preconditions.
    comptime DISCONNECTED: UInt8 = 1
    # The store is up but too busy to take the call now: no connection came
    # free in time, or the server ended a statement that waited past its limit
    # for a lock. Nothing was written, and a later call can succeed; a caller
    # answers its own caller with a retryable status.
    comptime UNAVAILABLE: UInt8 = 2
    # A feed read began at a revision the feed has been trimmed past, so rows
    # between `after` and `floor` are gone and a poller resuming there would
    # miss them. Only `Store.changes` returns it, and only to a cursor below
    # the floor; the poller starts again from `floor`.
    comptime STALE_CURSOR: UInt8 = 3

    # Which failure this is.
    var kind: UInt8
    # What the backend or client said (not used by `STALE_CURSOR`).
    var message: String
    # The revision the read asked to resume after (`STALE_CURSOR`).
    var after: Revision
    # The highest revision a trim has removed through: the lowest cursor the
    # feed can still serve (`STALE_CURSOR`).
    var floor: Revision

    def __init__(
        out self,
        kind: UInt8,
        var message: String,
        after: Revision,
        floor: Revision,
    ):
        self.kind = kind
        self.message = message^
        self.after = after
        self.floor = floor

    @staticmethod
    def failed(message: String) -> StoreError:
        """The backend failed: `state store failure: <message>`."""
        return StoreError(
            StoreError.FAILED, message.copy(), Revision.ZERO, Revision.ZERO
        )

    @staticmethod
    def disconnected(message: String) -> StoreError:
        """The connection was lost: `state store connection lost:
        <message>`."""
        return StoreError(
            StoreError.DISCONNECTED,
            message.copy(),
            Revision.ZERO,
            Revision.ZERO,
        )

    @staticmethod
    def unavailable(message: String) -> StoreError:
        """The store is too busy: `state store busy: <message>`."""
        return StoreError(
            StoreError.UNAVAILABLE,
            message.copy(),
            Revision.ZERO,
            Revision.ZERO,
        )

    @staticmethod
    def stale_cursor(after: Revision, floor: Revision) -> StoreError:
        """A feed read after `after` when the feed is trimmed through
        `floor`."""
        return StoreError(StoreError.STALE_CURSOR, String(), after, floor)

    def is_failed(self) -> Bool:
        """Whether this is `FAILED`."""
        return self.kind == StoreError.FAILED

    def is_disconnected(self) -> Bool:
        """Whether this is `DISCONNECTED`."""
        return self.kind == StoreError.DISCONNECTED

    def is_unavailable(self) -> Bool:
        """Whether this is `UNAVAILABLE`."""
        return self.kind == StoreError.UNAVAILABLE

    def is_stale_cursor(self) -> Bool:
        """Whether this is `STALE_CURSOR`."""
        return self.kind == StoreError.STALE_CURSOR

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.message == other.message
            and self.after == other.after
            and self.floor == other.floor
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Display` text of the failure."""
        if self.kind == StoreError.FAILED:
            writer.write("state store failure: ", self.message)
        elif self.kind == StoreError.DISCONNECTED:
            writer.write("state store connection lost: ", self.message)
        elif self.kind == StoreError.UNAVAILABLE:
            writer.write("state store busy: ", self.message)
        else:
            writer.write(
                "the change feed was trimmed through revision ",
                self.floor.n,
                ": a read after ",
                self.after.n,
                " would miss rows",
            )


# The tags of `Event`.
comptime _EVENT_PUT: UInt8 = 0
comptime _EVENT_DELETE: UInt8 = 1
comptime _EVENT_EXPIRE: UInt8 = 2


struct Event(Copyable, Movable, Equatable, Writable):
    """What happened to a key: `Event.put(value)` (written with this value),
    `Event.delete()` or `Event.expire()` (the store's clock expired it)."""

    var _tag: UInt8
    # The bytes of a put; empty otherwise.
    var _value: List[UInt8]

    def __init__(out self, tag: UInt8, var value: List[UInt8]):
        self._tag = tag
        self._value = value^

    @staticmethod
    def put(var value: List[UInt8]) -> Event:
        """The key was written with `value`."""
        return Event(_EVENT_PUT, value^)

    @staticmethod
    def delete() -> Event:
        """The key was deleted."""
        return Event(_EVENT_DELETE, List[UInt8]())

    @staticmethod
    def expire() -> Event:
        """The store's clock expired the key."""
        return Event(_EVENT_EXPIRE, List[UInt8]())

    def is_put(self) -> Bool:
        """Whether this is a put."""
        return self._tag == _EVENT_PUT

    def is_delete(self) -> Bool:
        """Whether this is a delete."""
        return self._tag == _EVENT_DELETE

    def is_expire(self) -> Bool:
        """Whether this is an expiry."""
        return self._tag == _EVENT_EXPIRE

    def value(self) -> List[UInt8]:
        """The put's bytes; empty for the other events."""
        return self._value.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self._value == other._value

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Put([..])`, `Delete` or `Expire`."""
        if self._tag == _EVENT_PUT:
            writer.write("Put(", debug_bytes(self._value), ")")
        elif self._tag == _EVENT_DELETE:
            writer.write("Delete")
        else:
            writer.write("Expire")


@fieldwise_init
struct Change(Copyable, Movable, Equatable, Writable):
    """One row of the change feed."""

    # The row's position; the feed is ordered by it.
    var revision: Revision
    # The key changed.
    var key: String
    # What happened.
    var event: Event

    def __eq__(self, other: Self) -> Bool:
        return (
            self.revision == other.revision
            and self.key == other.key
            and self.event == other.event
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Change { revision: Revision(<n>), key: "k", event: .. }`."""
        writer.write(
            "Change { revision: ",
            self.revision,
            ", key: ",
            debug_quoted(self.key),
            ", event: ",
            self.event,
            " }",
        )


@fieldwise_init
struct Changes(Copyable, Movable, Equatable, Writable):
    """A page of the change feed."""

    # Rows after the requested revision, in revision order.
    var rows: List[Change]
    # Where to resume: pass it as `after` to the next call. It never passes a
    # revision that can still commit, so a poller that resumes from it skips
    # no row.
    var cursor: Revision

    def __eq__(self, other: Self) -> Bool:
        return self.rows == other.rows and self.cursor == other.cursor

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Changes { rows: [..], cursor: Revision(<n>) }`."""
        writer.write("Changes { rows: [")
        for i in range(len(self.rows)):
            if i > 0:
                writer.write(", ")
            writer.write(self.rows[i])
        writer.write("], cursor: ", self.cursor, " }")


@fieldwise_init
struct CommitStats(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Writable
):
    """Counts a backend keeps so group commit can be observed."""

    # Transactions committed.
    var txns: UInt64
    # Durable syncs (fsyncs) performed.
    var syncs: UInt64

    def __eq__(self, other: Self) -> Bool:
        return self.txns == other.txns and self.syncs == other.syncs

    def write_to(self, mut writer: Some[Writer]):
        """Writes `CommitStats { txns: <n>, syncs: <n> }`."""
        writer.write(
            "CommitStats { txns: ", self.txns, ", syncs: ", self.syncs, " }"
        )


@fieldwise_init
struct Notice(Copyable, Movable, Equatable, Writable):
    """A notice of a write, sent to the processes that listen to the store
    (`Store.notify`): the channel it is sent on and the text it carries (empty
    when the channel says all there is to say). Postgres limits a payload to
    8000 bytes; a longer one is not sent."""

    # The channel: the listeners of this name hear it.
    var channel: String
    # What the notice carries.
    var payload: String

    def __eq__(self, other: Self) -> Bool:
        return self.channel == other.channel and self.payload == other.payload

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Notice { channel: "c", payload: "p" }`."""
        writer.write(
            "Notice { channel: ",
            debug_quoted(self.channel),
            ", payload: ",
            debug_quoted(self.payload),
            " }",
        )
