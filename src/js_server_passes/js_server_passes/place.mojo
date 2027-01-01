# =============================================================================
# place.mojo: the server's pass over the queued jobs.
#
# The port of crates/js-lease-server/src/sched/jobs_pass.rs: `Tainted` (the
# `JobStarts` of the server's pass), `Agents::whole_rules` (`whole_rules`),
# `Agents::place_jobs` (`place_jobs`), `Agents::place_jobs_if_changed`
# (`place_jobs_if_changed`), `Agents::note_inserted` (`note_inserted`) and
# `Agents::pass_over_queue` (`pass_over_queue`).
#
# The pass reads the hosts it offers from the job store and the registry before
# each pass (`Offerer.offered`: every host whose `node/` row is live, whichever
# server took its hello, and every host this server's registry holds live), the
# hosts heard from and the pool's whole-node settings, and hands them to the
# placer's pass (`place_jobs_with`, `place_jobs_if_changed`). Every placement is
# decided again in its own transaction, on the host's rows. A live host that
# holds a taint is offered to no job; the pass logs it once for its taint
# (`TaintSkips`). A job with host isolation taints the host it is placed on:
# the placement commit writes the taint row of the job store; right after it,
# still inside the placer's pass, the taint is put on the registry's record of
# the host (reason `HOST_JOB_TAINT`, run id the job id), which closes the host
# to every other job; the pass returns the hosts it tainted, each with its job.
# One pass of the server runs at a time. A server that drains runs no pass.
#
# Differences from the Rust code:
# - There is no `Agents`: `PlaceServer` holds what the pass reads of it, the
#   `PassServer` of the job pass (the job tables, the registry, the clock, the
#   metrics), the placer, the `Offerer` (the platform's providers, the CPU slack
#   and the rows the last read kept), the taint log and whether the server
#   drains. `pass_over_queue` and its callers are free functions that take it.
# - The pass tells the metrics what Rust's `PassSink` tells them: `PassSink`
#   forwards each placement (`job_placed`, `job_placed_as` with its class), each
#   write that did not commit, where the pass took the job tables from, each
#   refusal, each queue status written and the oldest queued job's wait to the
#   recorder of the server's `PassMetrics`, and adds up the queued jobs the
#   pass examined; the pass tells the recorder its kind, its time and the jobs it
#   examined and placed (`placement_pass_took`), whether it ran, was skipped or
#   failed. The jobs it examined and placed are kept in `PlaceServer.last_pass`
#   (`PassJobs`) as well. The pass is timed by the server's clock, as the job
#   pass is, where Rust's meter reads a monotonic clock of its own.
# - `Tainted.placed` hands the start on to nobody: the held heartbeats and
#   dispatch polls a placement wakes (`Wakes`) are not ported, so a start rides
#   on the host's next heartbeat. `place_jobs` does not answer the poller's debt
#   (`Poller.answer_owed`): the poller is not part of this port.
# - The two warnings (`the hosts could not be read...`, `the queued jobs could
#   not be read...`) go to the `PlaceLog` the server was built with, the sink a
#   test reads back; `placing` is a lock a pass holds from its read of the hosts
#   to its last taint, as Rust's `Agents::placing`.
# - `PlacerSeen` is the `HostSeen` of the placer: `Offerer.offered` tells the
#   engine of the hosts it offers through it.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_config.numbers import CpuSlack
from js_jobs import HOST_JOB_TAINT, IdSource, Inserted, JobClass, JobId
from js_jobs._ordered import OrderedMap as TaintMap
from js_placer.log import LogField, LogLevel, PlaceLog
from js_placer.oldest import OldestQueued
from js_placer.pass_sinks import JobHosts, JobStarts
from js_placer.pass_sinks import PassMetrics as PlacerMetrics
from js_placer.pass_sinks import TablesFrom as PlacedFrom
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs_if_changed as placer_if_changed
from js_placer.placer_passes import place_jobs_with
from js_placer.placer_seen import note_inserted as placer_note_inserted
from js_registry import Placer, Registry, SessionSource
from js_server_metrics import PlacedClass, Recorder, TablesFrom
from js_server_metrics import PlacementPass as PassKind
from js_state import Store
from js_types import HostId, HostState, ProviderId, Shape, Timestamp
from js_whole import WholeNodeConfig
from js_wire import Taint
from sync import SpinMutex

