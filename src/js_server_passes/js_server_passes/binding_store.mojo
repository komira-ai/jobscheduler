# =============================================================================
# binding_store.mojo: the host bindings the server keeps, in a file beside the
# state file or in the state store, and the scan of the bindings the store holds.
#
# The port of crates/js-lease-server/src/agent_state.rs (`Entry`, `Stored`,
# `Skew`, `Held`, `BindingStore`, `load`, `render`), of
# crates/js-lease-server/src/agent_state_scan.rs (`scan_stored`) and of the
# parts of crates/js-lease-server/src/host_keys.rs they use (`BINDINGS`,
# `commit_one`, `scan`, `decode`, `encode`).
#
# A binding holds which credential and instance a host id was bound to when the
# host was admitted, and the taint and the cordon the registry keeps for it, so
# a restart does not make a tainted host clean. In the file the bindings are one
# TOML document (`version`, then a `[[host]]` table for each); in the store each
# is the JSON object at `hosts/binding/<host id>`, whose fields the build does
# not know are kept and written back. Every write of a binding to the store is
# conditional on the version of the row this server last read or wrote, so a row
# another server wrote in between is never overwritten. A cordon end the store
# holds is on the store's clock, the registry's on the server's: `Skew` moves
# one onto the other.
#
# Differences from the Rust code:
# - The store is an `ArcPointer[S]` the `BindingStore[S, C]` is generic over; a
#   store over the file has no store (`S` is then any store type the caller
#   names). The server's clock is the type parameter `C`.
# - A call is one blocking call: there is no lock around `Held`, whose methods
#   take `mut self`.
# - The file is written through komira's `write_file_atomic` (a temporary file
#   renamed over it, the directory synced); it is made with the process's
#   default mode, not owner-only, and read without a check of its owner and mode.
#   The TOML text is written by hand, since komira's writer does not write an
#   array of tables.
# - `import` (the first start over an empty store imports the file), `forget`,
#   `commit`, `end_taint` and the store's agent-clear path are not part of this
#   port: nothing in the passes reads them.
# - A failure is a `BindingError` carrying the text Rust's `io::Error` or
#   `String` carries; a commit the store refused for a key's condition carries
#   the key (`refused_key`).
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_jobs._log import LogField, LogLevel, LogSink
from js_registry import Binding
from js_registry.credential import Credential
from js_registry.ordered import OrderedMap, set_contains, set_insert, set_remove
from js_state import Cond, Outcome, Revision, Store, Txn, Version, Versioned
from js_state import Entry as StoreEntry
from js_types import HostId
from js_wire import Taint

from .binding_file import render, replace
from .binding_value import BINDINGS, BindingError, ExtraField, Skew, Stored, decode, key_of, stored_value

# --- the writes ------------------------------------------------------------------


struct KeyWrite(Copyable, Movable):
    """One write of a commit: the key, the value to put or none to delete it,
    and the condition the key must meet."""

    var key: String
    var value: Optional[List[UInt8]]
    var cond: Cond

    def __init__(out self, var key: String, var value: Optional[List[UInt8]], cond: Cond):
        self.key = key^
        self.value = value^
        self.cond = cond


def commit_one[S: Store](store: S, write: KeyWrite) raises BindingError -> Revision:
    """Commits `write` alone, and answers its revision, which is the version of
    the row it wrote. A write the store refused for the key's condition raises a
    `BindingError` that names the key (`refused_key`)."""
    var txn = Txn()
    if write.value:
        txn = txn^.put(write.key.copy(), write.value.value().copy(), write.cond)
    else:
        txn = txn^.delete(write.key.copy(), write.cond)
    var outcome: Outcome
    try:
        outcome = store.txn(txn^)
    except e:
        raise BindingError(String(e))
    if outcome.is_err():
        var refused = BindingError("the store refused the write of " + outcome.conflict().key)
        refused.refused_key = Optional[String](outcome.conflict().key.copy())
        raise refused^
    return outcome.commit().revision


