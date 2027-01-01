# =============================================================================
# metrics_testing.mojo: the figures the tests of the scrape share: a telemetry
# built by hand (`known_telemetry`), a host as a scrape reads it (`seen_host`)
# and the text of the placement families of a snapshot (`section`).
#
# The port of `known`, `host`, `load_view`, `checks_of` and `section` of
# crates/js-lease-server/src/metrics/telemetry_tests.rs. It is in the package so
# that the tests of the scrape of a known state and of the route read the same
# figures.
# =============================================================================

from js_placer import CurveChecks, HostLoad, ProfileMemory, RatioHistogram, RunFit, Telemetry
from js_placer.telemetry import CheckCounts
from js_sched import LoadCounters, LoadView
from js_server_metrics import Recorder
from js_types import HostId, HostMark

from .metrics_render import render
from .metrics_snapshot import HostSeen, Snapshot, split_of

comptime FIRST = "# HELP js_placement_admissions_total "
"""The first line of the placement families in a scrape."""


def seen_host(
    name: String,
    cpu: UInt64,
    memory: UInt64,
    mark: Optional[HostMark],
    pressure: Optional[UInt64],
    oom: Optional[UInt64],
) raises -> HostSeen:
    """A host as a scrape reads it: `cpu` and `memory` booked of 8000 m and
    1 GiB, live, with the pressure and the OOM count its agent reported."""
    var seen = HostSeen(HostId.new(name))
    seen.cpu = split_of(8000, cpu)
    seen.memory = split_of(UInt64(1) << 30, memory)
    seen.cpu_flat = cpu
    seen.memory_flat = memory
    seen.mark = mark
    seen.cpu_pressure_some_usec = pressure
    seen.actions_oom_events = oom
    return seen^


def load_view(fallback: Bool, measured: Optional[UInt32], working_set: Optional[UInt64]) -> LoadView:
    """How a host is charged: by prediction alone (`fallback`, nothing
    predicted) or by a measurement, with 3 cores and 6 GiB predicted of which
    half a core and 1 GiB are uncovered."""
    return LoadView(
        fallback=fallback,
        measured_cpu_millis=measured,
        measured_newest_cpu_millis=measured,
        measured_busy_cpu_millis=measured,
        working_set_bytes=working_set,
        left_cpu_millis=5000,
        left_memory_bytes=UInt64(1) << 30,
        predicted_cpu_millis=UInt64(0) if fallback else UInt64(3000),
        uncovered_cpu_millis=UInt64(0) if fallback else UInt64(500),
        predicted_memory_bytes=UInt64(0) if fallback else UInt64(6_442_450_944),
        uncovered_memory_bytes=UInt64(0) if fallback else UInt64(1_073_741_824),
        vm_cpu_millis=0,
        vm_memory_bytes=0,
        cold_this_window=0,
        implausible_lease_cpu=False,
        implausible_idle=False,
        unchecked_usec=0,
    )


def _ratio(counts: List[UInt64], sum_permille: UInt64) -> RatioHistogram:
    var held = RatioHistogram()
    held.counts = counts.copy()
    held.sum_permille = sum_permille
    return held^


def _counts(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for value in values:
        out.append(value)
    return out^


def known_telemetry() raises -> Telemetry:
    """A telemetry with a figure of each kind: `host-a` charged by its
    measurement, `host-b` by prediction alone with no measurement."""
    var telemetry = Telemetry()
    telemetry.counters = LoadCounters()
    telemetry.counters.admitted = 7
    telemetry.counters.admitted_fallback = 3
    telemetry.counters.admitted_cold = 2
    telemetry.counters.scored = 5
    telemetry.counters.chose_slack = 1
    telemetry.counters.chose_distrusted = 2
    telemetry.counters.chose_concentrated = 3
    telemetry.counters.chose_by_tie_break = 4
    telemetry.counters.score_evaluations = 640
    telemetry.counters.readings_accepted = 20
    telemetry.counters.readings_dropped = 2
    telemetry.counters.floor_windows = 18
    telemetry.counters.floor_binds = 6
    _ = telemetry.hosts.insert(
        HostId.new("host-a"),
        HostLoad(8000, 17_179_869_184, load_view(False, Optional[UInt32](2500), Optional[UInt64](4_294_967_296))),
    )
    _ = telemetry.hosts.insert(
        HostId.new("host-b"),
        HostLoad(8000, 17_179_869_184, load_view(True, Optional[UInt32](), Optional[UInt64]())),
    )
    telemetry.fit = RunFit()
    telemetry.fit.cpu_mean_over_booked = _ratio(_counts(0, 1, 0, 2, 0, 0, 0, 0, 0, 1), 8400)
    telemetry.fit.cpu_peak_over_mean = _ratio(_counts(0, 0, 0, 0, 0, 0, 1, 0, 0, 0), 1750)
    telemetry.fit.memory_kills = 2
    telemetry.checks = CurveChecks(CheckCounts(5, 1, 2, 0, 3, 4, 2), CheckCounts(6, 0, 0, 1, 0, 4, 1))
    telemetry.profiles = Optional[ProfileMemory](
        ProfileMemory(3_000_000, Optional[UInt64](4_000_000), 3, 1, False, 2)
    )
    return telemetry^


def section(var hosts: List[HostSeen], var telemetry: Optional[Telemetry]) raises -> String:
    """The text of a scrape that read `hosts` and `telemetry`, from its first
    placement family."""
    var seen = Snapshot()
    seen.hosts = hosts^
    seen.telemetry = telemetry^
    var text = render(seen, Recorder())
    var at = text.find(FIRST)
    if not at:
        raise Error("no placement family in the text: " + text)
    var bytes = text.as_bytes()
    return String(StringSlice(unsafe_from_utf8=bytes[at.value() : len(bytes)]))
