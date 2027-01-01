# =============================================================================
# rows.mojo: the hosts a pass over the queued jobs offers, read from the job
# store before each pass.
#
# The port of crates/js-lease-server/src/sched/jobs_rows.rs (`Agents::offered`
# and what it reads): every host whose `node/` row is live (heard within the
# longest grace of the pools by the store's clock), whichever server took its
# hello, and every host this server's registry holds live. A host is offered
# when its row (or, for a host held here without one, the registry's record)
# says it serves, and no row closes it: no row that says its last listing was
# not clean, no `taint/<host>` row, no binding that holds a taint, no
# `hostmark/<host>` row. A host this server's registry also holds is closed
# too by what the registry holds of it (a taint, a scale-down mark, a release
# under way, a cordon in force). The hosts a taint closes are offered apart, as
# `Offered.tainted`. A `taint/<host>` row of a host this server's registry
# holds, which another server's pass put there, is put on the registry's
# record when the record holds no taint yet, and returned in `Offered.adopted`.
# Each open host carries the mount providers its agent reports down, as this
# server's registry holds them. A host held back by its start streak is not
# offered before its probe time, and from then for one job, and only while it
# holds no live allocation made at or after that time.
#
# Differences from the Rust code:
# - There is no `Agents`: `Offerer` holds what `offered` reads of it (the
#   registry, the platform's providers, the CPU slack and the rows the last read
#   kept), and `offered` takes the job tables.
# - The placer is a `HostSeen` (its `host_seen`); the engine that implements it
#   is not ported, so the tests record the calls.
# - The bindings the store holds (`BindingStore::scan_stored`, not ported) are
#   an argument of `offered` and of `read_rows`: none for a server that keeps
#   them in files.
# - A failed read is the raised `RowsError` carrying the store's words, where
#   Rust's `offered` answers `Err(String)`.
# - `open_to_jobs` (crates/js-sched-placer/src/jobs.rs) is `open_to_jobs` here:
#   the engine's module that holds it is not ported.
# =============================================================================

from std.memory import ArcPointer
from clock import Clock
from js_caps import HostOpenFiles
from js_config.numbers import CpuSlack
from js_jobs import Capacity, HOST_JOB_TAINT, IdSource, JobId, JobStore, JobStoreError, NodeRow
from js_jobs._ordered import OrderedMap, OrderedSet
from js_placer.room import OpenHost
from js_registry import Binding, HostView, Placer, Registry, SessionSource
from js_registry.config_shape import quota_default
from js_registry.ordered import OrderedMap as BindingMap
from js_sched.ceiling import ceiling_of
from js_sched.ordered import OrderedMap as OpenMap
from js_state import Store, StoreTime
from js_types import HostId, HostState, ProviderId, Shape, Timestamp
from js_wire import Phase, Taint

from .caps import reports_host_jobs, reports_load_admission, reports_start_fence
from .host_starts import Admit, admit
from .rank import rank


trait HostSeen:
    """What a pass tells the placement engine of a host it offers: the shape
    the engine places it as. The engine's `SchedPlacer.host_seen`."""

    def host_seen(self, host: HostId, shape: Shape):
        """The engine is told of `host`, placed as `shape`."""
        ...


@fieldwise_init
struct RowsError(Copyable, Movable, Writable):
    """A read of the store failed, said in words: the pass places nothing."""

    var message: String
    """The store's words."""

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct Offered(Copyable, Movable):
    """What a pass offers: the open hosts, the hosts heard from (whose marks of
    whole-host jobs stand), and the taints of other servers' placements this
    server's registry took on."""

    var open: OpenMap[HostId, OpenHost]
    """The hosts that may take a job now, with what each offers."""
    var hello: OrderedSet[HostId]
    """Every host whose row is live, and every host the registry holds live
    with a hello."""
    var tainted: OrderedSet[HostId]
    """The hosts of `hello` a taint closes until it is cleared, none of which is
    open: a `taint/<host>` row, a binding that holds a taint, or a taint on the
    registry's record. Not a host closed only for a passing cause."""
    var adopted: List[Tuple[HostId, JobId]]
    """The `taint/<host>` rows of hosts this registry holds that it took on,
    each with the job that placed there."""

    def __init__(out self):
        """Nothing offered."""
        self.open = OpenMap[HostId, OpenHost]()
        self.hello = OrderedSet[HostId]()
        self.tainted = OrderedSet[HostId]()
        self.adopted = List[Tuple[HostId, JobId]]()


