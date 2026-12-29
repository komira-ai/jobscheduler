# =============================================================================
# store.mojo: the node series over a `Store`, and the buffer that batches its
# writes.
#
# The port of the series half of crates/js-usage/src/store.rs (the keys are in
# `js_usage.node_keys`). Unit of storage: one row per node per hour, key
# `usage/node/<host>/<hour>`, value an `encode_hour` pack of up to 60 minutes.
#
# Several writers. Several server instances may share the store, and a host that
# moves from one to another within a minute has that minute measured by both,
# each over its part of the minute. A series written as an instance
# (`NodeSeries.with_instance`) keeps both: a minute the hour's pack does not hold
# yet goes into the pack, and a minute the pack already holds with other figures
# goes into the instance's own row beside the pack,
# `usage/node/<host>/<hour>/<instance>`, named by its `InstanceTag`. A minute the
# pack holds with the same figures is not written again (a write of this instance
# that landed though its reply was lost, or a part that adds nothing to the
# fold). A reader folds the pack and every instance row of the hour into one
# minute: the higher mean CPU, working set and lease count of the parts. Each
# part's CPU is the host's mean over that part, so a sum would count the host
# twice, and a part read twice is taken once. A write, of the pack and of the
# instance's row, is a read-modify-write under the row's version, so a writer
# that loses a race fails with a conflict and keeps its rows buffered for its
# next flush. A series with no instance writes as the one writer: a minute stored
# already is replaced in the pack, as a release before this one writes.
#
# Differences from the Rust code:
# - `NodeSeries[S: Store]` holds the store behind an `ArcPointer` (Rust holds a
#   `&dyn Store`) and a copy of its instance tag; `with_instance` returns a copy.
#   `NodeSeries.store()` is the Rust `pub(crate)` field.
# - `range` is `read_range` (a method named `range` would hide the builtin), and
#   its `limit` is an `Int`, read as 1 when below 1 (Rust's `NonZeroUsize`).
# - `prune` is a method here as in Rust; it calls `prune_rows` of `js_usage.prune`.
# - `append` takes its rows as a `List`. `NodeBuffer.flush` is generic over the
#   store of the series.
# =============================================================================

from std.memory import ArcPointer

from js_state import Bound, Cond, ResumeToken, ScanRange, Store, Txn
from js_types import HostId

from ._io import commit, get_row, scan_range
from ._ordered import OrderedMap
from .error import UsageError
from .hours import MINUTES_PER_HOUR, hour_of
from .minute import NodeMinute, decode_hour, encode_hour
from .node_keys import (
    InstanceTag,
    MAX_BUFFERED_PER_HOST,
    MAX_NODE_MINUTE,
    host_prefix,
    hour_of_key,
    instance_key,
    node_key,
)
from .prune import PruneStats, prune_rows

# Rows per page of a scan.
comptime _PAGE: Int = 64


def fold(one: NodeMinute, other: NodeMinute) -> NodeMinute:
    """One minute of a host as two instances measured it, each over its part of
    the minute: the higher mean CPU, working set and lease count. The CPU of each
    part is the host's mean over that part, so a sum would count the host twice;
    the larger never books the host below what it ran. The fold is the same
    whichever comes first, and a part folded twice is taken once."""
    var cpu = one.cpu_millis
    if other.cpu_millis > cpu:
        cpu = other.cpu_millis
    var ws = one.ws_max_bytes
    if other.ws_max_bytes > ws:
        ws = other.ws_max_bytes
    var leases = one.leases
    if other.leases > leases:
        leases = other.leases
    return NodeMinute(
        minute=one.minute, cpu_millis=cpu, ws_max_bytes=ws, leases=leases
    )


@fieldwise_init
struct _HourRead(Copyable, Movable):
    """The minutes of one hour row, by minute, and the condition a write of the
    row is made under: its version, or absent."""

    var minutes: OrderedMap[UInt64, NodeMinute]
    var cond: Cond


