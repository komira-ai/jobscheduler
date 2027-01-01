# =============================================================================
# testing_engine.mojo: the rig of the placement engine's tests: the agent side
# of a server assembled from the flags as the server assembles it, on a manual
# clock, with the hosts it registers and the job tables it places queued jobs
# on. No listener is bound.
#
# The port of crates/js-lease-server/src/sched/engine_rig.rs (`T0`, `GIB`,
# `pool`, `hello_of`, `Rig`, `rig`, `rig_of`, `reading`), of the fixtures of
# crates/js-lease-server/src/sched/wiring_tests.rs (`JOIN`, `config_of`,
# `config_booted`) and of the part of `assemble_placed`
# (crates/js-lease-server/src/agents.rs) and `placer`, `settings_of` and
# `split` (crates/js-lease-server/src/config/placement.rs) that builds the
# registry, the placer and the server's pass from an `AgentSetup`.
#
# Differences from the Rust code:
# - The flags are read by `js_config` over files served from memory (`_Files`:
#   the token and the pool file), so no test touches a real file and `rig`
#   takes no scratch name. `config_of` and `config_booted` raise the refusal of
#   the configuration, where Rust's `config_result` returns it.
# - `assemble_placed` is `assemble`: it builds the registry and the placer, and
#   the `PlaceServer` over the job tables the rig holds. What the rig does not
#   read of a start is not built: the bindings file, the usage store, the held
#   beats and dispatch polls, the sizes' teaching (the job tables of a rig are
#   empty) and the class profiles' budget (the default, which is Rust's under
#   `--placement-curves off`). A pool file that sets `curve` hosts, a curve
#   mode other than the default or a cold size per operating system is built
#   as `settings_of` says; the curve hosts a server names are not carried (the
#   engine's default, every host, is).
# - The platform's providers are an argument of `rig_of` (Rust's tests set
#   `config.agents.providers`): none is the order `static_then` gives.
# - A rig has the server's clock (`clock`), which the registry and the placer
#   read, and a store clock of its own that starts at zero, as in Rust; the
#   store's clock moves with its commits only.
# - `Rig.place` builds the job's spec with `testing.spec`, which sets no retry
#   policy.
# - A `Duration` is a number of milliseconds (`advance`) or nanoseconds.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock
from js_config.config import AgentSetup, ServerConfig
from js_config.flags import read_flags
from js_config.from_flags import config_from_flags, refuse_before_config
from js_config.numbers import Curves as ConfigCurves
from js_config.pool_settings import PoolSettings, WholeNode
from js_config.secret import SecretFiles
from js_config.refusal import BadValue
from js_jobs import JobId, JobSpec, Needs, NewJob, RandomIds
from js_jobs._log import LogField, LogLevel, LogSink
from js_jobs_suite.interfere import Interfere
from js_jobs_suite.shared import Shared
from js_placer.engine import Settings
from js_placer.curves import CurveSettings
from js_placer.log import PlaceLog
from js_placer.placer import SchedPlacer
from js_placer.sizes_base import ColdCpuOn, ColdMemoryOn, ColdSize
from js_placer.sizes_class import Curves
from js_registry import PoolConfig, Registry, SequentialSessions
from js_registry.credential import Credential
from js_registry.testing import hello as said_hello
from js_sched import Backfill, LoadConfig
from js_sched.headroom import MemoryPercent
from js_sched.ordered import OrderedMap as SchedMap
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_types import HostId, ProviderId, Resources, TextMap
from js_whole import WholeNodeConfig
from js_wire import Heartbeat, Hello, NodeLoad as Wire, Phase

from .job_pass import PassServer
from .limits import JobLimits
from .place import PlaceServer, place_jobs
from .rank import static_then
from .testing import spec
from .testing_rig import Session, Tables, Under

comptime T0: UInt64 = 1_000_000
"""The time the clock starts at, in milliseconds."""

comptime GIB: UInt64 = UInt64(1) << 30
"""One GiB."""

