# =============================================================================
# nodes.mojo: the presence table (`node/<host>`, `NodeRecord`): a host's
# session and what its hello and beats left, in the store, so every server that
# shares the store judges a beat on the same row and no server holds a host's
# session of its own (design `multi-instance.md`, section 0 and G15). This
# module is the first half of the port of crates/js-jobs/src/store/nodes.rs:
# the reads, the hello, the beat, the settle and the live listing. The forget
# and retire of a host's row, and what keeps a row from them, are
# `nodes_forget.mojo`.
#
# A hello writes the row at its absence or at the version read, with the next
# epoch; a beat writes it at the version read, guarded by its (epoch,
# sequence). A write that loses its version to another server reads the row
# again and judges the beat or hello afresh. Every time the table holds or
# compares is the store's clock (`Store.now`), read by the call that writes or
# compares it; nothing here reads a system clock.
#
# Differences from the Rust code:
#   - Every public method of `JobStore` is a free function over the store's
#     `_Core` (`core`); `JobStore` forwards to them. Private functions of the
#     Rust file that another topic's module calls (`node_at`, `put_node`,
#     `hello_record`, `heard_within`, `live_elsewhere`) are public here, "for
#     the store".
#   - A `Duration` is a count of nanoseconds (`grace_ns`); Rust's
#     `Duration::MAX` is `UInt64.MAX`, which saturates `heard_at + grace`.
#   - Rust's `impl FnMut(&NodeRecord) -> NodeState` and
#     `impl FnMut(&NodeRecord) -> NodeBeat` are the traits `NodeUpdate` and
#     `BeatUpdate`; the caller's struct is taken `mut`, so what it kept of its
#     calls can be read after. `beat_node` repeats the loop of `beat_node_with`
#     rather than wrapping the update, so that the caller's struct is the one
#     called.
#   - Rust's `Option<fn(NodeRow) -> Beat>` of `refusal` is a code
#     (`REFUSE_*`) that `refused_beat` turns into the `Beat`.
#   - `nodes` returns a `NodesRead` (Rust's `(StoreTime, Vec<NodeRow>)`).
#   - `hello_node_in_pool` counts the pool's rows with `rows_of_pool` as Rust
#     does, reading the admission row first.
#   - `tracing::warn!(%key, %error, ..)` is the core's `say_fields` with `key`
#     and `error` fields.
# =============================================================================

from js_state import Cond, Store, StoreTime, Txn, Version, Versioned
from js_types import HostId, JobId

from .._eq import _opt_eq
from .._log import LogField, LogLevel
from .._ordered import OrderedMap
from .._time import sat_add
from ..codec.core import Carried
from ..codec.error import DecodeError
from ..codec.node_fields import decode_node, encode_node
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import NODE
from ..keys import node as node_key
from ..keys import pool as pool_row_key
from ..node import (
    AppliedBeat,
    Beat,
    LoadReading,
    NodeBeat,
    NodeHello,
    NodeRecord,
    NodeRow,
    NodeState,
    Orphan,
    StartStreak,
)
from ._io import get_row, now, scan_prefix, write, write_node
from .core import _Core
from .unclean import note_node

# What `refusal` answers when the beat is to be applied.
comptime REFUSE_NONE: UInt8 = 0
# The row's epoch is newer than the beat's: `Beat.stale_epoch`.
comptime REFUSE_STALE_EPOCH: UInt8 = 1
# The row's epoch is older than the beat's: `Beat.no_session` of the row.
comptime REFUSE_NO_SESSION: UInt8 = 2
# A beat of the same epoch whose sequence is no newer than the one applied:
# `Beat.superseded`.
comptime REFUSE_SUPERSEDED: UInt8 = 3


trait NodeUpdate:
    """What a beat makes of the row it finds (Rust's
    `FnMut(&NodeRecord) -> NodeState`); called again when the write loses its
    version and the beat is judged on the row read anew."""

    def update(mut self, record: NodeRecord) -> NodeState:
        """The state the row takes."""
        ...


trait BeatUpdate:
    """What a beat makes of the row it finds, with the claim and swap size the
    row keeps (Rust's `FnMut(&NodeRecord) -> NodeBeat`)."""

    def update(mut self, record: NodeRecord) -> NodeBeat:
        """The state, claim and swap size the row takes."""
        ...


struct NodesRead(Copyable, Movable):
    """What `nodes` read: the store's time and every readable row."""

    # The store's time when the rows were read.
    var now: StoreTime
    # The rows, in host order.
    var rows: List[NodeRow]

    def __init__(out self, now: StoreTime, var rows: List[NodeRow]):
        """The reading of `rows` at `now`."""
        self.now = now
        self.rows = rows^