struct RowsRead(Copyable, Movable):
    """The store's rows a pass offers hosts by, with where the store stood when
    they were read."""

    var live: OrderedMap[HostId, NodeRow]
    """The live `node/` rows, by host."""
    var engines: OrderedMap[HostId, Shape]
    """The shape the engine places each live row's host as (`engine_shape`), for
    the rows that have one."""
    var placed: OrderedMap[HostId, Shape]
    """The shape each live row's host is held to at its pool's memory percent
    now (`placed_shape`), for the rows that have one."""
    var taints: OrderedMap[HostId, JobId]
    """The `taint/` rows, by host, with the job that placed there."""
    var marks: OrderedSet[HostId]
    """The hosts a `hostmark/` row marks."""
    var unclean: OrderedSet[HostId]
    """The hosts whose row says their last listing was not clean."""
    var stored: BindingMap[HostId, Binding]
    """The bindings the store holds (none in file mode)."""
    var held_back: OrderedMap[HostId, Admit]
    """The live rows' hosts that their start streak holds back, each with how a
    pass may offer it: not at all (`Admit.HeldBack`) or for one job
    (`Admit.Probe`)."""

    def __init__(out self):
        """No rows."""
        self.live = OrderedMap[HostId, NodeRow]()
        self.engines = OrderedMap[HostId, Shape]()
        self.placed = OrderedMap[HostId, Shape]()
        self.taints = OrderedMap[HostId, JobId]()
        self.marks = OrderedSet[HostId]()
        self.unclean = OrderedSet[HostId]()
        self.stored = BindingMap[HostId, Binding]()
        self.held_back = OrderedMap[HostId, Admit]()


def capacity_of(shape: Shape, slack: CpuSlack) -> Capacity:
    """What a host of `shape` can book under load admission: the shape it is
    booked at (what it reported), with the CPU slack the placement engine
    allows on its cores, which is the most the engine places on it. It is the
    bound of a host whose agent reports load admission; every other host is held
    to `booked_capacity`."""
    var resources = shape.resources()
    var cpu = (
        UInt128(resources.cpu_millis()) * (1000 + UInt128(slack.above_permille)) // 1000
    )
    var capped = UInt64.MAX
    if cpu <= UInt128(UInt64.MAX):
        capped = UInt64(cpu)
    return Capacity(
        cpu_millis=capped,
        memory_bytes=resources.memory_bytes(),
        disk_bytes=resources.disk_bytes(),
        accelerators=resources.gpus(),
        open_files=None,
    )


def booked_capacity(shape: Shape, claim: Optional[Shape]) -> Capacity:
    """What a host whose agent does not report load admission can book: on each
    of CPU, memory, disk and accelerators, the smaller of what the pool's
    `shape` and the `claim` (its hello) offer, with no CPU slack. With no claim,
    what `shape` offers."""
    var booked = shape.resources()
    var cpu = booked.cpu_millis()
    var memory = booked.memory_bytes()
    var disk = booked.disk_bytes()
    var gpus = booked.gpus()
    if claim:
        var offered = claim.value().resources()
        cpu = min(cpu, offered.cpu_millis())
        memory = min(memory, offered.memory_bytes())
        disk = min(disk, offered.disk_bytes())
        gpus = min(gpus, offered.gpus())
    return Capacity(
        cpu_millis=cpu,
        memory_bytes=memory,
        disk_bytes=disk,
        accelerators=gpus,
        open_files=None,
    )


