# =============================================================================
# unclean.mojo: the hosts whose last job listing was not clean, as their node
# rows say (`unclean_nodes`), kept between calls.
#
# The port of crates/js-jobs/src/store/unclean.rs. A placement pass asks on
# every heartbeat, and a scan of every host's row each time would cost the pass
# a read and a decode per host per beat. The set is read whole once, and then
# brought up to date: over a store that tells its head, from the store's feed
# (only the node rows written since the last call, by any server, are read
# again); over one that tells none, which only this process writes, from this
# job store's own writes of node rows (`note_node`).
#
# The `Unclean` state itself (`seen`, `ready`, `hosts`) is in `store/core.mojo`
# with the other cells the `_Core` shares.
#
# Differences from the Rust code:
#   - Each `JobStore` method is a free function over the store's `_Core`
#     (`unclean_nodes`; `note_node` is for the store).
#   - The set is an `OrderedSet[HostId]` (Rust `BTreeSet`).
#   - A `SpinMutex` is not reentrant, not poisoned and has no guard that
#     releases on `?`: `unclean_nodes` locks the cell with `lock_unclean`,
#     refreshes inside `_refresh`, and unlocks on both the answer and the
#     failure. A failure leaves `seen` where it was (so the next call reads what
#     this one missed) and leaves the hosts it had already judged judged, as in
#     Rust.
#   - The four tests that sit in unclean.rs need the suite's `Interfere`; they
#     are in the suite package.
# =============================================================================

from js_state import Changes, Revision, Store
from js_types import HostId

from .._ordered import OrderedSet
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import NODE
from ._io import head
from .core import _Core
from .nodes import live_nodes, read_node

# How many rows of the feed one call reads past the head it last saw: more than
# that since the last call reads every row again.
comptime FEED_PAGE: Int = 512


def unclean_nodes[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> OrderedSet[HostId]:
    """Every host whose node row says its last job listing was not clean, in
    host order: such a host takes no job until a listing of it is clean. A row
    this build cannot read counts as no row. The first call reads every node
    row. Over a store that tells its head, a later call reads only the node
    rows the store's feed names since the call before, and reads every row
    again when the feed cannot tell (more rows than a page since, or a feed it
    cannot read). Over a store that tells none, which only this process
    writes, a later call reads nothing: this job store's writes of node rows
    kept the set (`note_node`).

    Raises `Store`: the rows or the store's head could not be read."""
    var tip = head(core)
    core.lock_unclean()
    try:
        var hosts = _refresh(core, tip)
        core.unlock_unclean()
        return hosts^
    except e:
        core.unlock_unclean()
        raise e^


def _refresh[
    S: Store, I: IdSource
](core: _Core[S, I], tip: Optional[Revision]) raises JobStoreError -> OrderedSet[
    HostId
]:
    """`unclean_nodes` with the cell locked by the caller."""
    if not tip and core.shared[].unclean.value.ready:
        return core.shared[].unclean.value.hosts.copy()
    var seen = core.shared[].unclean.value.seen.copy()
    var changed = Optional[OrderedSet[HostId]]()
    if seen is not None and tip is not None:
        changed = _node_keys_since(core, seen.value(), tip.value())
    if changed:
        var hosts = changed.value().keys()
        for i in range(len(hosts)):
            var clean = _clean_by_row(core, hosts[i])
            if clean:
                _ = core.shared[].unclean.value.hosts.remove(hosts[i])
            else:
                _ = core.shared[].unclean.value.hosts.insert(hosts[i].copy())
    else:
        var every = _every_unclean(core)
        core.shared[].unclean.value.hosts = every^
    core.shared[].unclean.value.seen = tip.copy()
    core.shared[].unclean.value.ready = True
    return core.shared[].unclean.value.hosts.copy()


def _clean_by_row[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId) raises JobStoreError -> Bool:
    """Whether `host`'s node row says its last listing was clean; a host with
    no row, or with one this build cannot read, is clean, as in a scan of every
    row. A failure of the store is raised."""
    try:
        var row = read_node(core, host)
        if row:
            return row.value().record.state.last_listing_clean
        return True
    except e:
        if e.is_store():
            raise e^
        return True


def note_node[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId, clean: Optional[Bool]):
    """Notes that `host`'s node row now says its last listing was `clean` (an
    empty value: the row is gone), once the set was read whole: what keeps it up
    to date over a store that tells no head, and changes nothing over one that
    does, which reads the row again from the feed. For the store."""
    core.lock_unclean()
    if core.shared[].unclean.value.ready:
        if clean is not None and not clean.value():
            _ = core.shared[].unclean.value.hosts.insert(host.copy())
        else:
            _ = core.shared[].unclean.value.hosts.remove(host)
    core.unlock_unclean()


def _node_keys_since[
    S: Store, I: IdSource
](core: _Core[S, I], seen: Revision, tip: Revision) -> Optional[
    OrderedSet[HostId]
]:
    """The hosts of the node rows the feed names after `seen`, up to `tip`;
    empty when the feed cannot tell all of them (more rows than a page, or a
    feed that cannot be read)."""
    var page = Optional[Changes]()
    try:
        page = Optional[Changes](core.store[].changes(seen, FEED_PAGE))
    except:
        return Optional[OrderedSet[HostId]]()
    if page.value().cursor < tip:
        return Optional[OrderedSet[HostId]]()
    var hosts = OrderedSet[HostId]()
    ref rows = page.value().rows
    for i in range(len(rows)):
        var key = rows[i].key.copy()
        if key.startswith(NODE):
            try:
                var host = HostId.new(String(key[byte = NODE.byte_length() :]))
                _ = hosts.insert(host^)
            except:
                pass
    return Optional[OrderedSet[HostId]](hosts^)


def _every_unclean[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> OrderedSet[HostId]:
    """Every host whose node row says its last listing was not clean, from a
    scan of every row."""
    var rows = live_nodes(core, UInt64.MAX)
    var unclean = OrderedSet[HostId]()
    for i in range(len(rows)):
        if not rows[i].record.state.last_listing_clean:
            _ = unclean.insert(rows[i].record.host.copy())
    return unclean^
