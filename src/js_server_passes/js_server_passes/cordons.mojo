# =============================================================================
# cordons.mojo: a host's cordon, as the server keeps it: a request of the
# host's own route or the operator's (`cordon`, `uncordon`), the scaler's
# (`cordon_now`), the mirror of each tick (`mirror_cordons`) and the cordons put
# back at start (`restore_cordons`).
#
# The port of crates/js-lease-server/src/agents_cordon.rs, and of `refresh` of
# crates/js-lease-server/src/agent_api/rows.rs (`take_from_rows` reads the host
# through it).
#
# With the job tables the job store's row `cordon/<host>` is the cordon's
# record: each request is decided in the store's transaction by the rule of
# `js_types.cordon`, every placement transaction refuses a host whose row is in
# force, and the row lapses by the store's clock with nothing renewing it. So
# every server over the store keeps a cordon placed through any of them: each
# pass reads the rows (`JobStore.cordons`) and each tick puts them on the
# registry (`mirror_cordons`). Without the job tables the registry decides by
# the same rule and holds the holder in memory only.
#
# Differences from the Rust code:
# - There is no `Agents`: a `CordonDesk` holds what the cordons read of it: the
#   job tables when the server holds them, the registry, the sink of the log and
#   the count of the agent side's failed reads of the store (`errors`).
# - The binding store (`BindingStore`, `Agents.keep`, `Agents.saved`) is not
#   part of this port: no binding is written with the cordon's end, so the
#   write of a binding, the store's clock reading that precedes it and the
#   save of the file never fail a request, and the registry's cordon is taken
#   after the job store's write alone. A request is `Unsaved` when the job
#   store's write failed or the rows could not be read.
# - `refresh` reads the node row and the store's clock and puts the session on
#   the registry (`Registry.adopt`); the binding the Rust code reads beside
#   them is not read, so the registry's binding for the host is none.
# - A call is one blocking call; the `host_writes` gate that serialises the
#   calls of a process is not taken.
# - A `Duration` is a number of nanoseconds.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_config.refusal import StartupError
from js_jobs import CordonWrite, IdSource, JobStore, JobStoreError, UncordonWrite
from js_jobs._log import LogField, LogLevel, LogSink
from js_jobs._ordered import OrderedMap as JobMap
from js_registry import Cordoned, OwnHost, Placer, Registry, SessionSource, Uncordoned
from js_registry.adopt import NodeSession
from js_registry.ordered import OrderedMap as RegistryMap
from js_state import Store
from js_types import CordonHolder, HostId, TextMap
from js_types.cordon import Asker, Cordon, Cordoning, Uncordoning
from js_types.cordon import cordon as decide_by_rule
from js_types.cordon import uncordon as lift_by_rule