def held_back[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], live: OrderedMap[HostId, NodeRow]
) raises JobStoreError -> OrderedMap[HostId, Admit]:
    """The hosts of the `live` rows whose start streak holds them back now, on
    the store's clock, each with how a pass may offer it: a host whose probe
    time has come is a probe only while it holds no live allocation made at or
    after that time (the probe a pass already placed), and is held back
    otherwise.

    Raises the `JobStoreError` of a read of the store's clock or of a probed
    host's allocations."""
    var now = jobs.now()
    var held = OrderedMap[HostId, Admit]()
    for host in live.keys():
        var row = live.get(host).value().copy()
        var streak = row.record.state.starts.copy()
        var how = admit(streak, now)
        if how == Admit.Open:
            continue
        if how == Admit.Probe:
            var since = StoreTime.ZERO
            if streak.next_probe:
                since = streak.next_probe.value()
            var sent = False
            for made in jobs.live_on(host):
                if made.allocation.created_at >= since:
                    sent = True
            if sent:
                how = Admit.HeldBack
        _ = held.insert(host.copy(), how)
    return held^


def engine_shape[
    P: Placer, Ss: SessionSource, C: Clock
](registry: Registry[P, Ss, C], row: NodeRow) -> Optional[Shape]:
    """The shape the engine places the host of `row` as: the shape the registry
    tells the engine at a hello of the row's claim, the host's whole reported
    memory among it, which the engine cuts to the pool's percent itself. None
    for a row with no booked shape, or of a pool this server does not serve."""
    if not row.record.shape:
        return None
    return registry.told_shape_in(row.record.pool, row.record.claim.copy())


def placed_shape[
    P: Placer, Ss: SessionSource, C: Clock
](registry: Registry[P, Ss, C], row: NodeRow) -> Optional[Shape]:
    """The shape the host of `row` is held to: what its claim reports, its
    memory cut to its pool's memory percent as this server read it; the row's
    own numbers for a row that keeps no claim. None for a row with no booked
    shape, or of a pool this server does not serve.

    The row's own shape is not read for its numbers: the hello cut it to the
    percent of the server that took it, and a server started again at another
    percent takes the session over from the row without a hello."""
    if not row.record.shape:
        return None
    return registry.placement_shape_in(
        row.record.pool, row.record.shape.value().copy(), row.record.claim.copy()
    )


def open_to_jobs(view: HostView, now: Timestamp) -> Bool:
    """Whether the host `view` may take a job at `now`: the registry hears it,
    it serves, it is not tainted, not set aside (for a whole-node request, or to
    be scaled away), not still clearing its last lease and not cordoned."""
    if view.state != HostState.Live:
        return False
    if view.phase != Phase.Serving:
        return False
    if view.taint or view.mark or view.releasing:
        return False
    if view.cordon_until and view.cordon_until.value() > now:
        return False
    return True


def open_here(view: HostView, now: Timestamp, live: Bool) -> Bool:
    """Whether the registry's record of a host, as `view` shows it at `now`,
    leaves it open: no taint, no scale-down mark, no release under way, no
    cordon in force; and, for a host that has no live row (`live` false), the
    registry holds it live and serving (`open_to_jobs`)."""
    if not live:
        return open_to_jobs(view, now)
    var cordoned = Bool(view.cordon_until) and view.cordon_until.value() > now
    return not view.taint and not view.mark and not view.releasing and not cordoned


struct _Seen(Copyable, Movable):
    """What the pass knows of one host before it is offered: the shape it is
    held to, its claim, and whether it serves."""

    var shape: Shape
    var claim: Optional[Shape]
    var open: Bool
    var engine: Optional[Shape]

    def __init__(
        out self, var shape: Shape, var claim: Optional[Shape], open: Bool, var engine: Optional[Shape]
    ):
        self.shape = shape^
        self.claim = claim^
        self.open = open
        self.engine = engine^