struct NodeSeries[S: Store](Copyable, Movable):
    """The per-node minute series, over a state store. A copy is another handle
    on the same store."""

    var _store: ArcPointer[Self.S]
    # The instance whose own rows a write keeps a minute the pack holds already
    # in; empty writes as the one writer.
    var _instance: Optional[InstanceTag]

    def __init__(out self, var store: ArcPointer[Self.S]):
        """The series kept in `store`, written as its one writer."""
        self._store = store^
        self._instance = Optional[InstanceTag]()

    def store(self) -> ArcPointer[Self.S]:
        """The store the series is kept in (a handle on the same store)."""
        return self._store.copy()

    def with_instance(self, instance: InstanceTag) -> Self:
        """The same series, written as the instance `instance`, one of several
        sharing the store (see the header)."""
        var out = self.copy()
        out._instance = Optional[InstanceTag](instance.copy())
        return out^

    def append(self, host: HostId, rows: List[NodeMinute]) raises UsageError:
        """Writes `rows` for `host`. Of two rows for one minute in `rows` the
        later wins. With no instance a row for a minute already stored replaces
        it in the hour's pack, so a repeated call is harmless. As an instance a
        minute the pack does not hold goes into it, one the pack holds with other
        figures goes into the instance's own row of the hour (replacing what that
        row held for the minute), and one the pack holds with the same figures is
        not written. All the hours touched are written in one transaction, and
        none when nothing changes.

        Raises `UsageError.minute_out_of_range` before anything is read; a
        corrupt error when a stored hour does not read; a conflict error when a
        row changed between its read and the write; a store error when the store
        fails."""
        var by_hour = OrderedMap[UInt64, OrderedMap[UInt64, NodeMinute]]()
        for i in range(len(rows)):
            if rows[i].minute > MAX_NODE_MINUTE:
                raise UsageError.minute_out_of_range(rows[i].minute)
            var hour = hour_of(rows[i].minute)
            var fresh = OrderedMap[UInt64, NodeMinute]()
            var held = by_hour.get(hour)
            if held:
                fresh = held.value().copy()
            _ = fresh.insert(rows[i].minute, rows[i])
            _ = by_hour.insert(hour, fresh^)
        if len(by_hour) == 0:
            return
        var txn = Txn()
        var writes = 0
        for h in range(len(by_hour)):
            var hour = by_hour.key_at(h)
            var fresh = by_hour.value_at(h)
            var key = node_key(host, hour)
            var read = self._read_hour(key, hour)
            var pack = read.minutes.copy()
            if not self._instance:
                for j in range(len(fresh)):
                    _ = pack.insert(fresh.key_at(j), fresh.value_at(j))
                txn = txn^.put(key.copy(), encode_hour(pack.values()), read.cond)
                writes += 1
                continue
            var own = OrderedMap[UInt64, NodeMinute]()
            var grew = False
            for j in range(len(fresh)):
                var minute = fresh.key_at(j)
                var row = fresh.value_at(j)
                var held = pack.get(minute)
                if not held:
                    _ = pack.insert(minute, row)
                    grew = True
                elif held.value() != row:
                    _ = own.insert(minute, row)
            if grew:
                txn = txn^.put(key.copy(), encode_hour(pack.values()), read.cond)
                writes += 1
            if len(own) > 0:
                var own_key = instance_key(host, hour, self._instance.value())
                var mine_read = self._read_hour(own_key, hour)
                var mine = mine_read.minutes.copy()
                for j in range(len(own)):
                    _ = mine.insert(own.key_at(j), own.value_at(j))
                txn = txn^.put(own_key^, encode_hour(mine.values()), mine_read.cond)
                writes += 1
        if writes == 0:
            return
        var outcome = commit(self._store, txn^)
        if outcome.is_err():
            raise UsageError.conflict(outcome.conflict().key)

    def _read_hour(self, key: String, hour: UInt64) raises UsageError -> _HourRead:
        """The minutes of the hour row at `key` (hour `hour`), by minute, and the
        condition a write of the row is made under: its version, or absent."""
        var old = get_row(self._store, key)
        if not old:
            return _HourRead(
                minutes=OrderedMap[UInt64, NodeMinute](), cond=Cond.absent()
            )
        var stored = List[NodeMinute]()
        try:
            stored = decode_hour(hour, old.value().value)
        except reason:
            raise UsageError.corrupt(key, reason)
        var map = OrderedMap[UInt64, NodeMinute]()
        for i in range(len(stored)):
            _ = map.insert(stored[i].minute, stored[i])
        return _HourRead(minutes=map^, cond=Cond.version(old.value().version))

    def read_range(
        self, host: HostId, start: UInt64, end: UInt64, limit: Int
    ) raises UsageError -> List[NodeMinute]:
        """The stored minutes of `host` from wall minute `start` to `end`, both
        included, oldest first, at most `limit` (read as 1 when below 1), each
        folded from the hour's pack and every instance row of the hour that holds
        it (see the header). Minutes never stored are absent. Raises a corrupt
        error when a stored hour in the range does not read, and a store error
        when the store fails."""
        var most = limit
        if most < 1:
            most = 1
        var to = end
        if to > MAX_NODE_MINUTE:
            to = MAX_NODE_MINUTE
        if start > to:
            return List[NodeMinute]()
        var prefix = host_prefix(host)
        var lower = node_key(host, hour_of(start))
        # Past every instance row of the last hour (`/` sorts below `0`), and
        # below the next hour's pack.
        var upper = node_key(host, hour_of(to)) + "0"
        var folded = OrderedMap[UInt64, NodeMinute]()
        var token = Optional[ResumeToken]()
        while True:
            var scan = ScanRange.new(prefix, _PAGE)
            scan = scan.with_lower(Bound.included(lower))
            scan = scan.with_upper(Bound.excluded(upper))
            if token:
                scan = scan.resume(token.value())
            var page = scan_range(self._store, scan)
            var last_hour = UInt64(0)
            for i in range(len(page.rows)):
                ref entry = page.rows[i]
                # A key under the prefix that is not an hour row is not ours to
                # read.
                var found = hour_of_key(entry.key)
                if not found:
                    continue
                var hour = found.value()
                last_hour = hour
                var minutes = List[NodeMinute]()
                try:
                    minutes = decode_hour(hour, entry.row.value)
                except reason:
                    raise UsageError.corrupt(entry.key, reason)
                for j in range(len(minutes)):
                    var minute = minutes[j]
                    if minute.minute < start or minute.minute > to:
                        continue
                    var kept = folded.get(minute.minute)
                    if kept:
                        _ = folded.insert(
                            minute.minute, fold(kept.value(), minute)
                        )
                    else:
                        _ = folded.insert(minute.minute, minute)
            # The rows of an hour are its pack and then its instance rows, so the
            # minutes of the hours before the last one read are whole.
            var whole = 0
            for i in range(len(folded)):
                if folded.key_at(i) < last_hour * MINUTES_PER_HOUR:
                    whole += 1
            if page.resume and whole < most:
                token = page.resume.copy()
                continue
            break
        var out = List[NodeMinute]()
        for i in range(len(folded)):
            if i >= most:
                break
            out.append(folded.value_at(i))
        return out^

    def prune(self, now_wall_minute: UInt64) raises UsageError -> PruneStats:
        """Deletes every row of an hour (its pack and its instance rows) whose
        last minute is before `now_wall_minute` less `NODE_RETENTION_MINUTES`
        (see `prune_rows`)."""
        return prune_rows(self._store, now_wall_minute)


