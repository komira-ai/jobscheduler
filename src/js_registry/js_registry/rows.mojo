# =============================================================================
# rows.mojo: what a server needs of the registry to keep and read the hosts'
# `node/` rows in the job store: the times that judge a row live and forget it,
# a pool's grace and machine cap and booking rule, and the forgetting of a host
# whose row the operator retired.
#
# The port of crates/js-registry/src/registry/rows.rs. The functions that read
# only the pools take them; `forget_one` changes the tables of one `_State`,
# and `Registry` takes the lock around it.
#
# Differences from Rust:
#   - A `Duration` is `UInt64` nanoseconds; a millisecond count saturates where
#     it is turned into nanoseconds.
# =============================================================================

from js_types import HostId, HostState, Shape, Timestamp

from .config import PoolConfig
from .ordered import set_remove
from .record import ms_to_ns
from .state import _State, pool_named, pool_slot_of


def longest_grace_ns(pools: List[PoolConfig]) -> UInt64:
    """The longest grace of `pools`, in nanoseconds."""
    var ms = UInt64(0)
    for pool in pools:
        if pool.grace_ms() > ms:
            ms = pool.grace_ms()
    return ms_to_ns(ms)


def forget_after_ns(pools: List[PoolConfig]) -> UInt64:
    """The longest grace plus the longest lost-host retention of `pools`, in
    nanoseconds."""
    var retention = UInt64(0)
    for pool in pools:
        if pool.lost_retention_ms() > retention:
            retention = pool.lost_retention_ms()
    var grace = longest_grace_ns(pools)
    var more = ms_to_ns(retention)
    if more > UInt64.MAX - grace:
        return UInt64.MAX
    return grace + more


def kept_for_ns(pools: List[PoolConfig], pool: String) -> Optional[UInt64]:
    """How long a host of the pool named `pool` is kept after it was last
    heard: the pool's grace and its lost retention, in nanoseconds; none for a
    pool `pools` does not have."""
    var at = pool_named(pools, pool)
    if at < 0:
        return Optional[UInt64]()
    var grace = pools[at].grace_ms()
    var kept = UInt64.MAX
    if pools[at].lost_retention_ms() <= UInt64.MAX - grace:
        kept = grace + pools[at].lost_retention_ms()
    return Optional[UInt64](ms_to_ns(kept))


def pool_grace_ns(pools: List[PoolConfig], pool: String) -> Optional[UInt64]:
    """The grace of the pool named `pool`, in nanoseconds; none for a pool
    `pools` does not have."""
    var at = pool_named(pools, pool)
    if at < 0:
        return Optional[UInt64]()
    return Optional[UInt64](ms_to_ns(pools[at].grace_ms()))


def pool_cap_of(pools: List[PoolConfig], pool: String) -> Optional[Int]:
    """The machine cap of the pool named `pool`; none for a pool `pools` does
    not have and for a pool with no machine cap."""
    var at = pool_named(pools, pool)
    if at < 0:
        return Optional[Int]()
    return pools[at].max_machines()


def placement_shape_of(
    pools: List[PoolConfig], pool: String, booked: Shape, claim: Optional[Shape]
) -> Optional[Shape]:
    """The shape a job is placed against on a host of the pool named `pool`
    whose row books it as `booked` and whose hello claimed `claim`; none for a
    pool `pools` does not have."""
    var at = pool_named(pools, pool)
    if at < 0:
        return Optional[Shape]()
    return Optional[Shape](pools[at].row_shape(booked, claim))


def told_shape_of(pools: List[PoolConfig], pool: String, claim: Optional[Shape]) -> Optional[Shape]:
    """The shape the placer is told of a host of the pool named `pool` whose
    last hello claimed `claim` and that the registry knows by its row alone;
    none for a pool `pools` does not have."""
    var at = pool_named(pools, pool)
    if at < 0:
        return Optional[Shape]()
    return Optional[Shape](pools[at].told_shape(claim))


def forget_one(pools: List[PoolConfig], mut state: _State, host: HostId, now: Timestamp) -> Bool:
    """Forgets `host` now, binding included, unless it is live (heard within
    its pool's grace) or the registry does not hold it. Answers whether a host
    was forgotten."""
    var at = state.records.find(host)
    if at < 0:
        return False
    ref record = state.records.items[at]
    var grace = pools[pool_slot_of(pools, record)].grace_ms()
    if record.state(now, grace) == HostState.Live:
        return False
    _ = state.book.remove_free(host)
    _ = state.records.drop(host)
    _ = set_remove(state.ending, host)
    return True
