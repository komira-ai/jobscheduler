# =============================================================================
# metrics_snapshot.mojo: what a scrape reads of the server, one part after
# another: the jobs that have not ended, the hosts with what is booked on each,
# and the placer's views.
#
# The port of `JobsSeen`, `Split`, `HostSeen` and `Snapshot` of
# crates/js-lease-server/src/metrics/render.rs and of `read_jobs`,
# `orphans_seen`, `combine`, `Bookings`, `bookings` and `host_seen` of scrape.rs.
#
# A scrape reads the jobs that have not ended, the pending callbacks' entries,
# the node rows and the live allocations: what it costs grows with the work in
# hand and the hosts, never with the ended jobs the store keeps. The parts are
# read one after another, not in one transaction: a job placed between two reads
# can show as queued while its booking already counts.
#
# Differences from the Rust code:
# - A duration is nanoseconds.
# - The hosts are the registry's `HostView`s (`Registry.hosts`), which are what
#   Rust's `HostEntry::registered` is built from: the shape's CPU and memory
#   are those of the view's shape, the pressure that of its load. The hosts of
#   the job store's node rows that this server's registry does not hold
#   (`listing_with_rows`) are not in `GET /metrics`, as in Rust (`listing`).
# - `snapshot` is the three reads in one call for a program that has them
#   (`read_jobs`, `placer_views`, `combine`); a program with no job service
#   or no placer gives `combine` none.
# - A host label is the host's id text.
# =============================================================================

from clock import Clock
from js_jobs import AllocationRecord, Booked, IdSource, JobState, JobStore, JobStoreError, NodeRow
from js_placer import CurveView, MemoryShadowView, SumView, Telemetry
from js_placer.placer import SchedPlacer
from js_registry import HostView
from js_state import Store, StoreTime
from js_types import HostId, HostMark, HostState


@fieldwise_init
struct OrphanSeen(Copyable, Movable):
    """A host that holds orphans: how many, and how long the oldest has been
    listed."""

    var host: String
    """The host's id."""
    var count: UInt64
    """How many jobs it lists that the job store holds no record of."""
    var oldest_ns: UInt64
    """How long the oldest has been listed, by the store's clock."""


struct JobsSeen(Copyable, Movable):
    """What a scrape read of the job tables."""

    var by_state: List[UInt64]
    """The jobs that have not ended, by state: queued, placed, starting,
    running."""
    var oldest_queued_ns: UInt64
    """How long the oldest queued job has waited since its submit."""
    var callbacks_pending: UInt64
    """The completion callbacks not yet delivered, abandoned or expired."""
    var orphans: List[OrphanSeen]
    """The hosts that hold orphans."""

    def __init__(out self):
        """Nothing read."""
        self.by_state = List[UInt64]()
        for _ in range(4):
            self.by_state.append(0)
        self.oldest_queued_ns = 0
        self.callbacks_pending = 0
        self.orphans = List[OrphanSeen]()

    def count(mut self, state: JobState, waited_ns: UInt64):
        """Counts one job in `state` that has waited `waited_ns` since its
        submit; a job that has ended is counted under no state."""
        var slot = -1
        if state == JobState.Queued:
            slot = 0
        elif state == JobState.Placed:
            slot = 1
        elif state == JobState.Starting:
            slot = 2
        elif state == JobState.Running:
            slot = 3
        if slot < 0:
            return
        self.by_state[slot] += 1
        if state == JobState.Queued and waited_ns > self.oldest_queued_ns:
            self.oldest_queued_ns = waited_ns


