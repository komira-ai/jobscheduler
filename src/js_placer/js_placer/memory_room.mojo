# =============================================================================
# memory_room.mojo: the one figure of the memory room the curve table reads.
#
# The port of crates/js-sched-placer/src/memory_room.rs (`FOR_LIFE_MS` only).
#
# Differences from Rust:
#   - Nothing else of memory_room.rs is here: `HostCharge` and the engine's
#     walk of the room read the `Engine`, which is not ported.
# =============================================================================

# How long, in milliseconds, a job charged for its life holds its figure: so
# long that no host has room again where it ends.
comptime FOR_LIFE_MS: UInt64 = UInt64(1) << 62