# -- pure helpers ---------------------------------------------------------------------


def _decoded_node(key: String, value: List[UInt8]) raises DecodeError -> NodeRecord:
    var record = decode_node(value)
    if node_key(record.host) != key:
        raise DecodeError.wrong_key()
    return record^


def node_at(key: String, row: Versioned) raises JobStoreError -> NodeRow:
    """The host's record the row `key` holds, which must name the host of its
    key (for the store). A row of a later build is `UnknownRow`; one that does
    not parse or names another host is `Corrupt`."""
    try:
        return NodeRow(record=_decoded_node(key, row.value), version=row.version)
    except why:
        raise JobStoreError.row(key, why)


def node_cond(seen: Optional[NodeRow]) -> Cond:
    """The condition a write of a host's row carries, given the row seen."""
    if seen:
        return Cond.version(seen.value().version)
    return Cond.absent()


def applied(last: Optional[AppliedBeat], epoch: UInt64, seq: Optional[UInt64]) -> AppliedBeat:
    """The beat that `last` (the row's last applied beat) and a beat of
    `epoch` with `seq` leave applied: within one epoch the highest sequence
    applied stays, and a beat with none leaves the one there."""
    var kept = Optional[UInt64]()
    if Bool(last) and last.value().epoch == epoch:
        kept = last.value().seq.copy()
    var highest = kept.copy()
    if seq:
        highest = seq.copy()
        if Bool(kept) and kept.value() > seq.value():
            highest = kept.copy()
    return AppliedBeat(epoch=epoch, seq=highest^)


def refusal(record: NodeRecord, epoch: UInt64, seq: Optional[UInt64]) -> UInt8:
    """The kind of answer to a beat of `epoch` with `seq` that `record` does
    not take (`REFUSE_STALE_EPOCH`, `REFUSE_NO_SESSION`, `REFUSE_SUPERSEDED`);
    `REFUSE_NONE` when the beat is to be applied."""
    if record.epoch > epoch:
        return REFUSE_STALE_EPOCH
    if record.epoch < epoch:
        return REFUSE_NO_SESSION
    var applied_seq = Optional[UInt64]()
    if Bool(record.last_beat) and record.last_beat.value().epoch == epoch:
        applied_seq = record.last_beat.value().seq.copy()
    if Bool(seq) and Bool(applied_seq) and seq.value() <= applied_seq.value():
        return REFUSE_SUPERSEDED
    return REFUSE_NONE


def refused_beat(kind: UInt8, row: NodeRow) -> Beat:
    """The `Beat` that answers a refused beat of `kind` (not `REFUSE_NONE`)
    from the row read."""
    if kind == REFUSE_STALE_EPOCH:
        return Beat.stale_epoch(row.copy())
    if kind == REFUSE_NO_SESSION:
        return Beat.no_session(Optional[NodeRow](row.copy()))
    return Beat.superseded(row.copy())


def heard_within(heard_at: StoreTime, grace_ns: UInt64, at: StoreTime) -> Bool:
    """Whether a row heard at `heard_at` is heard within `grace_ns` of `at`
    (for the store)."""
    return heard_at.saturating_add(grace_ns) >= at


def live_elsewhere(
    record: NodeRecord, hello: NodeHello, grace_ns: UInt64, at: StoreTime
) -> Bool:
    """Whether `record`, as read at the store's time `at`, holds a live
    session of another agent process than `hello`'s: it was heard within
    `grace_ns`, and `hello` names no agent process or another one than the
    row's. The process the row names says hello again when it lost its
    session, so its hello takes the host over at once."""
    var same_process = False
    if Bool(hello.agent_process):
        same_process = _opt_eq(hello.agent_process, record.agent_process)
    return heard_within(record.heard_at, grace_ns, at) and not same_process