def scan[S: Store](store: S, prefix: String) raises BindingError -> List[Tuple[String, List[UInt8], Version]]:
    """Every key under `prefix`, as what follows the prefix, with its value and
    its version."""
    var rows: List[StoreEntry]
    try:
        rows = store.scan_prefix(prefix)
    except e:
        raise BindingError(String(e))
    var out = List[Tuple[String, List[UInt8], Version]]()
    for row in rows:
        var name = String(row.key[byte = prefix.byte_length() :])
        out.append((name^, row.row.value.copy(), row.row.version))
    return out^


struct Row(Copyable, Movable):
    """A row of the store as it was read: the binding on the store's clock, the
    fields this build does not know, and the version."""

    var binding: Binding
    var extra: List[ExtraField]
    var version: Version

    def __init__(out self, var binding: Binding, var extra: List[ExtraField], version: Version):
        self.binding = binding^
        self.extra = extra^
        self.version = version


def fetch[S: Store](store: S, host: HostId) raises BindingError -> Optional[Row]:
    """The row of `host`'s key as the store holds it now; none when the key is
    absent. Raises when the store could not be read, or its value is not a
    binding."""
    var name = key_of(host)
    var found: Optional[Versioned]
    try:
        found = store.get(name)
    except e:
        raise BindingError(String(e))
    if not found:
        return Optional[Row]()
    var stored = decode(name, found.value().value)
    try:
        var made = stored.into_binding(String(host.as_str()))
        return Optional[Row](Row(made[1].copy(), made[2].copy(), found.value().version))
    except e:
        raise BindingError(name + ": " + e.message)


trait HostServed:
    """Whether a server may still serve a host by its session row."""

    def served(self, host: HostId) -> Bool:
        """Whether a server serves `host`."""
        ...


struct NoneServed(HostServed, Copyable, Movable):
    """No host is served by another server."""

    def __init__(out self):
        """The answer of a server without the job tables."""
        pass

    def served(self, host: HostId) -> Bool:
        """Never."""
        return False


struct Pending(Copyable, Movable):
    """One host's write of a save, with the binding it leaves (none for a
    delete)."""

    var host: HostId
    var after: Optional[Binding]
    var write: KeyWrite

    def __init__(out self, var host: HostId, var after: Optional[Binding], var write: KeyWrite):
        self.host = host^
        self.after = after^
        self.write = write^


