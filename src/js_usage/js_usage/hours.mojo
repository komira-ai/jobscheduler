# =============================================================================
# hours.mojo: wall minutes and the hours they fall in.
#
# The port of the three top-level items of crates/js-usage/src/lib.rs:
# `MINUTES_PER_HOUR`, `hour_of` and `hours_spanned`. The package root
# re-exports them.
# =============================================================================

# Wall minutes in an hour: the unit a node series is stored in (one row per
# hour).
comptime MINUTES_PER_HOUR: UInt64 = 60


def hour_of(minute: UInt64) -> UInt64:
    """The hour since the epoch that wall minute `minute` falls in."""
    return minute // MINUTES_PER_HOUR


def hours_spanned(start: UInt64, end: UInt64) -> UInt64:
    """How many hour rows the wall minutes `start` to `end`, both included,
    touch; 0 when `end` is before `start` (Rust's `from` and `to`)."""
    if end < start:
        return 0
    return hour_of(end) - hour_of(start) + 1