def hello_record(
    host: HostId, hello: NodeHello, before: Optional[NodeRow], at: StoreTime
) -> NodeRecord:
    """The row of `host` that a hello writes over `before` (the row read, if
    any) at the store's time `at` (for the store): the next epoch, what
    `hello` announces, no load, the first listing pending, no beat applied, no
    container missed; the listing-clean flag, the orphans, the start streak and
    the fields a later build wrote are kept."""
    var epoch = UInt64(1)
    var clean = True
    var orphans = OrderedMap[String, Orphan]()
    var starts = StartStreak.default()
    var carried = Carried()
    if before:
        ref prior = before.value().record
        epoch = sat_add(prior.epoch, 1)
        clean = prior.state.last_listing_clean
        orphans = prior.state.orphans.copy()
        starts = prior.state.starts.copy()
        carried = prior.carried.copy()
    var state = NodeState(
        phase=hello.phase.copy(),
        load=Optional[LoadReading](),
        first_listing_pending=True,
        last_listing_clean=clean,
        missing_in_a_row=OrderedMap[JobId, UInt32](),
        orphans=orphans^,
        starts=starts^,
    )
    return NodeRecord(
        host=host.copy(),
        epoch=epoch,
        session=hello.session.copy(),
        pool=hello.pool.copy(),
        claim=hello.claim.copy(),
        shape=hello.shape.copy(),
        labels=hello.labels.copy(),
        agent_process=hello.agent_process.copy(),
        agent_version=hello.agent_version.copy(),
        swap_bytes=hello.swap_bytes.copy(),
        agent_start_secs=hello.agent_start_secs.copy(),
        silence_limit_ms=hello.silence_limit_ms.copy(),
        state=state^,
        last_beat=Optional[AppliedBeat](),
        heard_at=at,
        carried=carried^,
    )


def _beat_record(
    seen: NodeRow, var beat: NodeBeat, epoch: UInt64, seq: Optional[UInt64], at: StoreTime
) -> NodeRecord:
    """The row a beat that is applied writes over `seen`."""
    var record = seen.record.copy()
    record.state = beat.state.copy()
    record.claim = beat.claim.copy()
    record.swap_bytes = beat.swap_bytes.copy()
    record.last_beat = Optional[AppliedBeat](applied(seen.record.last_beat, epoch, seq))
    record.heard_at = at
    return record^


# -- writing a row ----------------------------------------------------------------------


def put_node[
    S: Store, I: IdSource
](
    core: _Core[S, I], var record: NodeRecord, seen: Optional[NodeRow]
) raises JobStoreError -> Optional[NodeRow]:
    """Writes `record` as its host's row at the absence or version of `seen`
    (for the store): the row as written, or nothing when the row changed since
    it was seen. The transaction writes the one row, so its revision is the
    row's new version; it is not counted as a write of the job tables."""
    var bytes = encode_node(record)
    var txn = Txn().put(node_key(record.host), bytes^, node_cond(seen))
    var outcome = write_node(core, txn^)
    if outcome.is_err():
        return Optional[NodeRow]()
    note_node(core, record.host, Optional[Bool](record.state.last_listing_clean))
    var version = Version(outcome.commit().revision.n)
    return Optional[NodeRow](NodeRow(record=record^, version=version))


# -- reads ----------------------------------------------------------------------------------


def read_node[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId) raises JobStoreError -> Optional[NodeRow]:
    """The row of `host` as it stands, with its version, or nothing when it
    has none. Errors: `UnknownRow` when a later build wrote the row, `Corrupt`
    when it does not parse or names another host; `Store`."""
    var key = node_key(host)
    var row = get_row(core, key)
    if not row:
        return Optional[NodeRow]()
    return Optional[NodeRow](node_at(key, row.value()))