struct Held(Movable):
    """The bindings the file or the store holds, the fields of each stored
    value that this build does not know, the version of each row, and the hosts
    this server's registry has held a binding of.

    Over a store other servers share, a binding this server read but whose host
    its registry never held (a host that says hello to another server) is not
    this server's to delete: a save deletes only the binding of a host its
    registry held and then let go of.

    Every write of a row is conditional on `versions`: a host with no version is
    written at `Cond.absent()`, so a row that is there refuses the write, and the
    refusal reads it again. The bindings held are on this server's clock; `skew`
    is the store's clock less this server's as last read."""

    var bindings: OrderedMap[HostId, Binding]
    var extra: OrderedMap[HostId, List[ExtraField]]
    var versions: OrderedMap[HostId, Version]
    var held: List[HostId]
    var skew: Skew

    def __init__(out self):
        """Nothing held, at no skew."""
        self.bindings = OrderedMap[HostId, Binding]()
        self.extra = OrderedMap[HostId, List[ExtraField]]()
        self.versions = OrderedMap[HostId, Version]()
        self.held = List[HostId]()
        self.skew = Skew(0)

    def cond(self, host: HostId) -> Cond:
        """The condition a write of `host`'s row is made at: the version this
        server holds for it, or that the row is absent."""
        var version = self.versions.get(host)
        if version:
            return Cond.version(version.value())
        return Cond.absent()

    def write(self, host: HostId, binding: Optional[Binding]) raises BindingError -> KeyWrite:
        """The write that makes the store hold `binding` for `host`, or no
        binding, its cordon end put on the store's clock, at the version held
        for the row."""
        var extra = self.extra.get(host)
        var kept = List[ExtraField]()
        if extra:
            kept = extra.value().copy()
        var value = Optional[List[UInt8]]()
        if binding:
            var on_store = self.skew.to_store(binding.value().copy())
            value = Optional[List[UInt8]](stored_value(on_store, kept))
        return KeyWrite(key_of(host), value^, self.cond(host))

    def writes_to(self, bindings: OrderedMap[HostId, Binding]) raises BindingError -> List[Pending]:
        """The writes that make the store hold `bindings`, the registry's,
        instead of these: a delete for each host the registry held before and
        holds no more, then a put for each binding that differs."""
        var out = List[Pending]()
        for host in self.held:
            if not bindings.contains(host):
                out.append(Pending(host.copy(), Optional[Binding](), self.write(host, Optional[Binding]())))
        for i in range(len(bindings)):
            var host = bindings.key_at(i)
            var binding = bindings.value_at(i)
            var before = self.bindings.get(host)
            if before and before.value() == binding:
                continue
            out.append(
                Pending(host.copy(), Optional[Binding](binding.copy()), self.write(host, Optional[Binding](binding.copy())))
            )
        return out^

    def hold(mut self, host: HostId, binding: Optional[Binding]):
        """Holds `binding` for `host` as the registry's, or no binding and
        nothing kept for it. The version of the row is no longer known to be
        what it was: the caller that knows it holds it after."""
        _ = self.versions.remove(host)
        if binding:
            self.bindings.insert(host.copy(), binding.value().copy())
            _ = set_insert(self.held, host.copy())
        else:
            _ = self.bindings.remove(host)
            _ = self.extra.remove(host)
            _ = set_remove(self.held, host)

    def wrote(mut self, host: HostId, binding: Optional[Binding], revision: Revision):
        """Holds `binding` as what the store holds for `host` and the registry
        holds as well, written by a commit of that one row at `revision`, or no
        binding and nothing kept for it."""
        self.hold(host, binding)
        if binding:
            self.versions.insert(host.copy(), Version(revision.n))

    def remember(mut self, host: HostId, binding: Binding):
        """Holds `binding` as what the store holds for `host`, written with
        other rows by one commit, so that the version of its row is not known,
        without taking the host for one the registry held."""
        self.bindings.insert(host.copy(), binding.copy())
        _ = self.versions.remove(host)

    def saw(mut self, host: HostId, var row: Optional[Row]) -> Optional[Binding]:
        """Holds `row`, which a read of the host's key found (none when the key
        is absent), as what the store holds for `host`, with its fields and
        version, and answers the binding on this server's clock. What the
        registry held of `host` is not changed."""
        if not row:
            # Another server dropped it since it was read: what was read is not
            # what the store holds, so a change puts the binding again (at
            # `Cond.absent()`) rather than taking it for stored.
            _ = self.bindings.remove(host)
            _ = self.extra.remove(host)
            _ = self.versions.remove(host)
            return Optional[Binding]()
        var read = row.take()
        var binding = self.skew.to_server(read.binding.copy())
        self.bindings.insert(host.copy(), binding.copy())
        self.extra.insert(host.copy(), read.extra.copy())
        self.versions.insert(host.copy(), read.version)
        return Optional[Binding](binding^)

    def save_each[
        S: Store, F: HostServed
    ](
        mut self, store: S, bindings: OrderedMap[HostId, Binding], served: F
    ) raises BindingError -> List[Tuple[HostId, Binding]]:
        """Commits the writes that make the store hold `bindings`, the
        registry's, one transaction for each host, and holds what each left. A
        write that loses the version of its row (another server wrote it since
        this one read it) is not made: the row is read again and held as it is,
        and answered with the binding it holds, so the caller can take a taint
        of it into the registry. A delete that loses leaves the row to the
        server that wrote it and the host is no longer one this server held. The
        other hosts are written all the same. Raises when the store failed: the
        hosts written before it stay written and held, and the rest are left to
        the next save."""
        var pending = self.writes_to(bindings)
        for i in range(len(bindings)):
            _ = set_insert(self.held, bindings.key_at(i))
        var lost = List[Tuple[HostId, Binding]]()
        for item in pending:
            # A host this registry let go of that a server still serves (its
            # session row is there) keeps its binding: the row is left to that
            # server, and is not this one's.
            if not item.after and served.served(item.host):
                self.hold(item.host, Optional[Binding]())
                continue
            try:
                var revision = commit_one(store, item.write)
                self.wrote(item.host, item.after, revision)
            except e:
                if not e.refused_key:
                    raise e^
                if not item.after:
                    _ = set_remove(self.held, item.host)
                var row = fetch(store, item.host)
                var seen = self.saw(item.host, row^)
                if seen:
                    lost.append((item.host.copy(), seen.value().copy()))
        return lost^


