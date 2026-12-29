# =============================================================================
# recorder_kit.mojo: what the tests of the recorder share: the readings they
# feed it and the checks they make of what it hands out.
#
# Test support, part of the package for the reason `js_usage.testkit` is (a test
# file cannot export what the others import). The port of the helpers at the top
# of crates/js-usage/tests/recorder.rs (`load`, `minute_in`, `with_minutes`,
# `based`, `due`, the constants `SEC`, `BIG` and `UNKNOWN`) and of `lease` of
# tests/common/mod.rs.
#
# Differences from the Rust code: `BIG` and `UNKNOWN` are the functions `big`
# and `unknown`; a node minute's host is read with `HostMinute.host`.
# =============================================================================

from js_types import HostId, LeaseId

from .input import ClockIn, LoadIn, MinuteIn
from .minute import NodeMinute
from .recorder import Recorder
from .recorder_types import Limits, Observed
from .testkit import host

# Microseconds in a second.
comptime SEC: UInt64 = 1_000_000


def secs(n: UInt64) -> UInt64:
    """`n` seconds, in microseconds."""
    return n * SEC


def big() -> Limits:
    """A node of 8 threads and 64 GiB."""
    return Limits(threads=8, memory_bytes=UInt64(64) << 30)


def unknown() -> Limits:
    """A node whose capacity the server does not know."""
    return Limits(threads=0, memory_bytes=0)


def lease(term: UInt64, seq: UInt64) -> LeaseId:
    """The lease with this term and sequence."""
    return LeaseId.new(term, seq)


def load(seq: UInt64, mono: UInt64, cpu: UInt64, ws: UInt64) -> LoadIn:
    """A reading with no lease records."""
    return LoadIn(
        seq=seq,
        mono_usec=mono,
        cpu_usage_usec=cpu,
        working_set_bytes=ws,
        actions_cpu_limited=False,
        covered=List[LeaseId](),
        minutes=List[MinuteIn](),
        clocks=List[ClockIn](),
    )


def minute_in(
    l: UInt64, minute: UInt16, mean: UInt32, peak: UInt32, ws: UInt64
) -> MinuteIn:
    """A lease minute of lease `(1, l)`."""
    return MinuteIn(
        lease=lease(1, l),
        minute=minute,
        mean_cores_milli=mean,
        peak_window_milli=peak,
        working_set_max_bytes=ws,
    )


def with_minutes(var l: LoadIn, var minutes: List[MinuteIn]) -> LoadIn:
    """`l` carrying `minutes`."""
    l.minutes = minutes^
    return l^


def one(m: MinuteIn) -> List[MinuteIn]:
    """A list of the one lease minute `m`."""
    var out = List[MinuteIn]()
    out.append(m)
    return out^


def verdict(
    mut r: Recorder,
    name: String,
    epoch: UInt64,
    reading: LoadIn,
    limits: Limits,
    now: UInt64,
) raises -> Observed:
    """What `r` did with `reading` of node `name`."""
    return r.observe(host(name), epoch, reading, limits, now).observed


def based() raises -> Recorder:
    """A recorder whose node `h` has its baseline at seq 1, mono 100 s, cpu 0."""
    var r = Recorder()
    _ = verdict(r, "h", 7, load(1, secs(100), 0, 0), big(), 500)
    return r^


def due(mut r: Recorder, now: UInt64) -> List[NodeMinute]:
    """The node minutes `r` closes by `now`, without their hosts."""
    var out = List[NodeMinute]()
    var rows = r.node_minutes_due(now)
    for i in range(len(rows)):
        out.append(rows[i].minute)
    return out^
