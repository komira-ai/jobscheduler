# =============================================================================
# testing_placer.mojo: the placers the pass tests of the sizes run on: a `SchedPlacer` over one host `a`, the pass over the job tables that opens it, and the jobs of 40 classes that book nothing.
#
# Ports the helpers of crates/js-sched-placer/src/sizes_tests.rs and sizes_cold_tests.rs that build a `SchedPlacer`: `pass`, `farm_placer`, `placer_of`, `host_on`, `queue_and_pass`.
#
# Differences from Rust:
#
#   - A placer is built over its own `ManualClock` at zero, which `placer_clock` of a `Placed` gives back, because a `SchedPlacer` here holds a copy of the clock it was built with.
#   - `pass` takes the tables by `mut` and tells its metrics to `Sink`, Rust's `Quiet`.
# =============================================================================

from std.testing import assert_equal

from clock import ManualClock
from js_jobs import Booked, ClientName, JobId, NewJob
from js_placer.engine import Settings
from js_placer.pass_sinks import JobHosts
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs_with
from js_placer.room import OpenHost
from js_placer.sizes_base import ColdCpuOn, ColdMemoryOn, ColdSize
from js_placer.testing import Tables, at, host, spec_of
from js_placer.testing_seen import Sink
from js_sched.ordered import OrderedMap
from js_types import HostId, Resources, Shape, TextMap
from js_types.sched.usage import NodeLoad
from js_whole import WholeNodeConfig

comptime GIB: UInt64 = UInt64(1) << 30


def placer_of(
    cold: ColdSize, memory_on: Optional[ColdMemoryOn], cpu_on: Optional[ColdCpuOn]
) -> SchedPlacer[ManualClock]:
    """A placer whose engine takes `cold` and, when given, the cold memory `memory_on` and the cold CPU `cpu_on` of the operating systems they name, with no host, on a clock at zero."""
    var settings = Settings()
    settings.cold = cold
    var placer = SchedPlacer[ManualClock](settings^, ManualClock())
    if memory_on:
        placer = placer^.with_cold_memory_on(memory_on.value())
    if cpu_on:
        placer = placer^.with_cold_cpu_on(cpu_on.value())
    return placer^


def host_on(placer: SchedPlacer[ManualClock], os: String, cpu_millis: UInt64, memory_bytes: UInt64) raises:
    """Opens host `a` on `placer`: of `os`, `arm64` for `macos` and `x86_64` for any other."""
    var caps = TextMap()
    _ = caps.insert("os", os)
    _ = caps.insert("arch", String("arm64") if os == "macos" else String("x86_64"))
    var resources = Resources.new(cpu_millis, memory_bytes, 0, Optional[String]())
    placer.host_up(host("a"), Shape.new(resources^, caps^))


def farm_placer(cold: ColdSize) raises -> SchedPlacer[ManualClock]:
    """A placer whose engine takes `cold`, over one farm host `a` of 88 cores and 251 GiB, on a clock at zero."""
    var placer = placer_of(cold, Optional[ColdMemoryOn](), Optional[ColdCpuOn]())
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    var resources = Resources.new(88_000, 251 * GIB, 0, Optional[String]())
    placer.host_up(host("a"), Shape.new(resources^, caps^))
    return placer^


def pass_of(placer: SchedPlacer[ManualClock], mut tables: Tables) raises -> List[JobId]:
    """One pass of `placer` over `tables` with `a` open: the jobs it placed."""
    placer.heard(host("a"), Optional[NodeLoad]())
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), OpenHost())
    var sink = Sink()
    var hosts = JobHosts(open^, List[HostId](), List[HostId](), Optional[WholeNodeConfig]())
    return place_jobs_with(placer, tables.jobs, hosts, sink.copy(), sink.copy())


def booked_of(tables: Tables, id: String) raises -> Booked:
    """What the allocation of the job `id` books."""
    return tables.jobs.get_allocation(JobId.parse(id)).value().booked.copy()