struct Change(Copyable, Movable):
    """One host's binding as a commit is to leave it, worked out before the
    commit, with the write that commits it: nothing in file mode (the save after
    it writes the file) and nothing when the store holds `after` already."""

    var host: HostId
    var after: Binding
    var writes: List[KeyWrite]

    def __init__(out self, var host: HostId, var after: Binding, var writes: List[KeyWrite]):
        self.host = host^
        self.after = after^
        self.writes = writes^




# --- the store -----------------------------------------------------------------


struct BindingStore[S: Store, C: Clock & Copyable](Movable):
    """Writes the bindings when they differ from what the file or the store
    holds. With a store the keys are `hosts/binding/<host id>`; without one the
    bindings are the file at `path`."""

    var store: Optional[ArcPointer[Self.S]]
    """The state store; none for a server that keeps its bindings in a file."""
    var clock: Self.C
    """This server's clock, which the bindings in memory are on."""
    var path: String
    """The file of a server with no store."""
    var written: Held
    """What the file or the store holds."""

    def __init__(out self, var path: String, var current: OrderedMap[HostId, Binding], var clock: Self.C):
        """A store over the file at `path`, which holds `current` (what `load`
        read)."""
        self.store = Optional[ArcPointer[Self.S]]()
        self.clock = clock^
        self.path = path^
        self.written = Held()
        self.written.bindings = current^

    def __init__(out self, var store: ArcPointer[Self.S], var clock: Self.C, var held: Held):
        """A store over `store` that holds the bindings of `held`."""
        self.store = Optional[ArcPointer[Self.S]](store^)
        self.clock = clock^
        self.path = String()
        self.written = held^

    @staticmethod
    def in_store(
        var store: ArcPointer[Self.S], var clock: Self.C
    ) raises BindingError -> Self:
        """A store over `store` that holds the bindings under `hosts/binding/`,
        read once at start, each put on `clock` (this server's); they are
        `written.bindings`. A value that cannot be read as written is a refusal,
        as a damaged file is. Raises when the store could not be read (its clock
        included), or a value is not a binding (the reason names its key)."""
        var skew = Skew.read(store[], clock.now_ns() // 1_000_000)
        var held = Held()
        held.skew = skew
        for row in scan(store[], String(BINDINGS)):
            var named = String(BINDINGS) + row[0]
            var stored = decode(named, row[1])
            try:
                var made = stored.into_binding(row[0])
                held.extra.insert(made[0].copy(), made[2].copy())
                held.versions.insert(made[0].copy(), row[2])
                held.bindings.insert(made[0].copy(), skew.to_server(made[1].copy()))
            except e:
                raise BindingError(named + ": " + e.message)
        return Self(store^, clock^, held^)

    def in_file(self) -> Bool:
        """Whether the bindings are kept in the file (no store setting)."""
        return not self.store

    def measure(mut self) raises BindingError:
        """Reads the store's clock less this server's, which the writes made
        from here on put cordon ends on the store's clock by; nothing in file
        mode. Raises when the store could not read its clock: the skew read
        before stands, and the caller writes nothing."""
        if not self.store:
            return
        self.written.skew = Skew.read(self.store.value()[], self.clock.now_ns() // 1_000_000)

    def stored(mut self, host: HostId) raises BindingError -> Optional[Binding]:
        """The binding the store holds for `host` now, read by its key, which
        is also held from here on as what the store holds, with the version of
        the row (so a change made after it is conditional on that version). None
        when the store holds none, and in file mode: the file is the one
        server's, and its bindings are those read at start. Raises when the
        store could not be read, or its value is not a binding."""
        if not self.store:
            return Optional[Binding]()
        self.measure()
        var row = fetch(self.store.value()[], host)
        return self.written.saw(host, row^)

    def save[
        F: HostServed
    ](
        mut self, current: OrderedMap[HostId, Binding], served: F
    ) raises BindingError -> List[Tuple[HostId, Binding]]:
        """Makes the file or the store hold `current` (the registry's
        bindings). Nothing is written when they hold it already; a failed write
        leaves them as they were and is retried by the next call, which finds
        the bindings still different.

        The file is the one server's, and holds exactly `current`. The store is
        written one host at a time, each at the version of its row this server
        holds: a put for each binding that changed, and a delete for each host
        the registry held and let go of; a binding of a host the registry never
        held is another server's and is left as it is (`Held`). A write that
        loses its version to another server's is not made, and the row is read
        again: the answer is the binding of each such row that holds one, for
        the caller to take what another server stored (a taint) into the
        registry. Raises when the file or the store could not be written, or a
        row could not be read again."""
        self.measure()
        if not self.store:
            if _same(self.written.bindings, current):
                return List[Tuple[HostId, Binding]]()
            replace(self.path, render(current))
            self.written.bindings = current.copy()
            return List[Tuple[HostId, Binding]]()
        return self.written.save_each(self.store.value()[], current, served)

    def restore(mut self, bindings: OrderedMap[HostId, Binding]) raises BindingError:
        """Makes the file or the store hold `bindings`, the bindings a start
        read with the taints it put back on them, before the registry holds any
        of them. The file is written whole, as `save` writes it. In the store
        only the bindings that differ from what it holds are put, in one
        transaction, each at the version the start read for its row, and nothing
        is deleted or held as the registry's: a host whose binding is not the
        registry's yet may be served by another server over the same store. The
        version of a row it wrote is not known after, so the next write of it
        reads the row first. Raises when the file or the store could not be
        written, or another server wrote a row since the start read it (the
        write is not made over it): nothing is written, and the start is
        refused."""
        if not self.store:
            _ = self.save(bindings, NoneServed())
            return
        var txn = Txn()
        var changed = List[Tuple[HostId, Binding]]()
        for i in range(len(bindings)):
            var host = bindings.key_at(i)
            var binding = bindings.value_at(i)
            var before = self.written.bindings.get(host)
            if before and before.value() == binding:
                continue
            var write = self.written.write(host, Optional[Binding](binding.copy()))
            txn = txn^.put(write.key.copy(), write.value.value().copy(), write.cond)
            changed.append((host^, binding^))
        if len(changed) > 0:
            var outcome: Outcome
            try:
                outcome = self.store.value()[].txn(txn^)
            except e:
                raise BindingError(String(e))
            if outcome.is_err():
                var refused = BindingError("the store refused the write of " + outcome.conflict().key)
                refused.refused_key = Optional[String](outcome.conflict().key.copy())
                raise refused^
        for item in changed:
            self.written.remember(item[0], item[1])

    def change(self, host: HostId, var after: Binding) raises BindingError -> Change:
        """The change that makes `host`'s binding `after`. Its writes are empty
        in file mode and when the store holds `after` already; otherwise they
        put `after` at the version of the row this server holds (`Held`)."""
        var before = self.written.bindings.get(host)
        var writes = List[KeyWrite]()
        if self.store and not (before and before.value() == after):
            writes.append(self.written.write(host, Optional[Binding](after.copy())))
        return Change(host.copy(), after^, writes^)

    def commit_taint(
        self, change: Change, expected: Optional[Taint]
    ) raises BindingError -> Optional[Revision]:
        """Commits `change`, which changes the host's taint, only when the
        store still holds the binding with the taint `expected` (the taint this
        server's registry holds for the host) and the binding is as it was read:
        the write is conditional on the version just read, so a write of another
        server between the read and the commit is refused, and a taint another
        server reported or cleared is never overwritten by a report or a clear
        made on what this server saw before. Answers the revision of the commit,
        the version of the binding written. Nothing in file mode (the one server
        is the file's only writer), and nothing to commit is a success with no
        revision. Raises when the store failed or refused the write, or holds a
        different taint than `expected`: nothing was written."""
        if not self.store or len(change.writes) == 0:
            return Optional[Revision]()
        var name = change.writes[0].key.copy()
        var found: Optional[Versioned]
        try:
            found = self.store.value()[].get(name)
        except e:
            raise BindingError(String(e))
        if not found:
            raise BindingError(name + " is not in the store")
        var stored = decode(name, found.value().value)
        var made: Tuple[HostId, Binding, List[ExtraField]]
        try:
            made = stored.into_binding(String(change.host.as_str()))
        except e:
            raise BindingError(e.message)
        if not _same_taint(made[1].taint(), expected):
            raise BindingError(name + " holds another taint than this server's: another server changed it")
        # A change that sets a taint is a put, so there is a value.
        var value = List[UInt8]()
        if change.writes[0].value:
            value = change.writes[0].value.value().copy()
        var txn = Txn().put(name.copy(), value^, Cond.version(found.value().version))
        var outcome: Outcome
        try:
            outcome = self.store.value()[].txn(txn^)
        except e:
            raise BindingError(String(e))
        if outcome.is_err():
            var refused = BindingError("the store refused the write of " + outcome.conflict().key)
            refused.refused_key = Optional[String](outcome.conflict().key.copy())
            raise refused^
        return Optional[Revision](outcome.commit().revision)

    def scan_stored(self, log: LogSink) raises BindingError -> Optional[OrderedMap[HostId, Binding]]:
        """Every binding the store holds now, on this server's clock, by host;
        none in file mode, where the registry holds every binding there is. A
        value that cannot be read as a binding is logged and left out: the
        placement transaction reads the row itself and refuses a host whose
        binding it cannot read. Raises when the store could not be scanned."""
        if not self.store:
            return Optional[OrderedMap[HostId, Binding]]()
        return Optional[OrderedMap[HostId, Binding]](scan_stored(self.store.value()[], self.written.skew, log))

    def applied(mut self, change: Change, revision: Optional[Revision]):
        """Holds `change` as the store holds it once its writes are committed at
        `revision`: the binding, and the version of its row, which the next
        write of the host is conditional on. Nothing in file mode, where what
        the file holds changes only when `save` writes it."""
        if not self.store:
            return
        var read = self.written.versions.get(change.host)
        self.written.hold(change.host, Optional[Binding](change.after.copy()))
        # A change that wrote leaves its commit's revision as the row's version;
        # one with no write left the row as it was, at the version read.
        var version = read
        if len(change.writes) > 0 and revision:
            version = Optional[Version](Version(revision.value().n))
        if version:
            self.written.versions.insert(change.host.copy(), version.value())


def _same(a: OrderedMap[HostId, Binding], b: OrderedMap[HostId, Binding]) -> Bool:
    """Whether both maps hold the same hosts with the same bindings."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a.key_at(i) != b.key_at(i) or a.value_at(i) != b.value_at(i):
            return False
    return True


def _same_taint(a: Optional[Taint], b: Optional[Taint]) -> Bool:
    """Whether both hold no taint, or the same one field for field."""
    if not a or not b:
        return not a and not b
    var x = a.value().copy()
    var y = b.value().copy()
    return x.reason == y.reason and x.run_id == y.run_id and x.check == y.check


def scan_stored[
    S: Store
](
    store: S, skew: Skew, log: LogSink
) raises BindingError -> OrderedMap[HostId, Binding]:
    """Every binding the store holds now, on this server's clock, by host. A
    value that cannot be read as a binding is logged and left out: the placement
    transaction reads the row itself and refuses a host whose binding it cannot
    read. Raises when the store could not be scanned."""
    var found = OrderedMap[HostId, Binding]()
    for row in scan(store, String(BINDINGS)):
        var named = String(BINDINGS) + row[0]
        try:
            var stored = decode(named, row[1])
            var made = stored.into_binding(row[0])
            found.insert(made[0].copy(), skew.to_server(made[1].copy()))
        except e:
            var fields = List[LogField]()
            fields.append(LogField(String("key"), named.copy()))
            fields.append(LogField(String("error"), e.message.copy()))
            log.say_fields(LogLevel.Warn, "a binding that cannot be read is skipped", fields)
    return found^
