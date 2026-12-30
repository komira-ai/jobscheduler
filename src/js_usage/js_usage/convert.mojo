# =============================================================================
# convert.mojo: conversions into the types admission reads
# (`js_types.sched.usage`) and back.
#
# The port of crates/js-usage/src/convert.rs, whose `From` and `TryFrom` impls
# are free functions here, named for what they make: `lease_minute_of`,
# `lease_clock_of`, `node_load_of`, `minute_in_of`, `clock_in_of`,
# `load_in_of` and `curve_of`. The scheduler's lease id (`js_types.sched`) and
# this package's (`js_types`) carry the same pair and stay apart until the
# scheduler moves into this repository: `sched_lease` and `input_lease` convert
# them.
#
# Differences from the Rust code: `minute_in_of`, `load_in_of` and `curve_of`
# raise `MinuteTooLarge` or `CurveTooLong` where Rust's `TryFrom` returns it in
# an `Err`.
# =============================================================================

from js_types import LeaseId
from js_types.sched import LeaseId as SchedLeaseId
from js_types.sched.usage import (
    Curve,
    CurveTooLong,
    LeaseClock,
    LeaseMinute,
    NodeLoad,
)

from .error import MinuteTooLarge
from .curve_fit import Fit
from .input import ClockIn, LoadIn, MinuteIn


def sched_lease(id: LeaseId) -> SchedLeaseId:
    """The scheduler's form of a lease id. The two types carry the same
    pair."""
    return SchedLeaseId.from_root(id)


def input_lease(id: SchedLeaseId) -> LeaseId:
    """The recorder's form of a lease id; the reverse of `sched_lease`."""
    return id.to_root()


def lease_minute_of(m: MinuteIn) -> LeaseMinute:
    """The scheduler's form of a lease minute; the minute index is widened."""
    return LeaseMinute(
        lease=sched_lease(m.lease),
        minute=UInt32(m.minute),
        cpu_mean_millis=m.mean_cores_milli,
        cpu_peak_window_millis=m.peak_window_milli,
        ws_max_bytes=m.working_set_max_bytes,
    )


def lease_clock_of(c: ClockIn) -> LeaseClock:
    """The scheduler's form of a lease clock."""
    return LeaseClock(
        lease=sched_lease(c.lease), started_mono_usec=c.started_mono_usec
    )


def node_load_of(l: LoadIn) -> NodeLoad:
    """The scheduler's form of a usage input. What a `LoadIn` does not carry is
    0: the active file pages of the working set (so none is taken off it), and
    the host's swap in use, the throttled time and the CPU pressure, which read
    as not measured; the jobs' and the other memory are not measured."""
    var covered = List[SchedLeaseId]()
    for i in range(len(l.covered)):
        covered.append(sched_lease(l.covered[i]))
    var clocks = List[LeaseClock]()
    for i in range(len(l.clocks)):
        clocks.append(lease_clock_of(l.clocks[i]))
    var minutes = List[LeaseMinute]()
    for i in range(len(l.minutes)):
        minutes.append(lease_minute_of(l.minutes[i]))
    return NodeLoad(
        seq=l.seq,
        mono_usec=l.mono_usec,
        cpu_usage_usec=l.cpu_usage_usec,
        memory_working_set_bytes=l.working_set_bytes,
        memory_active_file_bytes=0,
        host_swap_used_bytes=0,
        jobs_memory_bytes=Optional[UInt64](),
        nonjob_memory_bytes=Optional[UInt64](),
        covered=covered^,
        actions_cpu_limited=l.actions_cpu_limited,
        cpu_throttled_usec=0,
        cpu_pressure_some_total_usec=0,
        lease_clocks=clocks^,
        minutes=minutes^,
    )


def minute_in_of(m: LeaseMinute) raises MinuteTooLarge -> MinuteIn:
    """The recorder's form of a lease minute. Raises `MinuteTooLarge` when the
    minute index is above `UInt16.MAX`. An index above `TAIL_MINUTE` that does
    fit is carried as it is; the recorder counts it invalid."""
    if m.minute > UInt32(UInt16.MAX):
        raise MinuteTooLarge(minute=m.minute)
    return MinuteIn(
        lease=input_lease(m.lease),
        minute=UInt16(m.minute),
        mean_cores_milli=m.cpu_mean_millis,
        peak_window_milli=m.cpu_peak_window_millis,
        working_set_max_bytes=m.ws_max_bytes,
    )


def clock_in_of(c: LeaseClock) -> ClockIn:
    """The recorder's form of a lease clock."""
    return ClockIn(
        lease=input_lease(c.lease), started_mono_usec=c.started_mono_usec
    )


def load_in_of(n: NodeLoad) raises MinuteTooLarge -> LoadIn:
    """The reading a `Recorder` takes, from the scheduler's form of it: the
    reverse of `node_load_of`, so a caller holding a `NodeLoad` need not map the
    fields itself.

    A `LoadIn` does not carry the active file pages, the throttled time or the
    CPU pressure, so those three are dropped: `NodeLoad` to `LoadIn` and back
    returns the same value only when they are 0, and `LoadIn` to `NodeLoad` and
    back always does. The order of the covered leases, clocks and minutes is
    kept.

    A lease minute is a `UInt32` here and a `UInt16` in a `MinuteIn`; the
    narrowing is checked and never truncated or clamped, so no minute is
    silently moved to another one. Raises `MinuteTooLarge` for the first lease
    minute whose index is above `UInt16.MAX`; the whole reading is refused."""
    var covered = List[LeaseId]()
    for i in range(len(n.covered)):
        covered.append(input_lease(n.covered[i]))
    var minutes = List[MinuteIn]()
    for i in range(len(n.minutes)):
        minutes.append(minute_in_of(n.minutes[i]))
    var clocks = List[ClockIn]()
    for i in range(len(n.lease_clocks)):
        clocks.append(clock_in_of(n.lease_clocks[i]))
    return LoadIn(
        seq=n.seq,
        mono_usec=n.mono_usec,
        cpu_usage_usec=n.cpu_usage_usec,
        working_set_bytes=n.memory_working_set_bytes,
        actions_cpu_limited=n.actions_cpu_limited,
        covered=covered^,
        minutes=minutes^,
        clocks=clocks^,
    )


def curve_of(fit: Fit) raises CurveTooLong -> Curve:
    """The curve of a fit: its points, from its runs; one whose cores were not
    learned is a memory-only curve. A fit holds at most 64 points by
    construction; the limit is checked anyway and is never cut to fit. Raises
    `CurveTooLong`."""
    if fit.cores_learned:
        return Curve.new(fit.points.copy(), fit.runs)
    return Curve.memory_only(fit.points.copy(), fit.runs)