from .job_pass import PassServer
from .metrics import PassMetrics
from .rows import HostSeen, Offerer
from .taint_skips import TaintSkips

# The target of the pass's own lines, as the Rust module path names it.
comptime _TARGET: String = "js_lease_server::sched::jobs_pass"


struct PlacementPass(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Which of the two passes a call runs: the whole queue (`Always`, the tick's)
    or the pass the placement poller runs for a poke (`IfChanged`)."""

    var _v: UInt8

    comptime Always = PlacementPass(_v=0)
    """The pass over the whole queue, whatever changed."""
    comptime IfChanged = PlacementPass(_v=1)
    """The pass skipped when nothing it depends on changed."""

    def __init__(out self, *, _v: UInt8):
        """A kind by its number."""
        self._v = _v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes `always` or `if_changed`."""
        if self._v == 0:
            writer.write("always")
        else:
            writer.write("if_changed")


@fieldwise_init
struct PassJobs(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How many queued jobs a pass examined and placed: those it walked, none for
    a pass that was skipped or whose read failed."""

    var examined: Int
    """The queued jobs the pass examined."""
    var placed: Int
    """The queued jobs the pass placed."""

    def __eq__(self, other: Self) -> Bool:
        return self.examined == other.examined and self.placed == other.placed

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `PassJobs { examined: n, placed: n }`."""
        writer.write("PassJobs { examined: ", self.examined, ", placed: ", self.placed, " }")


struct _Examined(Movable):
    var count: Int

    def __init__(out self):
        self.count = 0


def _placed_class(class_: JobClass) -> PlacedClass:
    """The class family a placement of a job of `class_` is counted in: the
    three classes that have one, and `Other` for the default class and the
    class target, which have none."""
    if class_ == JobClass.Release:
        return PlacedClass.Release
    if class_ == JobClass.PrCheck:
        return PlacedClass.PrCheck
    if class_ == JobClass.MergeQueue:
        return PlacedClass.MergeQueue
    return PlacedClass.Other


def _tables_from(from_: PlacedFrom) -> TablesFrom:
    """The source of the job tables the recorder counts for the source the
    placer's pass names (the two name them in another order)."""
    if from_ == PlacedFrom.Store:
        return TablesFrom.Store
    if from_ == PlacedFrom.Kept:
        return TablesFrom.Kept
    if from_ == PlacedFrom.Submitted:
        return TablesFrom.Submitted
    return TablesFrom.Changed


struct PassSink(PlacerMetrics, Copyable, Movable):
    """What the server's pass tells its metrics, as Rust's `PassSink` does: each
    placement with its class, each write that did not commit, where the pass took
    the job tables from, each refusal by host and reason, each queue status
    written and the oldest queued job's wait go to the recorder of the server's
    `PassMetrics`; the queued jobs the pass examined are added up for `examined`
    (`PassSink`), which the server tells with the pass's time. A copy tells the
    same record."""

    var _metrics: PassMetrics
    var _recorder: Recorder
    var _cell: ArcPointer[_Examined]

    def __init__(out self, metrics: PassMetrics):
        """A sink that counts into `metrics`."""
        self._metrics = metrics.copy()
        self._recorder = metrics.recorder()
        self._cell = ArcPointer[_Examined](_Examined())

    def job_placed(self, waited_ns: UInt64):
        """Counts a placement, `waited_ns` after its job was submitted."""
        self._recorder.job_placed(waited_ns)

    def job_placed_as(self, waited_ns: UInt64, class_: JobClass):
        """Counts a placement of a job of `class_`, `waited_ns` after it was
        submitted: in the queue-wait family, and in its class's."""
        self._recorder.job_placed_as(waited_ns, _placed_class(class_))

    def store_write_failed(self):
        """Counts a write that did not commit."""
        self._metrics.store_write_failed()

    def jobs_examined(self, count: Int):
        """Adds `count` to the queued jobs the pass examined."""
        ref cell = self._cell[]
        if count > Int.MAX - cell.count:
            cell.count = Int.MAX
        else:
            cell.count += count

    def job_tables(self, source: PlacedFrom):
        """Counts that the pass took the job tables from `source`."""
        self._recorder.job_tables(_tables_from(source))

    def refused(self, host: HostId, reason: String):
        """Counts that `host` refused a queued job for `reason`."""
        self._recorder.placement_refused(String(host.as_str()), reason)

    def queue_status_written(self):
        """Counts a queue status the pass wrote for a job it did not place."""
        self._recorder.queue_status_written()

    def oldest_queued(self, oldest: OldestQueued):
        """Keeps the wait of the oldest queued job the pass read, and whether an
        open host had room on the CPU for it, for the next scrape."""
        self._recorder.oldest_queued(oldest.waited_ns, oldest.cpu_room)

    def examined(self) -> Int:
        """How many queued jobs the pass examined."""
        return self._cell[].count


struct Tainted[Pl: Placer, Ss: SessionSource, C: Clock](JobStarts, Copyable, Movable):
    """The `JobStarts` of the server's pass: a taint is put on the registry's
    record of the host as soon as its placement is committed, and the host kept
    when that record had no taint before. A copy tells the same list."""

    var registry: Registry[Self.Pl, Self.Ss, Self.C]
    """The registry the taints are put on."""
    var _hosts: ArcPointer[List[Tuple[HostId, JobId]]]

    def __init__(out self, registry: Registry[Self.Pl, Self.Ss, Self.C], var adopted: List[Tuple[HostId, JobId]]):
        """The starts of a pass over `registry`, whose hosts start with the
        taints of other servers' placements it took on, `adopted`."""
        self.registry = registry.copy()
        self._hosts = ArcPointer[List[Tuple[HostId, JobId]]](adopted^)

    def placed(self, job: JobId, host: HostId):
        """Hands nothing on: a start is built from the job table on the host's
        next heartbeat."""
        pass

    def tainted(self, host: HostId, job: JobId):
        """Puts the taint of a host job on the registry's record of the host,
        and keeps the host with the job when the record had no taint before."""
        var taint = Taint(String(HOST_JOB_TAINT), Optional[String](String(job.as_str())), None)
        var fresh = self.registry.taint_host(host.copy(), taint^)
        if fresh:
            self._hosts[].append((host.copy(), job.copy()))

    def hosts(self) -> List[Tuple[HostId, JobId]]:
        """The hosts the pass tainted, each with its job, in the order of their
        commits, after the taints it took on."""
        return self._hosts[].copy()


struct PlacerSeen[C: Clock & Copyable](HostSeen, Copyable, Movable):
    """The `HostSeen` of a `SchedPlacer`: a host the pass offers that the engine
    does not know is told to it as at a hello."""

    var placer: SchedPlacer[Self.C]
    """The placer told."""

    def __init__(out self, placer: SchedPlacer[Self.C]):
        """The placer `placer`, which a copy shares."""
        self.placer = placer.copy()

    def host_seen(self, host: HostId, shape: Shape):
        """Tells the placer `host`, placed as `shape`."""
        self.placer.host_seen(host.copy(), shape.copy())


struct PlaceServer[S: Store, I: IdSource, Ss: SessionSource, C: Clock & Copyable](Movable):
    """What the server's pass over the queued jobs reads of the server: the
    parts of a heartbeat's and a tick's server (`PassServer`), the placer the
    registry was given, the offerer, the taint log and whether the server
    drains."""

    var server: PassServer[Self.S, Self.I, SchedPlacer[Self.C], Self.Ss, Self.C]
    """The job tables, the registry (which holds the placer), the clock, the
    limits and the metrics."""
    var placer: SchedPlacer[Self.C]
    """The placer of the registry: the one placement engine."""
    var offerer: Offerer[SchedPlacer[Self.C], Self.Ss, Self.C]
    """What the pass reads of the registry and the rows."""
    var taint_skips: TaintSkips
    """The taints of the live hosts the passes have said they skip."""
    var log: PlaceLog
    """Where the pass's warnings go."""
    var draining: Bool
    """Whether the server drains: it runs no pass."""
    var last_pass: PassJobs
    """What the last pass that read the hosts examined and placed."""
    var _placing: ArcPointer[SpinMutex]

    def __init__(
        out self,
        var server: PassServer[Self.S, Self.I, SchedPlacer[Self.C], Self.Ss, Self.C],
        placer: SchedPlacer[Self.C],
        var providers: List[ProviderId],
        cpu_slack: CpuSlack,
        log: PlaceLog,
    ):
        """A server over `server` that places with `placer` (the one its
        registry holds), offering the hosts of the platform's `providers` in
        order, with the engine's `cpu_slack`, saying its warnings to `log`."""
        self.offerer = Offerer[SchedPlacer[Self.C], Self.Ss, Self.C](server.registry.copy(), providers^, cpu_slack)
        self.server = server^
        self.placer = placer.copy()
        self.taint_skips = TaintSkips(log)
        self.log = log.copy()
        self.draining = False
        self.last_pass = PassJobs(0, 0)
        self._placing = ArcPointer[SpinMutex](SpinMutex())

    def begin_drain(mut self):
        """The server drains: no pass runs from now on."""
        self.draining = True


def whole_rules[
    S: Store, I: IdSource, Ss: SessionSource, C: Clock & Copyable
](server: PlaceServer[S, I, Ss, C]) -> WholeNodeConfig:
    """The whole-node rules a whole-host job's prepare runs under: the pool's
    settings, or, for a pool that has none, the defaults of a dedicated pool of
    one host, as a lease's prepare takes them."""
    return server.server.whole_rules()


def place_jobs[
    S: Store, I: IdSource, Ss: SessionSource, C: Clock & Copyable
](mut server: PlaceServer[S, I, Ss, C]) -> List[Tuple[HostId, JobId]]:
    """One pass over the queued jobs on the hosts `Offerer.offered` reads before
    the pass: every host whose `node/` row is live and every host this server's
    registry holds live, when nothing closes it and its last job listing was
    clean. The hosts heard from and the pool's whole-node settings go with them:
    a queued job that books the whole host is marked, placed and prepared only
    under those settings. A failed read of the hosts or the tables is logged;
    the next pass reads them again. Each host a job with host isolation was
    placed on is tainted in the registry (`host-job`, the job's id as the run
    id) as soon as the placement is committed, and returned with the job; the
    taint rows other servers' passes took are returned too. The tick runs this
    pass whatever changed, a walk of the whole queue."""
    return pass_over_queue(server, PlacementPass.Always)


def place_jobs_if_changed[
    S: Store, I: IdSource, Ss: SessionSource, C: Clock & Copyable
](mut server: PlaceServer[S, I, Ss, C]) -> List[Tuple[HostId, JobId]]:
    """The pass the placement poller runs for a submit's or a heartbeat's poke:
    `place_jobs`, skipped when nothing it depends on changed since the last pass
    that ran, and walking only the jobs queued since, from where the last pass's
    walk ended, when they are all that changed and they queue behind every job
    it walked. The hosts are read from the rows and the registry first either
    way, so a changed row brings the pass back."""
    return pass_over_queue(server, PlacementPass.IfChanged)


def note_inserted[
    S: Store, I: IdSource, Ss: SessionSource, C: Clock & Copyable
](server: PlaceServer[S, I, Ss, C], inserted: Inserted) -> Bool:
    """Tells the placer of the job a submit just recorded, `inserted`, so that
    the next pass takes the job tables the last one read with the job added,
    rather than reading them again, when that commit is the only write of the job
    store since. Whether it was added; never while a pass holds the tables (it
    does not wait for one)."""
    return placer_note_inserted(server.placer, inserted)


def pass_over_queue[
    S: Store, I: IdSource, Ss: SessionSource, C: Clock & Copyable
](mut server: PlaceServer[S, I, Ss, C], pass_: PlacementPass) -> List[Tuple[HostId, JobId]]:
    """`place_jobs`, or `place_jobs_if_changed` as `pass_` says. Nothing once the
    server drains: its hosts are leaving for another server, which places the
    queued jobs as they say hello there. A pass holds the server's `placing` lock
    from its read of the hosts to its last taint, and tells how many queued jobs
    it examined and placed (`PlaceServer.last_pass`): those it walked, none for
    a pass that was skipped or whose read failed."""
    if server.draining:
        return List[Tuple[HostId, JobId]]()
    # Held from the read of the hosts to the last taint: a pass that read the
    # hosts before another pass tainted one would offer it again.
    server._placing[].lock()
    var out = _pass(server, pass_)
    server._placing[].unlock()
    return out^


def _warn(log: PlaceLog, message: String, error: String):
    """Says the warning `message` with the `error` that caused it."""
    var fields = List[LogField]()
    fields.append(LogField("error", error))
    log.say(LogLevel.Warn, _TARGET, message, fields)


def _pass[
    S: Store, I: IdSource, Ss: SessionSource, C: Clock & Copyable
](mut server: PlaceServer[S, I, Ss, C], pass_: PlacementPass) -> List[Tuple[HostId, JobId]]:
    """The pass of `pass_over_queue`, under the `placing` lock, timed by the
    server's clock from its read of the hosts to its end and told to the
    metrics under its kind with the jobs it examined and placed, whether it ran,
    was skipped or failed."""
    var began = server.server.clock.now_ns()
    var now = Timestamp.from_millis(began // 1_000_000)
    # The live hosts the registry holds tainted, which no pass offers, are noted
    # so that a job that stays queued has its cause in the log.
    var skipped = TaintMap[HostId, Taint]()
    for view in server.server.registry.hosts():
        if view.state == HostState.Live and view.taint:
            _ = skipped.insert(view.id.copy(), view.taint.value().copy())
    server.taint_skips.note(skipped)
    server.last_pass = PassJobs(0, 0)
    var out = List[Tuple[HostId, JobId]]()
    try:
        var offered = server.offerer.offered(server.server.jobs[], PlacerSeen(server.placer), now, None)
        var hello_keys = offered.hello.keys()
        var tainted_keys = offered.tainted.keys()
        var adopted = offered.adopted.copy()
        var hosts = JobHosts(
            offered.open.copy(), hello_keys^, tainted_keys^, server.server.registry.whole_node()
        )
        var starts = Tainted(server.server.registry, adopted^)
        var sink = PassSink(server.server.metrics)
        var placed = 0
        try:
            if pass_ == PlacementPass.Always:
                placed = len(place_jobs_with(server.placer, server.server.jobs[], hosts, starts.copy(), sink.copy()))
            else:
                var ran = placer_if_changed(server.placer, server.server.jobs[], hosts, starts.copy(), sink.copy())
                if ran:
                    placed = len(ran.value())
            server.last_pass = PassJobs(sink.examined(), placed)
        except e:
            _warn(server.log, "the queued jobs could not be read; the next pass places them", String(e))
            server.last_pass = PassJobs(sink.examined(), 0)
        out = starts.hosts()
    except e:
        _warn(server.log, "the hosts could not be read; the next pass places the queued jobs", String(e))
    _took(server, pass_, began)
    return out^


def _took[
    S: Store, I: IdSource, Ss: SessionSource, C: Clock & Copyable
](server: PlaceServer[S, I, Ss, C], pass_: PlacementPass, began: UInt64):
    """Tells the metrics that the pass of kind `pass_` that began at `began` on
    the server's clock took until now, and examined and placed what
    `PlaceServer.last_pass` holds."""
    var ended = server.server.clock.now_ns()
    var took = UInt64(0)
    if ended > began:
        took = ended - began
    var kind = PassKind.Always
    if pass_ == PlacementPass.IfChanged:
        kind = PassKind.IfChanged
    server.server.metrics.recorder().placement_pass_took(
        kind, took, UInt64(server.last_pass.examined), UInt64(server.last_pass.placed)
    )
