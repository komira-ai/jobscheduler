# =============================================================================
# state.mojo: the tables the registry's lock guards, and the housekeeping that
# forgets the hosts that were lost for good.
#
# The port of `State` and `State::forget_lost` of
# crates/js-registry/src/registry.rs, and of `pool_at` of the same file.
#
# Differences from Rust:
#   - A `BTreeMap<HostId, Record>` is `_Records`: the host ids sorted, and the
#     records in the same order, so a caller reads or changes a record in place
#     through `items[at]` after `find`. A `BTreeSet<HostId>` is a sorted list
#     of ids (`reserved`, `ending`).
#   - The pools are one list: the Rust `first` is index 0 and `more[k]` is
#     index k + 1. `pool_slot` answers the index of the pool a record names,
#     the first when it names none or one that is not there.
#   - `forget_lost` is two steps, so that the caller (which holds the placer)
#     asks the placer about each candidate in between: `lost_candidates` and
#     `forget`.
# =============================================================================

from js_hostbook import HostBook
from js_types import HostId, Timestamp

from .config import PoolConfig
from .ordered import lower_bound, set_contains
from .record import Record


struct _Records(Movable):
    """The records of the hosts, in host id order."""

    # The ids of the hosts, sorted, no two the same.
    var ids: List[HostId]
    # The record of each host, at the same index.
    var items: List[Record]

    def __init__(out self):
        self.ids = List[HostId]()
        self.items = List[Record]()

    def __len__(self) -> Int:
        return len(self.ids)

    def find(self, host: HostId) -> Int:
        """The index of the record of `host`, or -1."""
        var at = lower_bound(self.ids, host)
        if at < len(self.ids) and not (host < self.ids[at]):
            return at
        return -1

    def contains(self, host: HostId) -> Bool:
        """Whether there is a record of `host`."""
        return self.find(host) >= 0

    def put(mut self, host: HostId, var record: Record):
        """Sets the record of `host`, replacing the one it had."""
        var at = lower_bound(self.ids, host)
        if at < len(self.ids) and not (host < self.ids[at]):
            self.items[at] = record^
            return
        self.ids.insert(at, host.copy())
        self.items.insert(at, record^)

    def drop(mut self, host: HostId) -> Bool:
        """Takes the record of `host` away; answers whether there was one."""
        var at = self.find(host)
        if at < 0:
            return False
        _ = self.ids.pop(at)
        _ = self.items.pop(at)
        return True


struct _State(Movable):
    """What the registry's lock guards."""

    # The hosts that are listed, with what each offers.
    var book: HostBook
    # The record of each host.
    var records: _Records
    # The host ids that belong to another source of hosts, sorted.
    var reserved: List[HostId]
    # The host ids whose machine the scaler is ending, sorted.
    var ending: List[HostId]

    def __init__(out self):
        self.book = HostBook()
        self.records = _Records()
        self.reserved = List[HostId]()
        self.ending = List[HostId]()


def pool_slot(pools: List[PoolConfig], index: Int) -> Int:
    """The index in `pools` of the pool numbered `index`: `index` when there is
    such a pool, else the first."""
    if index >= 0 and index < len(pools):
        return index
    return 0


def pool_slot_of(pools: List[PoolConfig], record: Record) -> Int:
    """The index in `pools` of the pool `record` names (the first when it names
    none)."""
    var named = 0
    if record.pool:
        named = record.pool.value()
    return pool_slot(pools, named)


def pool_named(pools: List[PoolConfig], name: String) -> Int:
    """The index in `pools` of the pool called `name`, or -1."""
    for i in range(len(pools)):
        if pools[i].name().as_str() == name:
            return i
    return -1


def lost_candidates(pools: List[PoolConfig], state: _State, now: Timestamp) -> List[HostId]:
    """The hosts whose records are out of retention at `now`, in id order: the
    ones the registry forgets unless the placer holds work on them."""
    var out = List[HostId]()
    for i in range(len(state.records.ids)):
        ref record = state.records.items[i]
        ref pool = pools[pool_slot_of(pools, record)]
        if record.out_of_retention(now, pool.grace_ms(), pool.lost_retention_ms()):
            out.append(state.records.ids[i].copy())
    return out^


def forget(mut state: _State, lost: List[HostId]) -> List[HostId]:
    """Forgets the hosts of `lost` that the book unlists (a host that is
    booked, not free, stays), drops their records and answers the ones
    forgotten, in order."""
    var forgotten = List[HostId]()
    for host in lost:
        if state.book.remove_free(host):
            forgotten.append(host.copy())
    for host in forgotten:
        _ = state.records.drop(host)
    return forgotten^


def reserved_has(state: _State, host: HostId) -> Bool:
    """Whether `host` is reserved to another source of hosts."""
    return set_contains(state.reserved, host)
