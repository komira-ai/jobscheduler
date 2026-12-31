# =============================================================================
# input.mojo: the plain values a reading arrives as.
#
# The port of crates/js-usage/src/input.rs. The server converts the agent's
# wire form into these (this package depends on no wire package), with every
# lease id already parsed to a `LeaseId`. They hold integers only.
#
# Differences from the Rust code: none besides the Mojo spelling (`Vec` is
# `List`).
# =============================================================================

from js_types import LeaseId

# The last minute index a lease series names. A record with this index stands
# for "this minute or any later one": the agent folds every later minute into
# it with the maximum of each field, so a receiver merges repeats of it by
# maximum.
comptime TAIL_MINUTE: UInt16 = 63


@fieldwise_init
struct MinuteIn(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """One closed minute of one lease."""

    # The lease.
    var lease: LeaseId
    # Minutes since the lease's start, 0 to `TAIL_MINUTE`.
    var minute: UInt16
    # Mean CPU over the minute's observed span, in millicores.
    var mean_cores_milli: UInt32
    # The busiest window's CPU in the minute, in millicores; never below the
    # mean.
    var peak_window_milli: UInt32
    # The largest working set seen in the minute, in bytes.
    var working_set_max_bytes: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lease == other.lease
            and self.minute == other.minute
            and self.mean_cores_milli == other.mean_cores_milli
            and self.peak_window_milli == other.peak_window_milli
            and self.working_set_max_bytes == other.working_set_max_bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct ClockIn(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """When one running lease started, on the node's own monotonic clock."""

    # The lease.
    var lease: LeaseId
    # Its start, in microseconds on the agent's clock.
    var started_mono_usec: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lease == other.lease
            and self.started_mono_usec == other.started_mono_usec
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct LoadIn(Copyable, Movable, Equatable):
    """One reading of a node's actions cgroup, with the lease records that
    came with it."""

    # Counts readings within one agent process; each is one more than the last.
    var seq: UInt64
    # The agent's monotonic clock in microseconds when the reading was taken.
    var mono_usec: UInt64
    # Cumulative CPU busy time of the whole host, in microseconds (the actions
    # cgroup's CPU time from an agent of an earlier release, which sends no
    # host counter).
    var cpu_usage_usec: UInt64
    # The working set of the actions cgroup, in bytes.
    var working_set_bytes: UInt64
    # Whether the actions cgroup has a CPU limit.
    var actions_cpu_limited: Bool
    # Leases that ran for the whole window since the previous reading.
    var covered: List[LeaseId]
    # Closed lease minutes, oldest first.
    var minutes: List[MinuteIn]
    # When each running lease started, on the agent's clock.
    var clocks: List[ClockIn]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.seq == other.seq
            and self.mono_usec == other.mono_usec
            and self.cpu_usage_usec == other.cpu_usage_usec
            and self.working_set_bytes == other.working_set_bytes
            and self.actions_cpu_limited == other.actions_cpu_limited
            and self.covered == other.covered
            and self.minutes == other.minutes
            and self.clocks == other.clocks
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
