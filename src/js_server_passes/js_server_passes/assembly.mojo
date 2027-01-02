# =============================================================================
# assembly.mojo: the agent side of a server assembled from its configuration:
# the pools the registry serves, the placement engine's settings, the registry,
# the placer and the server's pass over the queued jobs.
#
# The port of `assemble_placed` (crates/js-lease-server/src/agents.rs) and of
# `placer`, `settings_of` and `split` (crates/js-lease-server/src/config/
# placement.rs): what both the program (src/js_lease_server) and the engine's
# test rig (`testing_engine`) build a server's agent side with.
#
# Differences from the Rust code: the curve hosts a server names are not
# carried (the engine's default, every host, is), and the class profiles'
# budget is the default, Rust's under `--placement-curves off`; the start's
# line on the memory share goes to the `LogSink` the caller gives.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_config.config import AgentSetup
from js_config.numbers import Curves as ConfigCurves
from js_config.pool_settings import PoolSettings, WholeNode
from js_jobs import IdSource, JobStore
from js_jobs._log import LogField, LogLevel, LogSink
from js_placer.curves import CurveSettings
from js_placer.engine import Settings
from js_placer.log import PlaceLog
from js_placer.placer import SchedPlacer
from js_placer.sizes_base import ColdCpuOn, ColdMemoryOn, ColdSize
from js_placer.sizes_class import Curves
from js_registry import PoolConfig, Registry, SessionSource
from js_sched import Backfill, LoadConfig
from js_sched.headroom import MemoryPercent
from js_sched.ordered import OrderedMap as SchedMap
from js_state import Store
from js_types import ProviderId
from js_whole import WholeNodeConfig

from .job_pass import PassServer
from .limits import JobLimits
from .metrics import PassMetrics
from .place import PlaceServer
from .rank import static_then


def whole_of(whole: WholeNode) -> WholeNodeConfig:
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
        config = config^.with_whole_node(whole_of(settings.whole_node.value()))
    if settings.share_class:
        config = config^.with_share_class(settings.share_class.value().copy())
    if settings.places_by_hello:
        config = config^.placing_by_hello()
    return config^


def cold_memory_on(setup: AgentSetup) -> ColdMemoryOn:
    var entries = SchedMap[String, UInt64]()
    for entry in setup.cold_memory_on:
        entries.insert(entry.os.copy(), entry.value)
    return ColdMemoryOn.new(entries^)


def cold_cpu_on(setup: AgentSetup) -> ColdCpuOn:
    var entries = SchedMap[String, UInt64]()
    for entry in setup.cold_cpu_on:
        entries.insert(entry.os.copy(), entry.value)
    return ColdCpuOn.new(entries^)


def curves_of(mode: ConfigCurves) -> Curves:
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
        curves_of(setup.curves.mode),
    )


def split(settings: PoolSettings) raises -> Tuple[PoolConfig, MemoryPercent]:
    """The pool as the registry books it, and the share of each host's memory
    the engine books: the registry books each host's whole memory, and the
    engine is given the pool's percent."""
    var config = pool_config_of(settings)
    var percent = MemoryPercent.clamped(UInt32(config.memory_percent().get()))
    return (config^.booking_whole_memory(), percent)


def assemble[
    S: Store, I: IdSource, Ss: SessionSource, C: Clock & Copyable
](
    setup: AgentSetup,
    var jobs: ArcPointer[JobStore[S, I]],
    var clock: C,
    var sessions: Ss,
    providers: Optional[List[ProviderId]],
    var metrics: PassMetrics,
    log: LogSink,
    place_log: PlaceLog,
) raises -> PlaceServer[S, I, Ss, C]:
    """The agent side of a server holding the job tables `jobs`, assembled
    from `setup` as `assemble_placed` does: the registry of the configured pools
    (the first, then the others) over `sessions` and `clock`, the placer the
    registry is given, and the server's pass over the queued jobs, which offers
    the hosts of `providers` in order (none: `static_then` the first pool, the
    order of a server with no platform), tells `metrics` what it does and says
    its warnings to `place_log`. Says the share of each host's memory the engine
    books on `log`. Raises when two pools have one name, as the registry
    refuses them."""
    var first = split(setup.pool)
    var later = List[PoolConfig]()
    for more in setup.more:
        later.append(split(more)[0].copy())
    var placer = SchedPlacer[C](settings_of(setup, first[1]), clock.copy())
    placer = placer^.with_cold_memory_on(cold_memory_on(setup))
    placer = placer^.with_cold_cpu_on(cold_cpu_on(setup))
    placer = placer^.with_curve_settings(CurveSettings())
    var registry = Registry[SchedPlacer[C], Ss, C].with_pools(
        first[0].copy(), later^, clock.copy(), sessions^, placer.copy()
    )
    var order = static_then(registry.pool_id())
    if providers:
        order = providers.value().copy()
    var limits = JobLimits.of(setup.job_limits).with_orphan_after(setup.backfill.max_job_wall_ms * 1_000_000)
    var server = PassServer[S, I, SchedPlacer[C], Ss, C](jobs^, registry^, clock^, limits, log)
    server.metrics = metrics^
    var share = List[LogField]()
    share.append(LogField(String("memory_schedulable_percent"), String(first[1].get())))
    server.log.say_fields(
        LogLevel.Info, "the placement engine books this share of the memory each host reports", share
    )
    return PlaceServer[S, I, Ss, C](server^, placer, order^, setup.load.cpu_slack, place_log)