struct NodeBuffer(Copyable, Movable, Sized):
    """Node minutes waiting to be written. The server's tick moves due minutes in
    with `push` and writes them every few minutes with `flush`; a minute leaves
    the buffer only when its write succeeded."""

    # The nodes with minutes waiting, ascending, and their queues, oldest first,
    # at the same index.
    var _hosts: List[HostId]
    var _queues: List[List[NodeMinute]]
    var _dropped: UInt64

    def __init__(out self):
        """An empty buffer."""
        self._hosts = List[HostId]()
        self._queues = List[List[NodeMinute]]()
        self._dropped = 0

    def _index_of(self, host: HostId) -> Int:
        """Where `host` is, or would be inserted, among the nodes."""
        var at = 0
        while at < len(self._hosts) and self._hosts[at] < host:
            at += 1
        return at

    def push(mut self, host: HostId, row: NodeMinute):
        """Adds a minute. When the node already has `MAX_BUFFERED_PER_HOST`
        waiting, the oldest is dropped and counted."""
        var at = self._index_of(host)
        if at == len(self._hosts) or self._hosts[at] != host:
            self._hosts.insert(at, host.copy())
            self._queues.insert(at, List[NodeMinute]())
        self._queues[at].append(row)
        if len(self._queues[at]) > MAX_BUFFERED_PER_HOST:
            _ = self._queues[at].pop(0)
            self._dropped += 1

    def __len__(self) -> Int:
        """How many minutes wait, all nodes together."""
        var total = 0
        for i in range(len(self._queues)):
            total += len(self._queues[i])
        return total

    def is_empty(self) -> Bool:
        """Whether nothing waits."""
        return len(self._hosts) == 0

    def dropped(self) -> UInt64:
        """How many minutes were dropped for the per-node cap."""
        return self._dropped

    def flush[S: Store](mut self, series: NodeSeries[S]) raises UsageError -> Int:
        """Writes every node's waiting minutes with `NodeSeries.append` and
        returns how many were written. A node whose write fails keeps its
        minutes for the next flush, and the other nodes are still written; the
        first error is raised."""
        var written = 0
        var first = Optional[UsageError]()
        var hosts = self._hosts.copy()
        for h in range(len(hosts)):
            var at = self._index_of(hosts[h])
            var rows = self._queues[at].copy()
            try:
                series.append(hosts[h], rows)
                written += len(rows)
                _ = self._hosts.pop(at)
                _ = self._queues.pop(at)
            except e:
                if not first:
                    first = Optional[UsageError](e^)
        if first:
            raise first.value().copy()
        return written