def nodes[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> NodesRead:
    """Every host's row this build can read, heard lately or not, in host
    order, with the store's time when they were read. A row this build cannot
    read is left out and logged. Errors: `Store`, its clock included."""
    var at = now(core)
    var rows = List[NodeRow]()
    var entries = scan_prefix(core, String(NODE))
    for i in range(len(entries)):
        try:
            rows.append(node_at(entries[i].key, entries[i].row))
        except e:
            var fields = List[LogField]()
            fields.append(LogField("key", entries[i].key))
            fields.append(LogField("error", String(e)))
            core.say_fields(
                LogLevel.Warn, "a node row this build cannot read is skipped", fields
            )
    return NodesRead(at, rows^)


def rows_of_pool[
    S: Store, I: IdSource
](core: _Core[S, I], pool: String) raises JobStoreError -> Int:
    """How many rows this build can read name the pool `pool`."""
    var entries = scan_prefix(core, String(NODE))
    var count = 0
    for i in range(len(entries)):
        try:
            if node_at(entries[i].key, entries[i].row).record.pool == pool:
                count += 1
        except:
            pass
    return count


def pool_admits[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId, pool: String, cap: Int) raises JobStoreError -> Bool:
    """Whether a hello of `host` into the pool `pool`, which holds at most
    `cap` hosts, would be admitted by `hello_node_in_pool` as the rows stand
    now: `host` has a row, or the pool's rows are fewer than `cap`. A read that
    writes nothing; the hello's own write decides it again. Errors: `Store`."""
    if read_node(core, host):
        return True
    return rows_of_pool(core, pool) < cap


# -- hello ------------------------------------------------------------------------------------


def hello_node[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId, hello: NodeHello) raises JobStoreError -> NodeRow:
    """Records the hello of `host` as its row: the next epoch (one more than
    the row's, 1 for a host with none), what `hello` announces, no load, the
    first listing pending, no beat applied, no container missed, and `heard_at`
    the store's time now; the row's listing-clean flag, its orphans, its start
    streak and the fields a later build wrote are kept. The row is written at
    its absence or at the version read; a write that loses to another server's
    reads the row again and writes the epoch after that one's. Returns the row
    written, with its version. Errors: `UnknownRow` or `Corrupt` when the row
    there cannot be read; `TooLarge`; `Store`, its clock included. Nothing is
    written."""
    while True:
        var read = read_node(core, host)
        var at = now(core)
        var record = hello_record(host, hello, read, at)
        var row = put_node(core, record^, read)
        if row:
            return row.value().copy()


def hello_node_in_pool[
    S: Store, I: IdSource
](
    core: _Core[S, I], host: HostId, hello: NodeHello, cap: Int, grace_ns: UInt64
) raises JobStoreError -> NodeRow:
    """`hello_node` for a host of a pool that holds at most `cap` hosts,
    judged on the row it writes over. A host that has a row is not new to the
    pool; its hello is refused when the row was heard within `grace_ns` by the
    store's clock unless the hello names the agent process the row names;
    otherwise it is written as `hello_node` writes it, at the version read. For
    a host that has none, the pool's admission row `pool/<pool>` is read first,
    then the pool's rows are counted; when they are `cap` or more the hello is
    refused, and otherwise the host's row is put at its absence and the
    admission row at the version read, in one transaction. Every write is
    conditional on what was read, so a hello whose write loses to another
    server's reads the row again and is judged on it. Errors: `HostLive`,
    `PoolFull`; as `hello_node`. Nothing is written."""
    var admission_key = pool_row_key(hello.pool)
    while True:
        var read = read_node(core, host)
        if read:
            var heard = now(core)
            if live_elsewhere(read.value().record, hello, grace_ns, heard):
                raise JobStoreError.host_live(host)
            var over = hello_record(host, hello, read, heard)
            var written = put_node(core, over^, read)
            if written:
                return written.value().copy()
            # The row moved since it was read: it is read and judged again.
            continue
        # The admission row before the count: a hello that commits after this
        # read moves the row, and one that committed before it is counted.
        var admission = get_row(core, admission_key)
        var held = rows_of_pool(core, hello.pool)
        if held >= cap:
            raise JobStoreError.pool_full(host, hello.pool)
        var at = now(core)
        var record = hello_record(host, hello, Optional[NodeRow](), at)
        var cond = Cond.absent()
        if admission:
            cond = Cond.version(admission.value().version)
        # The host's row is the transaction's last write, so its version is
        # the commit's revision, the highest one the transaction took.
        var bytes = encode_node(record)
        var txn = (
            Txn()
            .put(admission_key.copy(), List[UInt8](), cond)
            .put(node_key(host), bytes^, Cond.absent())
        )
        # A write of the pool's row besides the node row: a write of the
        # tables, counted.
        var outcome = write(core, txn^)
        if outcome.is_ok():
            var version = Version(outcome.commit().revision.n)
            note_node(core, host, Optional[Bool](record.state.last_listing_clean))
            return NodeRow(record=record^, version=version)


# -- beat ---------------------------------------------------------------------------------------


def beat_node_with[
    S: Store, I: IdSource, U: BeatUpdate
](
    core: _Core[S, I],
    host: HostId,
    epoch: UInt64,
    seq: Optional[UInt64],
    mut update: U,
) raises JobStoreError -> Beat:
    """Applies a beat of `host` in the session of `epoch`, with the sequence
    `seq` its agent gave it (nothing from an agent that sends none), if the
    row's session is that epoch and no beat of a sequence at least as new was
    applied in it: the row's state, claim and swap size become what `update`
    makes of the row as read, its last applied beat this one, and `heard_at`
    the store's time now; the session, the hello's fields and the fields a
    later build wrote are kept. The row is written at the version read; a write
    that loses to another server's reads the row again and judges the beat on
    it, calling `update` again. Every answer but `Beat.applied` writes
    nothing. Errors: as `hello_node`."""
    while True:
        var read = read_node(core, host)
        if not read:
            return Beat.no_session(Optional[NodeRow]())
        var kind = refusal(read.value().record, epoch, seq)
        if kind != REFUSE_NONE:
            return refused_beat(kind, read.value())
        var at = now(core)
        var beat = update.update(read.value().record)
        var record = _beat_record(read.value(), beat^, epoch, seq, at)
        var row = put_node(core, record^, read)
        if row:
            return Beat.applied(row.value().copy())


def beat_node[
    S: Store, I: IdSource, U: NodeUpdate
](
    core: _Core[S, I],
    host: HostId,
    epoch: UInt64,
    seq: Optional[UInt64],
    mut update: U,
) raises JobStoreError -> Beat:
    """`beat_node_with` for an `update` that makes the row's state alone: the
    claim and swap size the row has are kept. The same loop as
    `beat_node_with`: `update` is called again on every retry."""
    while True:
        var read = read_node(core, host)
        if not read:
            return Beat.no_session(Optional[NodeRow]())
        var kind = refusal(read.value().record, epoch, seq)
        if kind != REFUSE_NONE:
            return refused_beat(kind, read.value())
        var at = now(core)
        var state = update.update(read.value().record)
        var beat = NodeBeat(
            state=state^,
            claim=read.value().record.claim.copy(),
            swap_bytes=read.value().record.swap_bytes.copy(),
        )
        var record = _beat_record(read.value(), beat^, epoch, seq, at)
        var row = put_node(core, record^, read)
        if row:
            return Beat.applied(row.value().copy())


def settle_node[
    S: Store, I: IdSource
](
    core: _Core[S, I], row: NodeRow, var state: NodeState
) raises JobStoreError -> Optional[NodeRow]:
    """Writes the row `row` again with its state replaced by `state`, at the
    version `row` was read or written at: the way a beat, after the writes of
    its listing, records in its own write that the first listing is applied,
    whether the listing was clean, and the missing counts. Everything else of
    the row is kept. Returns the row as written, with its new version, or
    nothing when the row is not at that version any more and nothing was
    written. Errors: `TooLarge`; `Store`."""
    var record = row.record.copy()
    record.state = state^
    return put_node(core, record^, Optional[NodeRow](row.copy()))


# -- live listing ---------------------------------------------------------------------------------


def _row_of[
    S: Store, I: IdSource
](
    core: _Core[S, I], key: String, row: Versioned, kept: Optional[NodeRow]
) raises JobStoreError -> NodeRow:
    if kept:
        return kept.value().copy()
    return node_at(key, row)


def live_nodes_reusing[
    S: Store, I: IdSource
](
    core: _Core[S, I], grace_ns: UInt64, known: OrderedMap[HostId, NodeRow]
) raises JobStoreError -> List[NodeRow]:
    """`live_nodes`, taking each row the store still holds at the version it
    has in `known` (rows read before, by host) from there, so that only a row
    written since is decoded. Whether a row is live is judged afresh either
    way. Errors: as `live_nodes`."""
    var at = now(core)
    var live = List[NodeRow]()
    var entries = scan_prefix(core, String(NODE))
    for i in range(len(entries)):
        var kept = Optional[NodeRow]()
        var rest = String(entries[i].key[byte = NODE.byte_length() :])
        try:
            var host = HostId.new(rest)
            var found = known.get(host)
            if Bool(found) and found.value().version == entries[i].row.version:
                kept = found^
        except:
            pass
        try:
            var row = _row_of(core, entries[i].key, entries[i].row, kept)
            if heard_within(row.record.heard_at, grace_ns, at):
                live.append(row^)
        except e:
            var fields = List[LogField]()
            fields.append(LogField("key", entries[i].key))
            fields.append(LogField("error", String(e)))
            core.say_fields(
                LogLevel.Warn, "a node row this build cannot read is not live", fields
            )
    return live^


def live_nodes[
    S: Store, I: IdSource
](core: _Core[S, I], grace_ns: UInt64) raises JobStoreError -> List[NodeRow]:
    """Every host's row heard within `grace_ns` by the store's clock (its
    `heard_at` at most `grace_ns` before the store's time now), with its
    version, in host order. A row this build cannot read (a later build's, one
    that does not parse, or one under another host's key) is left out and
    logged: a host whose row cannot be read is not live. Errors: `Store`, its
    clock included."""
    return live_nodes_reusing(core, grace_ns, OrderedMap[HostId, NodeRow]())