@fieldwise_init
struct Split(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """Booked and free, of one resource of a host."""

    var booked: UInt64
    """What is booked."""
    var free: UInt64
    """What is free."""

    def __eq__(self, other: Self) -> Bool:
        return self.booked == other.booked and self.free == other.free


def split_of(total: UInt64, booked: UInt64) -> Split:
    """`booked` of `total`; none is free once all is booked (a CPU slack books
    past it)."""
    var free = total - booked if total > booked else UInt64(0)
    return Split(booked, free)


struct HostSeen(Copyable, Movable):
    """What a scrape read of one host."""

    var host: HostId
    """The host."""
    var cpu: Split
    """In thousandths of a core: booked is the host's sum now when the placer
    books it by curve, the sum of its allocations' flat bookings otherwise."""
    var memory: Split
    """In bytes: booked is the host's memory sum now when the placer judges its
    memory by curve, the sum of its allocations' flat bookings otherwise."""
    var cpu_flat: UInt64
    """The sum of the host's allocations' flat bookings of CPU."""
    var memory_flat: UInt64
    """The sum of the host's allocations' flat bookings of memory."""
    var cpu_sum: Optional[SumView]
    """The host's CPU sum as the placer's last walk ended, for a host booked by
    curve."""
    var memory_sum: Optional[SumView]
    """The host's memory sum as the placer's last walk ended, for a host whose
    memory it judges by curve."""
    var mark: Optional[HostMark]
    """How the host is set aside."""
    var live: Bool
    """Whether the registry lists the host live."""
    var cpu_pressure_some_usec: Optional[UInt64]
    """The host's cumulative CPU pressure (some) time in microseconds; none for
    a host with no load reported."""
    var actions_oom_events: Optional[UInt64]
    """How many times the OOM killer ran for the limit of the host's actions
    control group; none for a host that reported none."""
    var host_swap_used_bytes: Optional[UInt64]
    """The host's swap in use, in bytes; none for a host that reported none."""
    var agent_version: Optional[String]
    """The version of the agent program whose hello began the host's session;
    none for a host that reported none and for a lost host."""
    var agent_start_secs: Optional[UInt64]
    """When that agent program started, in whole seconds since the Unix epoch;
    none for a host that reported none and for a lost host."""
    var agent_rss_bytes: Optional[UInt64]
    """The agent process's own resident memory, in bytes; none for a host that
    reported none and for a lost host."""

    def __init__(out self, var host: HostId):
        """A host that is live, has no mark, has nothing booked (of 0 CPU and
        0 memory) and reported nothing."""
        self.host = host^
        self.cpu = Split(0, 0)
        self.memory = Split(0, 0)
        self.cpu_flat = 0
        self.memory_flat = 0
        self.cpu_sum = Optional[SumView]()
        self.memory_sum = Optional[SumView]()
        self.mark = Optional[HostMark]()
        self.live = True
        self.cpu_pressure_some_usec = Optional[UInt64]()
        self.actions_oom_events = Optional[UInt64]()
        self.host_swap_used_bytes = Optional[UInt64]()
        self.agent_version = Optional[String]()
        self.agent_start_secs = Optional[UInt64]()
        self.agent_rss_bytes = Optional[UInt64]()


struct Snapshot(Movable):
    """What a scrape read: the job tables (none without the job service), the
    hosts, the curve view of the placer (none under `--placement-curves off`;
    under `shadow` it has the class counts and no host peaks), its memory
    shadow (none unless it runs, under `shadow` and `on`) and the placer's
    telemetry (none without a placer)."""

    var jobs: Optional[JobsSeen]
    var hosts: List[HostSeen]
    var curves: Optional[CurveView]
    var telemetry: Optional[Telemetry]
    var memory: Optional[MemoryShadowView]

    def __init__(out self):
        """A scrape of no job tables, no hosts and no placer."""
        self.jobs = Optional[JobsSeen]()
        self.hosts = List[HostSeen]()
        self.curves = Optional[CurveView]()
        self.telemetry = Optional[Telemetry]()
        self.memory = Optional[MemoryShadowView]()


struct PlacerViews(Movable):
    """What a scrape reads of the placer, in one go."""

    var curves: Optional[CurveView]
    var memory: Optional[MemoryShadowView]
    var telemetry: Optional[Telemetry]

    def __init__(out self):
        """No placer: nothing read."""
        self.curves = Optional[CurveView]()
        self.memory = Optional[MemoryShadowView]()
        self.telemetry = Optional[Telemetry]()


struct JobsRead(Movable):
    """What the job tables gave a scrape: the jobs seen, and the live
    allocations the hosts' bookings are summed from."""

    var seen: JobsSeen
    var live: List[AllocationRecord]

    def __init__(out self, var seen: JobsSeen, var live: List[AllocationRecord]):
        """The reading of `seen` and `live`."""
        self.seen = seen^
        self.live = live^


def orphans_seen(rows: List[NodeRow], now: StoreTime) -> List[OrphanSeen]:
    """The hosts of `rows` that hold orphans at `now`, in row order, each with
    how many and how long the oldest has been listed."""
    var held = List[OrphanSeen]()
    for i in range(len(rows)):
        ref orphans = rows[i].record.state.orphans
        if len(orphans) == 0:
            continue
        var first = orphans.value_at(0).first_seen
        for j in range(1, len(orphans)):
            var seen = orphans.value_at(j).first_seen
            if seen < first:
                first = seen
        held.append(
            OrphanSeen(rows[i].record.host.as_str(), UInt64(len(orphans)), now.since(first))
        )
    return held^


def read_jobs[S: Store, I: IdSource](jobs: JobStore[S, I]) raises JobStoreError -> JobsRead:
    """Reads the job tables a scrape reads: the jobs that have not ended, the
    pending callbacks, the node rows and the live allocations. A read that
    fails fails the scrape."""
    var now = jobs.now()
    var seen = JobsSeen()
    var unended = jobs.unended()
    for i in range(len(unended)):
        seen.count(unended[i].state, now.since(unended[i].submitted_at))
    seen.callbacks_pending = jobs.callbacks_pending()
    var nodes = jobs.nodes()
    seen.orphans = orphans_seen(nodes.rows, nodes.now)
    return JobsRead(seen^, jobs.live_allocations())


def placer_views[C: Clock & Copyable](placer: SchedPlacer[C]) -> PlacerViews:
    """What a scrape reads of `placer`: its telemetry, its curve view and its
    memory shadow."""
    var views = PlacerViews()
    views.telemetry = Optional[Telemetry](placer.telemetry())
    views.curves = placer.curve_view()
    views.memory = placer.memory_shadow_view()
    return views^


@fieldwise_init
struct Bookings(Movable):
    """What is booked on one host."""

    var cpu: Split
    var memory: Split
    var cpu_flat: UInt64
    var memory_flat: UInt64
    var cpu_sum: Optional[SumView]
    var memory_sum: Optional[SumView]


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    if b > UInt64.MAX - a:
        return UInt64.MAX
    return a + b


def bookings(
    host: HostId,
    whole_cpu: UInt64,
    whole_memory: UInt64,
    live: List[AllocationRecord],
    curves: Optional[CurveView],
    memory: Optional[MemoryShadowView],
) -> Bookings:
    """What is booked on `host` of a whole of `whole_cpu` and `whole_memory`:
    the flat bookings of its live allocations (a booking of the whole host
    counts as the host's whole), and the placer's sums when it books the host
    by curve. Booked is the sum now where the placer has one, the flat figure
    otherwise."""
    var cpu = UInt64(0)
    var flat_memory = UInt64(0)
    for i in range(len(live)):
        if live[i].host != host:
            continue
        if live[i].booked.is_shape():
            cpu = _sat_add(cpu, live[i].booked.cpu_millis)
            flat_memory = _sat_add(flat_memory, live[i].booked.memory_bytes)
        else:
            cpu = _sat_add(cpu, whole_cpu)
            flat_memory = _sat_add(flat_memory, whole_memory)
    var cpu_sum = Optional[SumView]()
    if curves:
        cpu_sum = curves.value().host_sums.get(host)
    var memory_sum = Optional[SumView]()
    if memory:
        var shadow = memory.value().hosts.get(host)
        if shadow:
            memory_sum = shadow.value().judged
    return Bookings(
        split_of(whole_cpu, cpu_sum.value().now if cpu_sum else cpu),
        split_of(whole_memory, memory_sum.value().now if memory_sum else flat_memory),
        cpu,
        flat_memory,
        cpu_sum,
        memory_sum,
    )


def host_seen(
    view: HostView,
    live: List[AllocationRecord],
    curves: Optional[CurveView],
    memory: Optional[MemoryShadowView],
) -> HostSeen:
    """What a scrape reads of the host `view` shows: its bookings, its mark and
    what its agent reported. A lost host's agent is not known to be running, so
    what it said of itself is not shown."""
    var resources = view.shape.resources()
    var booked = bookings(
        view.id, resources.cpu_millis(), resources.memory_bytes(), live, curves, memory
    )
    var running = view.state != HostState.Lost
    var seen = HostSeen(view.id.copy())
    seen.cpu = booked.cpu
    seen.memory = booked.memory
    seen.cpu_flat = booked.cpu_flat
    seen.memory_flat = booked.memory_flat
    seen.cpu_sum = booked.cpu_sum
    seen.memory_sum = booked.memory_sum
    seen.mark = view.mark
    seen.live = view.state == HostState.Live
    if view.load:
        seen.cpu_pressure_some_usec = Optional[UInt64](view.load.value().cpu_pressure_some_total_usec)
    seen.actions_oom_events = view.actions_oom_events
    seen.host_swap_used_bytes = view.host_swap_used_bytes
    if running:
        seen.agent_version = view.agent_version.copy()
        seen.agent_start_secs = view.agent_start_secs
        seen.agent_rss_bytes = view.agent_rss_bytes
    return seen^


def combine(
    hosts: List[HostView],
    var jobs: Optional[JobsRead],
    var views: PlacerViews,
) -> Snapshot:
    """The snapshot of `hosts` (the registry's listing), the job tables read
    (none without the job service) and the placer's views."""
    var snapshot = Snapshot()
    var live = List[AllocationRecord]()
    if jobs:
        var read = jobs.take()
        live = read.live.copy()
        snapshot.jobs = Optional[JobsSeen](read.seen.copy())
    for i in range(len(hosts)):
        snapshot.hosts.append(host_seen(hosts[i], live, views.curves, views.memory))
    swap(snapshot.curves, views.curves)
    swap(snapshot.telemetry, views.telemetry)
    swap(snapshot.memory, views.memory)
    return snapshot^