comptime JOIN = "join-token-A-0123456789-abcdefghijklmnop"
"""The secret of the credential the fixtures register their hosts under."""

comptime Placing = PlaceServer[Under, RandomIds, SequentialSessions, ManualClock]
"""The agent side of a rig: the server's pass over the queued jobs and what it
reads."""

comptime Placer = SchedPlacer[ManualClock]
"""The placer of a rig."""

comptime _TOKEN = "/p/token"
comptime _POOL = "/p/agent-pool.toml"


struct _Files(SecretFiles, Copyable, Movable):
    """The two files of a rig's flags, served from memory: the token and the
    pool file."""

    var pool: String

    def __init__(out self, pool: String):
        self.pool = pool.copy()

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        var text = String("t") * 40
        if path != _TOKEN:
            raise BadValue(path + ": No such file or directory (os error 2)")
        var out = List[UInt8]()
        for b in text.as_bytes():
            out.append(b)
        return out^

    def read_plain(self, path: String) raises BadValue -> String:
        if path == _POOL:
            return self.pool.copy()
        raise BadValue(String("No such file or directory (os error 2)"))


def pool(machines: Int, cpu_millis: UInt64, extra: String) -> String:
    """An agent pool of up to `machines` hosts of `cpu_millis` and 16 GiB, with
    an `arch`, and `extra` keys first."""
    return (
        extra
        + '\nname = "burst"\nclass = "burst-host"\nmax_machines = '
        + String(machines)
        + "\n\n[shape]\ncpu_millis = "
        + String(cpu_millis)
        + "\nmemory_bytes = 17179869184\n\n[capabilities]\narch = \"x86_64\"\n"
    )


def config_of(pool: String, extra: List[String]) raises -> ServerConfig:
    """The configuration of a server with agent registration over the agent
    pool file `pool` and `extra` flags, booting as `initialise`."""
    return config_booted(pool, extra, "initialise")


def config_booted(pool: String, extra: List[String], boot: String) raises -> ServerConfig:
    """`config_of`, booting as `boot` says (`initialise` or `resume`). Raises the
    refusal of the configuration."""
    var args = List[String]()
    args.append("--listen")
    args.append("127.0.0.1:0")
    args.append("--state-file")
    args.append("/p/leases.toml")
    args.append("--boot")
    args.append(boot)
    args.append("--token-file")
    args.append(_TOKEN)
    args.append("--agent-pool-config")
    args.append(_POOL)
    for flag in extra:
        args.append(flag.copy())
    var flags = read_flags(args, String("0.1.0"))
    refuse_before_config(flags)
    return config_from_flags(flags, _Files(pool))


def hello_of(host: String, cpu_millis: UInt64, memory_bytes: UInt64) raises -> Hello:
    """A hello of `host` claiming `cpu_millis` and `memory_bytes`, that reports
    `load-admission`: the rig packs its hosts by measured load, within the CPU
    slack."""
    var said = said_hello(host)
    said.pool = String("burst")
    said.agent_version = String("0.1.0")
    said.shape.cpu_millis = cpu_millis
    said.shape.memory_bytes = memory_bytes
    said.shape.gpus = 0
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    _ = caps.insert("load-admission", "true")
    said.capabilities = caps^
    said.labels = TextMap()
    said.phase = Phase.Serving
    return said^


def reading(seq: UInt64, cores: UInt64, working_set: UInt64) -> Wire:
    """A load reading numbered `seq`, `seq` windows of 5 s into the agent's
    clock, with the host busy at `cores` thousandths of a core on average since
    the start and a working set of `working_set` bytes."""
    return Wire(seq, seq * 5_000_000, seq * 5 * cores * 1_000, working_set)


