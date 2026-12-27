# =============================================================================
# load.mojo: the slot constants of the load score and `Charge`, a charge or a
# load at one slot.
#
# The part of crates/js-sched/src/load.rs that admission reads: the horizon
# and its slots, the bounds of the score's settings that `LoadConfig` keeps
# its values within, and `Charge`. The score itself (`Scorer`, `ScoreConfig`,
# the fit and its tie-breaks) is the load-and-scoring step's, which extends
# this module.
# =============================================================================

# `H`: the minutes ahead the score looks, as the predicate does.
comptime HORIZON: Int = 30

# The slots the predicate charges: minutes `0..=HORIZON`, then the `H+` slot.
comptime SLOTS: Int = HORIZON + 2

# The index of the `H+` slot: every lease charged its remaining maximum from
# `HORIZON` on.
comptime H_PLUS: Int = HORIZON + 1

# The largest `--placement-score-balance`.
comptime MAX_BALANCE: UInt32 = 4

# The largest `--placement-pack-limit`, in thousandths of a worker's capacity:
# 1.0x.
comptime MAX_PACK_LIMIT_PERMILLE: UInt32 = 1000

# The default `--placement-pack-limit`, in thousandths of a worker's capacity:
# 0.5x.
comptime DEFAULT_PACK_LIMIT_PERMILLE: UInt32 = 500


@fieldwise_init
struct Charge(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """A charge or a load at one slot: CPU in millicores, memory in bytes."""

    # Millicores.
    var cpu_millis: UInt64
    # Bytes.
    var memory_bytes: UInt64

    @staticmethod
    def default() -> Self:
        """No CPU and no memory."""
        return Self(cpu_millis=0, memory_bytes=0)

    def __eq__(self, other: Self) -> Bool:
        return self.cpu_millis == other.cpu_millis and self.memory_bytes == other.memory_bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