@fieldwise_init
struct CordonFault(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a cordon request failed: the registry does not hold the host
    (`NotHeld`), or the request could not be made durable (`Unsaved`)."""

    var _v: UInt8

    comptime NotHeld = CordonFault(_v=0)
    """The registry does not hold the host, and the rows do not know it."""
    comptime Unsaved = CordonFault(_v=1)
    """The rows could not be read, or the job store's write failed or lost a
    race: nothing was written, and the same call repeated is the retry."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes `NotHeld` or `Unsaved`."""
        writer.write("NotHeld" if self._v == 0 else "Unsaved")


struct CordonDesk[S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock](Movable):
    """What the cordons read of the agent side of a server: its job tables
    (none for a server that places no job), its registry and its log."""

    var jobs: Optional[ArcPointer[JobStore[Self.S, Self.I]]]
    """The job tables the server holds, when it holds them."""
    var registry: Registry[Self.P, Self.Ss, Self.C]
    """The server's registry."""
    var log: LogSink
    """Where the server's log lines go."""
    var errors: UInt64
    """How many reads of the job store the cordons could not make since the
    server started."""

    def __init__(
        out self,
        jobs: Optional[ArcPointer[JobStore[Self.S, Self.I]]],
        var registry: Registry[Self.P, Self.Ss, Self.C],
        log: LogSink,
    ):
        """A desk over `jobs` (none: the registry alone decides) and
        `registry`."""
        self.jobs = jobs.copy()
        self.registry = registry^
        self.log = log.copy()
        self.errors = 0


def _in_registry_order(cordons: JobMap[HostId, Cordon[UInt64]]) -> RegistryMap[HostId, Cordon[UInt64]]:
    """The cordons `cordons` holds as the registry's map holds them."""
    var out = RegistryMap[HostId, Cordon[UInt64]]()
    for host in cordons.keys():
        out.insert(host.copy(), cordons.get(host).value().copy())
    return out^


def _in_store_order(cordons: RegistryMap[HostId, Cordon[UInt64]]) -> JobMap[HostId, Cordon[UInt64]]:
    """The cordons the registry's map holds as the job store's map holds them."""
    var out = JobMap[HostId, Cordon[UInt64]]()
    for host in cordons.keys():
        _ = out.insert(host.copy(), cordons.get(host).value().copy())
    return out^


def _store_fault(log: LogSink, error: JobStoreError) -> CordonFault:
    """The fault of a job store's cordon write that failed (the store's, or
    another request of the same host's cordon committed first), logged: nothing
    was written."""
    var fields = List[LogField]()
    fields.append(LogField(String("error"), String(error)))
    log.say_fields(LogLevel.Error, "cannot write the cordon of a host to the job store", fields)
    return CordonFault.Unsaved


def _held_cordon[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](desk: CordonDesk[S, I, P, Ss, C], host: HostId) raises CordonFault -> Optional[Cordon[UInt64]]:
    """The cordon in force on `host`, with its time left, as the registry holds
    it. Raises `NotHeld` for a host the registry does not hold."""
    var own = desk.registry.own_host(host)
    if not own:
        raise CordonFault.NotHeld
    var held = own.value().copy()
    if not held.cordon_until:
        return None
    var until = held.cordon_until.value().millis()
    var now = held.now.millis()
    var left = until - now if until > now else UInt64(0)
    return Optional[Cordon[UInt64]](Cordon[UInt64](until=left * 1_000_000, holder=held.cordon_holder.copy()))


def refresh[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](desk: CordonDesk[S, I, P, Ss, C], host: HostId) raises JobStoreError:
    """Puts what the store holds of `host` into the registry before a request
    about it is decided: the session its row holds, which the registry takes
    when it holds no newer one. Nothing without the job tables.

    Raises `JobStoreError` when the row or the store's clock could not be
    read: nothing is decided on less than the store holds."""
    if not desk.jobs:
        return
    var jobs = desk.jobs.value().copy()
    var row = jobs[].read_node(host)
    var now = jobs[].now()
    if not row:
        return
    var record = row.value().record.copy()
    var digest = Optional[List[UInt8]]()
    if record.session:
        digest = Optional[List[UInt8]](record.session.value().as_bytes())
    var labels = TextMap()
    for key in record.labels.keys():
        _ = labels.insert(key.copy(), record.labels.get(key).value().copy())
    var node = NodeSession(
        epoch=record.epoch,
        session=digest^,
        pool=record.pool.copy(),
        claim=record.claim.copy(),
        labels=labels^,
        phase=record.state.phase,
        agent_process=record.agent_process.copy(),
        agent_version=record.agent_version.copy(),
        swap_bytes=record.swap_bytes,
        agent_start_secs=record.agent_start_secs,
        silent_for=now.since(record.heard_at),
        binding=None,
    )
    _ = desk.registry.adopt(host.copy(), node^)


def _take_from_rows[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](desk: CordonDesk[S, I, P, Ss, C], host: HostId) raises CordonFault:
    """Takes `host` from the store's rows into the registry when the registry
    does not hold it and the server holds the job tables, so that a request about
    a host another server serves is decided on what the store holds. A host no
    row knows stays unheld. Raises `Unsaved` when the rows could not be read."""
    if not desk.jobs or desk.registry.own_host(host):
        return
    try:
        refresh(desk, host)
    except e:
        raise CordonFault.Unsaved


def _decide_cordon[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    desk: CordonDesk[S, I, P, Ss, C], host: HostId, lease_ns: UInt64, by: Asker
) raises CordonFault -> Cordoning[UInt64]:
    """Decides the cordon request of `by` for `lease_ns` on `host`: in the job
    store when the server holds one, else on the cordon the registry holds."""
    var held = _held_cordon(desk, host)
    if not desk.jobs:
        return decide_by_rule[UInt64](held, lease_ns, by)
    var wrote: CordonWrite
    try:
        wrote = desk.jobs.value()[].cordon_host(host, lease_ns, by)
    except e:
        raise _store_fault(desk.log, e)
    # The time left is the store's, read on its clock: put on the registry's
    # clock it can come out shorter than the end the registry holds by the time
    # the call took. A request that found a cordon in force never shortens it,
    # so the registry keeps the later end.
    var until = wrote.cordon.until
    if held and wrote.already and held.value().until > until:
        until = held.value().until
    return Cordoning[UInt64](
        cordon=Cordon[UInt64](until=until, holder=wrote.cordon.holder.copy()),
        already=wrote.already,
        held_by_other=wrote.held_by_other,
    )


def _decide_uncordon[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    desk: CordonDesk[S, I, P, Ss, C], host: HostId, holder: Optional[CordonHolder]
) raises CordonFault -> Tuple[Uncordoning, Optional[Cordon[UInt64]]]:
    """Decides the lift of `host`'s cordon by `holder` (any holder's for none):
    what the lift did, and the cordon in force after it."""
    var held = _held_cordon(desk, host)
    if not desk.jobs:
        var done = lift_by_rule[UInt64](held, holder)
        var after = held.copy()
        if done.lifted:
            after = None
        return (done, after^)
    var wrote: UncordonWrite
    try:
        wrote = desk.jobs.value()[].uncordon_host(host, holder)
    except e:
        raise _store_fault(desk.log, e)
    return (Uncordoning(lifted=wrote.lifted, held_by_other=wrote.held_by_other), wrote.cordon.copy())


def cordon[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    desk: CordonDesk[S, I, P, Ss, C], host: HostId, lease_ns: UInt64, by: Asker
) raises CordonFault -> Cordoned:
    """Cordons `host` for `lease_ns` as `by` asks (the rule of
    `js_types.cordon`), and answers the host as it is after, with whether the
    call placed the cordon and whether the cordon in force is another holder's,
    left as it was.

    Raises `NotHeld` for a host the registry does not hold and the rows do not
    know, and `Unsaved` when the rows could not be read or the job store's write
    failed."""
    _take_from_rows(desk, host)
    var decided = _decide_cordon(desk, host, lease_ns, by)
    var own: OwnHost
    try:
        own = desk.registry.set_cordon(host, Optional[Cordon[UInt64]](decided.cordon.copy()))
    except e:
        raise CordonFault.NotHeld
    return Cordoned(host=own^, placed=not decided.already, held_by_other=decided.held_by_other)


def uncordon[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    desk: CordonDesk[S, I, P, Ss, C], host: HostId, holder: Optional[CordonHolder]
) raises CordonFault -> Uncordoned:
    """Lifts the cordon of `host` if `holder` holds it, or any cordon for none
    (the rule of `js_types.cordon`), as `cordon` places one.

    Raises as `cordon` does."""
    _take_from_rows(desk, host)
    var decided = _decide_uncordon(desk, host, holder)
    var own: OwnHost
    try:
        own = desk.registry.set_cordon(host, decided[1].copy())
    except e:
        raise CordonFault.NotHeld
    return Uncordoned(host=own^, lifted=decided[0].lifted, held_by_other=decided[0].held_by_other)


def cordon_now[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](desk: CordonDesk[S, I, P, Ss, C], host: HostId, lease_ns: UInt64) raises CordonFault:
    """Cordons `host` for `lease_ns`, unnamed (the scaler's cordon of a machine
    its provider reclaims): decided as `cordon` decides it and taken by the
    registry.

    Raises as `cordon` does, without the rows' read."""
    var decided = _decide_cordon(desk, host, lease_ns, Asker.Unnamed())
    try:
        _ = desk.registry.set_cordon(host, Optional[Cordon[UInt64]](decided.cordon.copy()))
    except e:
        raise CordonFault.NotHeld


def mirror_cordons[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](mut desk: CordonDesk[S, I, P, Ss, C]):
    """Puts the job store's cordons on the registry, when the server holds the
    job store: a cordon placed, extended or lifted through another server is
    then what this server lists. A read that fails is logged and counted, and
    the registry keeps the cordons it holds until the next tick."""
    if not desk.jobs:
        return
    try:
        var cordons = desk.jobs.value()[].cordons()
        desk.registry.mirror_cordons(_in_registry_order(cordons))
    except e:
        desk.errors += 1
        var fields = List[LogField]()
        fields.append(LogField(String("error"), String(e)))
        desk.log.say_fields(
            LogLevel.Warn,
            "cannot read the job store's cordons; the registry keeps its own until the next tick",
            fields,
        )


def restore_cordons[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    jobs: JobStore[S, I], registry: Registry[P, Ss, C], flag: String
) raises StartupError:
    """Writes into the job store `jobs` each cordon the registry holds that the
    store has no row for: the cordons a binding brought back at start. It is
    done once for the store: from then on the store is the cordons' record, and
    a cordon lifted through another server is not written back by a later
    start. A row the store holds already is left. A write that fails refuses the
    start, naming `flag`."""
    try:
        _ = jobs.restore_cordons(_in_store_order(registry.cordons()))
    except e:
        raise StartupError.new(flag, String(e))