def _whole_of(whole: WholeNode) -> WholeNodeConfig:
    """The whole-node settings of the pool file as the registry holds them."""
    return WholeNodeConfig(
        max_whole_node=whole.max_whole_node.copy(),
        max_draining=whole.max_draining,
        max_whole_node_per_consumer=whole.max_whole_node_per_consumer.copy(),
        keep_for_ordinary=whole.keep_for_ordinary,
        allow_last_capable=whole.allow_last_capable,
        drain_after_ms=whole.drain_after_ms,
        drain_deadline_ms=whole.drain_deadline_ms.copy(),
        reserve_backoff_ms=whole.reserve_backoff_ms,
        max_reserve_attempts=whole.max_reserve_attempts,
        prepare_timeout_ms=whole.prepare_timeout_ms,
        max_replace=whole.max_replace,
        regain_grace_ms=whole.regain_grace_ms,
    )


def pool_config_of(settings: PoolSettings) raises -> PoolConfig:
    """The pool the registry serves for the pool `settings` the configuration
    holds."""
    var config: PoolConfig
    if settings.max_machines:
        config = PoolConfig.new(
            settings.name.copy(),
            settings.class_.copy(),
            settings.shape.copy(),
            Int(settings.max_machines.value()),
        )
    else:
        config = PoolConfig.uncapped(settings.name.copy(), settings.class_.copy(), settings.shape.copy())
    config = config^.with_timing(settings.heartbeat_interval_ms, settings.grace_ms)
    config = config^.with_lost_retention(settings.lost_retention_ms)
    config = config^.with_memory_percent(settings.memory_percent)
    if settings.exec:
        config = config^.with_exec(settings.exec.value())
    if settings.whole_node:
        config = config^.with_whole_node(_whole_of(settings.whole_node.value()))
    if settings.share_class:
        config = config^.with_share_class(settings.share_class.value().copy())
    if settings.places_by_hello:
        config = config^.placing_by_hello()
    return config^


def _cold_memory_on(setup: AgentSetup) -> ColdMemoryOn:
    var entries = SchedMap[String, UInt64]()
    for entry in setup.cold_memory_on:
        entries.insert(entry.os.copy(), entry.value)
    return ColdMemoryOn.new(entries^)


def _cold_cpu_on(setup: AgentSetup) -> ColdCpuOn:
    var entries = SchedMap[String, UInt64]()
    for entry in setup.cold_cpu_on:
        entries.insert(entry.os.copy(), entry.value)
    return ColdCpuOn.new(entries^)


def _curves_of(mode: ConfigCurves) -> Curves:
    if mode == ConfigCurves.On:
        return Curves.On
    if mode == ConfigCurves.Shadow:
        return Curves.Shadow
    return Curves.Off


def settings_of(setup: AgentSetup, memory: MemoryPercent) -> Settings:
    """The engine's settings from the server's configuration: the backfill
    setting, the load settings (the CPU slack, the pack limit and the scoring
    settings given), the share `memory` of each host's memory, the cold size
    and the curves mode."""
    var backfill = Backfill.default()
    if setup.backfill.bounds_enforced:
        backfill = Backfill.enforced(setup.backfill.max_job_wall_ms * 1_000_000)
    backfill = backfill.with_margin(setup.backfill.margin_ms * 1_000_000)
    var load = LoadConfig()
    load.s_cpu_permille = setup.load.cpu_slack.above_permille
    load.pack_limit_permille = setup.load.pack_limit.permille
    if setup.load.score_balance:
        load.score_balance = setup.load.score_balance.value()
    if setup.load.score_slack_tolerance_ppm:
        load.score_slack_tol_ppm = UInt64(setup.load.score_slack_tolerance_ppm.value())
    if setup.load.key_share_percent:
        load.key_share_percent = setup.load.key_share_percent.value()
    return Settings(
        backfill,
        load,
        memory,
        ColdSize(setup.cold.cpu_millis, setup.cold.memory_bytes),
        _curves_of(setup.curves.mode),
    )


