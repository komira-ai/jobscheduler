# =============================================================================
# testing.mojo: what the tests of this package share: the loads and readings the
# Rust tests build, the profile-name maps of the tests of the sink, and the sink
# over a store that fails on cue.
#
# Test support, part of the package for the reason `js_usage.testkit` is (a test
# file cannot export what the others import). The port of the helpers of the test
# modules of crates/js-lease-server/src/usage_map.rs (`wire`), usage_hub/tests.rs
# (`limits`, `load`) and usage_js/tests.rs (`sink`, `limits`, `reading`, `work`,
# `named`, `finished`).
#
# Differences from the Rust code:
# - Rust's `Flaky` store is `js_usage.testkit.Wrapped` over `Fake`; its `fail`
#   flag is `set_fail_batch` and its `scan_fails` is `set_fail_scan_prefix`.
# - Rust's `named(class, name)` closure is the `ByClass` map and its
#   `|_| Some(name)` closure is `Named`.
# =============================================================================

from std.memory import ArcPointer
from std.os import abort

from js_jobs import IdSource, RandomIds
from js_state import Fake, Store
from js_types import LeaseId
from js_types.sched import WorkKey
from js_usage import (
    ClockIn,
    KeyMap,
    Limits,
    LoadIn,
    MinuteIn,
    ProfileError,
    ProfileKey,
    RunEnd,
    RunMinute,
    RunSeries,
    UsageFault,
)
from js_usage.testkit import Wrapped, fresh_fake
from js_wire import LeaseClock, LeaseMinute, NodeLoad

from .node_usage import NodeUsage

comptime BUDGET: UInt64 = 1 << 20
"""The bytes of profiles the sink of the tests may keep."""


def limits() -> Limits:
    """The capacity the tests book for every host: eight threads and 16 GiB."""
    return Limits(threads=8, memory_bytes=UInt64(1) << 34)


@fieldwise_init
struct WireMinute(Copyable, Movable):
    """A lease minute of a wire load: the lease's text, the minute, the mean
    cores in thousandths and the working set."""

    var lease: String
    var minute: UInt16
    var mean: UInt32
    var ws: UInt64


def wire() -> NodeLoad:
    """The wire load of the tests of the mapping: sequence 7, the lease `3-4`
    covered, with one clock and one minute."""
    var load = NodeLoad(7, 6_000_000, 5_000_000, UInt64(1) << 30)
    load.actions_cpu_limited = True
    load.covered.append("3-4")
    load.clocks.append(LeaseClock(lease_id="3-4", started_mono_usec=1_000_000))
    load.minutes.append(
        LeaseMinute(
            lease_id="3-4",
            minute=2,
            cpu_mean_millis=1500,
            cpu_peak_window_millis=2500,
            ws_max_bytes=UInt64(1) << 29,
        )
    )
    return load^


def wire_load(seq: UInt64, minutes: List[WireMinute]) -> NodeLoad:
    """A wire load with these minutes, as a heartbeat carries it."""
    var load = NodeLoad(seq, 10, 10, 1)
    for i in range(len(minutes)):
        load.minutes.append(
            LeaseMinute(
                lease_id=minutes[i].lease,
                minute=minutes[i].minute,
                cpu_mean_millis=minutes[i].mean,
                cpu_peak_window_millis=minutes[i].mean + 100,
                ws_max_bytes=minutes[i].ws,
            )
        )
    return load^


def reading(seq: UInt64, mono_sec: UInt64, cpu_sec: UInt64) -> LoadIn:
    """A reading of the lease `1-1` with a 4096-byte working set, as the sink
    takes it."""
    var covered = List[LeaseId]()
    covered.append(LeaseId.new(1, 1))
    return LoadIn(
        seq=seq,
        mono_usec=mono_sec * 1_000_000,
        cpu_usage_usec=cpu_sec * 1_000_000,
        working_set_bytes=4096,
        actions_cpu_limited=False,
        covered=covered^,
        minutes=List[MinuteIn](),
        clocks=List[ClockIn](),
    )


def work() -> WorkKey:
    """The work key the tests of the curves ask about."""
    return WorkKey.new("Build/Pool-1", "ab12/34")


def profile(name: String) -> ProfileKey:
    """The key `name`; aborts the test run when it is not a key."""
    try:
        return ProfileKey.parse(name)
    except:
        abort("testing: a valid profile key")  # cov: unreachable every caller passes a valid key


struct ByClass(KeyMap, Copyable):
    """A map that gives every work key of class `class_` the profile `name`, as a
    caller who supplied that name for the runs of the work would."""

    var class_: String
    var name: String

    def __init__(out self, class_: String, name: String):
        """The map of the class `class_` to the profile `name`."""
        self.class_ = class_.copy()
        self.name = name.copy()

    def map(self, key: WorkKey) -> Optional[ProfileKey]:
        """The profile of a work key of the class, else none."""
        if key.class_ != self.class_:
            return None
        return Optional[ProfileKey](profile(self.name))


struct Named(KeyMap, Copyable):
    """A map that gives every work key the profile `name`."""

    var name: String

    def __init__(out self, name: String):
        """The map of every key to the profile `name`."""
        self.name = name.copy()

    def map(self, key: WorkKey) -> Optional[ProfileKey]:
        """The one profile."""
        return Optional[ProfileKey](profile(self.name))


@fieldwise_init
struct Rig(Movable):
    """The sink over a store that fails on cue, and the handle that sets it
    off."""

    var sink: NodeUsage[Wrapped[Fake], RandomIds]
    var flaky: Wrapped[Fake]


def rig() raises ProfileError -> Rig:
    """The sink over an empty in-memory store, and its failure switches."""
    var flaky = Wrapped[Fake](fresh_fake())
    var sink = NodeUsage[Wrapped[Fake], RandomIds](
        ArcPointer[Wrapped[Fake]](flaky.copy()), BUDGET, 0
    )
    return Rig(sink=sink^, flaky=flaky^)


def finished[
    S: Store, I: IdSource
](sink: NodeUsage[S, I], key: ProfileKey, minute: UInt64) raises UsageFault:
    """Ends a clean run under `key` at wall minute `minute`: one minute of 1500
    millicores and a 1 MiB working set."""
    var minutes = List[RunMinute]()
    minutes.append(RunMinute(minute=0, cores_milli=1500, ws_bytes=1 << 20))
    sink.run_ended(
        RunEnd(
            key=key.copy(),
            lease=LeaseId.new(1, 1),
            series=RunSeries(minutes=minutes^, flags=0),
        ),
        minute,
    )


@fieldwise_init
struct SharedRig(Movable):
    """The sink behind a handle, as a usage side is made over it, and the handle
    that sets its store off."""

    var sink: ArcPointer[NodeUsage[Wrapped[Fake], RandomIds]]
    var flaky: Wrapped[Fake]


def shared_rig() raises ProfileError -> SharedRig:
    """The rig of `rig`, with the sink behind an `ArcPointer`."""
    var flaky = Wrapped[Fake](fresh_fake())
    var sink = NodeUsage[Wrapped[Fake], RandomIds](
        ArcPointer[Wrapped[Fake]](flaky.copy()), BUDGET, 0
    )
    return SharedRig(
        sink=ArcPointer[NodeUsage[Wrapped[Fake], RandomIds]](sink^),
        flaky=flaky^,
    )
