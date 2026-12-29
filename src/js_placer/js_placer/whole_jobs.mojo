# =============================================================================
# whole_jobs.mojo: the two clock conversions of the whole-host pass.
#
# The port of crates/js-sched-placer/src/whole_jobs.rs: `farm_of` and
# `store_of` only. The rest of that file (the whole-host pass of the engine,
# `failed_prepare`) builds the `Engine` and the `Scheduler` and is not here.
#
# Differences from Rust:
#
#   - The store's time is `js_state.StoreTime`, whole nanoseconds in a
#     `UInt64`, not a `Duration`: `store_of` saturates at the largest time
#     where a Rust `Duration` of that many milliseconds would still fit.
# =============================================================================

from js_state import StoreTime
from js_types.sched import FarmTime

# Nanoseconds in a millisecond.
comptime _NS_PER_MS: UInt64 = 1_000_000


def farm_of(at: StoreTime) -> FarmTime:
    """`at` on the scheduler's clock: the store's and the scheduler's both
    count from the Unix epoch in the server, the scheduler's in whole
    milliseconds."""
    return FarmTime.from_millis(at.ns // _NS_PER_MS)


def store_of(at: FarmTime) -> StoreTime:
    """`at` on the store's clock."""
    var millis = at.as_millis()
    if millis > UInt64.MAX // _NS_PER_MS:
        return StoreTime(UInt64.MAX)
    return StoreTime(millis * _NS_PER_MS)