def _seen_by_row(
    row: NodeRow, placed: Optional[Shape], engine: Optional[Shape]
) -> Optional[_Seen]:
    """The row's view of a host, held to `placed` and placed by the engine as
    `engine`: open when the host serves. None for a row the engine places no
    host of."""
    if not placed or not engine:
        return None
    return _Seen(
        placed.value().copy(),
        row.record.claim.copy(),
        row.record.state.phase == Phase.Serving,
        engine.copy(),
    )


struct Offerer[P: Placer, Ss: SessionSource, C: Clock](Movable):
    """What `offered` reads of the server: its registry, the platform's
    providers in order, the CPU slack of the engine, and the rows the last read
    kept for the next heartbeat's pass."""

    var registry: Registry[Self.P, Self.Ss, Self.C]
    """The server's registry."""
    var providers: List[ProviderId]
    """The platform's machine providers, first to last."""
    var cpu_slack: CpuSlack
    """The CPU slack of the placement engine."""
    var rows_read: Optional[RowsRead]
    """The rows the last read decoded, taken again at the versions they had."""

    def __init__(
        out self,
        var registry: Registry[Self.P, Self.Ss, Self.C],
        var providers: List[ProviderId],
        cpu_slack: CpuSlack,
    ):
        """An offerer of `registry`'s hosts."""
        self.registry = registry^
        self.providers = providers^
        self.cpu_slack = cpu_slack
        self.rows_read = None

    def offered[
        S: Store, I: IdSource, H: HostSeen
    ](
        mut self,
        jobs: JobStore[S, I],
        placer: H,
        now: Timestamp,
        stored: Optional[BindingMap[HostId, Binding]],
    ) raises RowsError -> Offered:
        """The hosts the next pass offers, read from the job store and this
        server's registry at `now` (the file header says how), with each offered
        host the placer does not know yet told to it. The store's rows are read
        afresh, each `node/` row taken from the last read while it stands at the
        version it had then; `stored` is the bindings the store holds.

        Raises `RowsError` when a read of the store failed, said in words: the
        pass places nothing."""
        var read = self.read_rows(jobs, stored)
        return self.offered_from(read, placer, now)

    def read_rows[
        S: Store, I: IdSource
    ](
        mut self, jobs: JobStore[S, I], stored: Optional[BindingMap[HostId, Binding]]
    ) raises RowsError -> RowsRead:
        """The rows a pass offers by, read now, and kept for the next
        heartbeat's pass."""
        var known = OrderedMap[HostId, NodeRow]()
        if self.rows_read:
            known = self.rows_read.value().live.copy()
        var grace = self.registry.longest_grace()
        var read = RowsRead()
        try:
            for row in jobs.live_nodes_reusing(grace, known):
                _ = read.live.insert(row.record.host.copy(), row.copy())
            for host in read.live.keys():
                var row = read.live.get(host).value().copy()
                var told = engine_shape(self.registry, row)
                if told:
                    _ = read.engines.insert(host.copy(), told.value().copy())
                var held = placed_shape(self.registry, row)
                if held:
                    _ = read.placed.insert(host.copy(), held.value().copy())
            var taints = jobs.host_taints()
            for host in taints.keys():
                _ = read.taints.insert(host.copy(), taints.get(host).value().job.copy())
            var marks = jobs.host_marks()
            for host in marks.keys():
                _ = read.marks.insert(host.copy())
            read.unclean = jobs.unclean_nodes()
            read.held_back = held_back(jobs, read.live)
        except e:
            raise RowsError(String(e))
        if stored:
            read.stored = stored.value().copy()
        self.rows_read = Optional[RowsRead](read.copy())
        return read^

    def offered_from[
        H: HostSeen
    ](self, rows: RowsRead, placer: H, now: Timestamp) -> Offered:
        """`offered` over the rows `read`."""
        # The registry's bindings are the newest of the hosts it holds.
        var bound = self.registry.bindings()
        var views = OrderedMap[HostId, HostView]()
        for view in self.registry.hosts():
            _ = views.insert(view.id.copy(), view.copy())
        var down = self.registry.providers_down()
        var offered = Offered()
        for host in rows.taints.keys():
            var job = rows.taints.get(host).value().copy()
            if views.contains(host):
                var taint = Taint(
                    String(HOST_JOB_TAINT), Optional[String](String(job.as_str())), None
                )
                if self.registry.taint_host(host.copy(), taint^):
                    offered.adopted.append((host.copy(), job.copy()))
        for host in rows.live.keys():
            _ = offered.hello.insert(host.copy())
        for view in views.values():
            if view.state == HostState.Live and view.claim:
                _ = offered.hello.insert(view.id.copy())
        for host in offered.hello.keys():
            var view = views.get(host)
            var row = rows.live.get(host)
            var binding = bound.get(host)
            if not binding:
                binding = rows.stored.get(host)
            var bound_taint = Bool(binding) and Bool(binding.value().taint())
            var held_taint = Bool(view) and Bool(view.value().taint)
            if bound_taint or held_taint or rows.taints.contains(host):
                _ = offered.tainted.insert(host.copy())
            # A host is offered because it has a live row or the registry holds
            # it live, so one with no row has a view.
            var seen = Optional[_Seen]()
            if row:
                seen = _seen_by_row(row.value(), rows.placed.get(host), rows.engines.get(host))
            elif view:
                seen = _Seen(
                    view.value().shape.copy(), view.value().claim.copy(), True, None
                )
            if not seen:
                continue
            var closed = (
                rows.taints.contains(host) or rows.marks.contains(host) or bound_taint
            )
            closed = closed or rows.unclean.contains(host)
            var how = Admit.Open
            var kept = rows.held_back.get(host)
            if kept:
                how = kept.value()
            closed = closed or how == Admit.HeldBack
            var here = True
            if view:
                here = open_here(view.value(), now, Bool(row))
            if not (seen.value().open and not closed and here):
                continue
            # A host of a provider the Default platform does not list is no
            # candidate here.
            var ranked = rank(self.providers, binding)
            if not ranked:
                continue
            # The engine was told of a host this registry holds live at its
            # hello here.
            var held_live = Bool(view) and view.value().state == HostState.Live
            if seen.value().engine and not held_live:
                placer.host_seen(host.copy(), seen.value().engine.value().copy())
            var offer = OpenHost()
            var load_admission = False
            var open_files = Optional[HostOpenFiles]()
            if seen.value().claim:
                ref caps = seen.value().claim.value().capabilities()
                load_admission = reports_load_admission(caps)
                offer.ceiling = ceiling_of(caps)
                offer.host_jobs = reports_host_jobs(caps)
                offer.start_fence = reports_start_fence(caps)
                offer.quota_disk_bytes = quota_default(caps)
                open_files = HostOpenFiles.of(caps)
            var capacity: Capacity
            if load_admission:
                capacity = capacity_of(seen.value().shape, self.cpu_slack)
            else:
                capacity = booked_capacity(seen.value().shape, seen.value().claim.copy())
            # A host that reports an open-file table books its jobs' open files
            # against it.
            if open_files:
                capacity.open_files = Optional[UInt64](open_files.value().budget())
            offer.load_admission = load_admission
            offer.rank = ranked^
            offer.capacity = Optional[Capacity](capacity^)
            offer.open_files = open_files^
            var listed = down.get(host)
            if listed:
                offer.providers_down = listed.value().copy()
            if how == Admit.Probe:
                offer.start_limit = Optional[UInt32](UInt32(1))
            offered.open.insert(host.copy(), offer^)
        return offered^