def _split(settings: PoolSettings) raises -> Tuple[PoolConfig, MemoryPercent]:
    """The pool as the registry books it, and the share of each host's memory
    the engine books: the registry books each host's whole memory, and the
    engine is given the pool's percent."""
    var config = pool_config_of(settings)
    var percent = MemoryPercent.clamped(UInt32(config.memory_percent().get()))
    return (config^.booking_whole_memory(), percent)


struct Rig(Movable):
    """The agent side of a server holding job tables, its clock and each
    registered host's session."""

    var agents: Placing
    """The server's pass over the queued jobs, with the server it reads."""
    var clock: ManualClock
    """The server's clock, which the registry and the placer read; at `T0`
    milliseconds until a test moves it (`advance`)."""
    var jobs: ArcPointer[Tables]
    """The job tables."""
    var store: ArcPointer[Under]
    """The store under the job tables, which fails the commit or the read it is
    told to."""
    var sessions: List[Tuple[String, UInt64, String]]
    """The host, epoch and session secret of each registered host."""
    var beats: UInt64
    """How many heartbeats `next_seq` has numbered: each one a test sends with a
    sequence takes the next."""
    var store_clock: ManualClock
    """The clock the store stamps the job tables' rows with: at 0 until a test
    moves it (`advance_store`, `advance_both`)."""

    def __init__(
        out self,
        var agents: Placing,
        var clock: ManualClock,
        var jobs: ArcPointer[Tables],
        var store: ArcPointer[Under],
        var store_clock: ManualClock,
    ):
        """A rig of its parts."""
        self.beats = 0
        self.store_clock = store_clock^
        self.agents = agents^
        self.clock = clock^
        self.jobs = jobs^
        self.store = store^
        self.sessions = List[Tuple[String, UInt64, String]]()

    def placer(self) -> Placer:
        """The placer the registry was given."""
        return self.agents.placer.copy()

    def registry(self) -> Registry[Placer, SequentialSessions, ManualClock]:
        """The registry of the server, which the rig shares."""
        return self.agents.server.registry.copy()

    def hello(mut self, hello: Hello) raises:
        """Says `hello`, which the registry admits; its session replaces any the
        host had."""
        var welcome = self.agents.server.registry.hello(hello, Credential.of_token(JOIN))
        var kept = List[Tuple[String, UInt64, String]]()
        for entry in self.sessions:
            if entry[0] != hello.host_id:
                kept.append((entry[0].copy(), entry[1], entry[2].copy()))
        kept.append((hello.host_id.copy(), welcome.epoch, welcome.session.copy()))
        self.sessions = kept^

    def beat(self, host: String, load: Optional[Wire]) raises:
        """A heartbeat of `host` with `load`, which the registry accepts."""
        var beat = self.heartbeat(host, load)
        _ = self.agents.server.registry.heartbeat(beat, Credential.of_token(JOIN))

    def heartbeat(self, host: String, load: Optional[Wire]) raises -> Heartbeat:
        """The heartbeat of `host`'s present session, with `load`."""
        for entry in self.sessions:
            if entry[0] == host:
                var beat = Heartbeat(host.copy(), entry[1], entry[2].copy(), Phase.Serving)
                beat.load = load.copy()
                return beat^
        raise Error("no session of host " + host)

    def advance(self, ms: UInt64):
        """Moves the clock on by `ms`."""
        self.clock.advance_ns(ms * 1_000_000)

    def next_seq(mut self) -> UInt64:
        """The sequence of the next heartbeat a test sends with one: 1, 2, ..."""
        self.beats += 1
        return self.beats

    def advance_store(self, ms: UInt64):
        """Moves the store's clock on by `ms`."""
        self.store_clock.advance_ns(ms * 1_000_000)

    def advance_both(self, ms: UInt64):
        """Moves the server's clock and the store's on by `ms`, as a rig of one
        clock does."""
        self.advance(ms)
        self.advance_store(ms)

    def place(mut self, id: String, cpu_millis: UInt64, memory_bytes: UInt64) raises -> Optional[String]:
        """Queues job `id` asking for `cpu_millis` and `memory_bytes`, runs a pass
        over the queue, and returns the host the job was placed on; none when no
        host took it, in which case the job is cancelled, so that it holds back
        none of the jobs after it."""
        var job = spec(None)
        job.needs = Needs.shape(Resources.new(cpu_millis, memory_bytes, 0, Optional[String]()))
        var queued = self.jobs[].insert_queued(
            NewJob(id=Optional[JobId](JobId.parse(id)), spec=job^, priority=0, client=None)
        ).record.id.copy()
        _ = place_jobs(self.agents)
        var allocation = self.jobs[].get_allocation(queued)
        if not allocation:
            _ = self.jobs[].request_cancel(queued)
            return None
        return Optional[String](String(allocation.value().host.as_str()))


def rig(pool: String, hosts: List[String], extra: List[String]) raises -> Rig:
    """A `Rig` over the agent pool `pool` with `extra` flags, the hosts `hosts`
    registered at `T0` with hellos claiming 16 cores and 32 GiB."""
    var config = config_of(pool, extra)
    var built = rig_of(config, Optional[List[ProviderId]]())
    for host in hosts:
        built.hello(hello_of(host, 16_000, 32 * GIB))
    return built^


def rig_of(config: ServerConfig, providers: Optional[List[ProviderId]]) raises -> Rig:
    """A `Rig` over `config`, on a clock at `T0`, with no host registered, whose
    platform lists `providers` (none: `static_then` the pool, the order a server
    with no platform has)."""
    var store_clock = ManualClock()
    var wrapped = Under(Shared[FakeBackend.S](FakeBackend(Flaw.NONE).open(store_clock)))
    var store = ArcPointer[Under](wrapped^)
    var jobs = ArcPointer[Tables](Tables.new(store.copy(), RandomIds()))
    return rig_over(config, providers, ManualClock(T0 * 1_000_000), store^, store_clock^, jobs^)


def rig_over(
    config: ServerConfig,
    providers: Optional[List[ProviderId]],
    var clock: ManualClock,
    var store: ArcPointer[Under],
    var store_clock: ManualClock,
    var jobs: ArcPointer[Tables],
) raises -> Rig:
    """The agent side of a server assembled from `config`, as `rig_of` does,
    over the job tables `jobs` (over `store`, which `store_clock` stamps) and
    the server's clock `clock`: a second server over the tables of the first
    has its own registry and placer, and no host that said hello to the first."""
    var setup = config.agents.copy()
    var first = _split(setup.pool)
    var later = List[PoolConfig]()
    for more in setup.more:
        later.append(_split(more)[0].copy())
    var placer = SchedPlacer[ManualClock](settings_of(setup, first[1]), clock.copy())
    placer = placer^.with_cold_memory_on(_cold_memory_on(setup))
    placer = placer^.with_cold_cpu_on(_cold_cpu_on(setup))
    placer = placer^.with_curve_settings(CurveSettings())
    var registry = Registry[Placer, SequentialSessions, ManualClock].with_pools(
        first[0].copy(), later^, clock.copy(), SequentialSessions(), placer.copy()
    )
    var order = static_then(registry.pool_id())
    if providers:
        order = providers.value().copy()
    var limits = JobLimits.of(setup.job_limits).with_orphan_after(setup.backfill.max_job_wall_ms * 1_000_000)
    var server = PassServer[Under, RandomIds, Placer, SequentialSessions, ManualClock](
        jobs.copy(), registry^, clock.copy(), limits, LogSink.capturing()
    )
    # The start says the share of each host's memory the engine books, as `assemble_placed` does.
    var share = List[LogField]()
    share.append(LogField(String("memory_schedulable_percent"), String(first[1].get())))
    server.log.say_fields(
        LogLevel.Info, "the placement engine books this share of the memory each host reports", share
    )
    var agents = Placing(server^, placer, order^, setup.load.cpu_slack, PlaceLog.capturing())
    return Rig(agents^, clock^, jobs^, store^, store_clock^)
