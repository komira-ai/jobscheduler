# =============================================================================
# beat.mojo: a host's hello and heartbeat over the job tables: the registry's
# answer and the rows and the per-job half beside it.
#
# The port of the parts of crates/js-lease-server/src/agent_api.rs
# (`serve_hello_in`, `heartbeat`, `add_jobs`, `serve_jobs`, `rows_answer`) and
# of agent_api/rows.rs (`room_in_pool`, `hello_row`, `record_hello`,
# `beat_row`, `settle`) that the job pass's tests drive through a heartbeat. A
# server holding the job tables writes each hello and each heartbeat of a host
# as its `node/` row, applies the heartbeat's listing in the order the tests
# assert (the first listing's losses, the whole-host jobs the host prepares
# for, then the listing and the reply), and writes what the listing left
# (whether it was clean, the confirmed containers it left out, the orphans, the
# start streak) at the version the beat's own write gave.
#
# Differences from the Rust code:
# - The server is a `PassServer`; the answers of a route are raised as
#   `Refused`, a status with the code the agent reads.
# - What the job pass's tests do not reach is not here: the binding store (the
#   taint a beat reports is recorded by the registry alone), the refresh of the
#   registry from the rows (the registry that took the hello holds the
#   session), the log credentials, the usage hub, the cluster addresses, the
#   held reply and the dispatch poll.
# - The hello is taken in the order the route takes it (judged, the pool's cap
#   over the rows, taken, then its row), without the gate that serialises the
#   hellos of a process.
# - The tracing line of a refused hello is not written; the warning of a
#   failed settle is said to the server's log.
# =============================================================================

from clock import Clock
from js_jobs import (
    IdSource,
    JobId,
    JobStoreError,
    LoadReading,
    NodeBeat,
    NodeHello,
    NodeRecord,
    NodeRow,
    Orphan,
    SessionDigest,
)
from js_jobs.node import Beat
from js_jobs._log import LogField, LogLevel
from js_jobs._ordered import OrderedMap, OrderedSet
from js_jobs.store.nodes import BeatUpdate
from js_registry import Admission, Placer, Registry, SessionSource, session_digest
from js_registry.credential import Credential
from js_registry.refusal import Refusal
from js_state import Store
from js_jobs import ClientName
from js_types import HostId, Resources, Shape
from js_wire import (
    JobResultAck,
    StopReason,
    Heartbeat,
    HeartbeatReply,
    HeldJob,
    Hello,
    NetworkCeiling,
    NodeLoad,
    PER_JOB_CAPABILITY,
    Phase,
    Welcome,
    swap_claim,
)
from js_wire.limits import MAX_COMMANDS

from .caps import (
    reported_mount_providers,
    reported_os,
    reported_vm_images,
    reported_xcodes,
    reports_dispatch_poll,
    reports_egress_target,
    reports_host_jobs,
    reports_layered_rootfs,
    reports_silence_bound,
    reports_vm_mounts,
)
from .host_starts import StartSign, after, tell
from .loss_more import lose_unlisted
from .orphans import Judged
from .job_pass import PassServer
from .per_job import JobReply, RowState, commands_now, serve as serve_per_job
from .per_job_listing import unknown_of
from .start import BeatContext, NoLogs, StartClasses
from .whole_host import Beat as WholeBeat
from .whole_host import HostTaints, serve as serve_whole

comptime STATE_WRITE_FAILED = "state-write-failed"
"""The code of a refusal for a row or a commit the store could not write."""

comptime _NS_PER_MS: UInt64 = 1_000_000


struct Refused(Copyable, Movable, Writable):
    """An answer of the agent routes that is not a success: its HTTP status
    and the code the agent reads."""

    var status: Int
    """The HTTP status."""
    var code: String
    """The code."""

    def __init__(out self, status: Int, code: String):
        """A refusal of `status` with `code`."""
        self.status = status
        self.code = code.copy()

    def write_to(self, mut writer: Some[Writer]):
        """Writes the status and the code."""
        writer.write("Refused(", self.status, ", ", self.code, ")")


def refused_of(refusal: Refusal) -> Refused:
    """The refusal the route answers for the registry's `refusal`."""
    var code = String(refusal.code())
    if refusal.is_invalid() or refusal.is_bad_host_id() or refusal.is_bad_heartbeat_host_id():
        return Refused(400, code)
    if code == "host-live" or code == "stale-epoch" or code == "unknown-host":
        return Refused(409, code)
    if code == "session-unavailable":
        return Refused(503, code)
    return Refused(403, code)


def _unwritten() -> Refused:
    """The answer for a row or a commit the store could not write."""
    return Refused(503, String(STATE_WRITE_FAILED))


struct RegistryTaints[P: Placer, S: SessionSource, C: Clock](HostTaints, Copyable, Movable):
    """What taints a host for a refused prepare: the registry."""

    var registry: Registry[Self.P, Self.S, Self.C]
    """The registry that holds the host."""

    def __init__(out self, registry: Registry[Self.P, Self.S, Self.C]):
        """The taints of `registry`."""
        self.registry = registry.copy()

    def taint(mut self, host: HostId) -> Bool:
        """Taints `host` as a refused `host-unsafe` prepare does."""
        return self.registry.taint_after_prepare(host)


def room_in_pool[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    server: PassServer[S, I, P, Ss, C], host: HostId, hello: Hello
) raises Refused:
    """Refuses the hello of `host` 403 `pool-full` when `host` has no row and
    its pool already holds the pool's cap of rows, over every server's rows
    (`JobStore.pool_admits`): before anything of the hello is written. Nothing
    for a pool with no cap of its own.

    Raises `Refused`: `403 pool-full`; `503 state-write-failed` when the rows
    could not be read, which the agent retries."""
    var cap = server.registry.pool_cap(hello.pool)
    if not cap:
        return
    var admits: Bool
    try:
        admits = server.jobs[].pool_admits(host, hello.pool, cap.value())
    except e:
        raise _unwritten()
    if not admits:
        raise refused_of(Refusal.PoolFull())


def record_hello[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    server: PassServer[S, I, P, Ss, C],
    host: HostId,
    hello: Hello,
    mut welcome: Welcome,
) raises JobStoreError:
    """Writes the hello the registry admitted as `welcome` into the row of
    `host` (`JobStore.hello_node_in_pool`, under the pool's cap when it has one,
    and judged live on the row by the pool's grace): the digest of the welcome's
    secret, what the hello announced (its agent version included), and the shape
    the registry books. The store numbers the epoch, and the registry and
    `welcome` take that number. The silence limit is promised only to an agent
    that reports it counts the silence itself, and the row and the welcome carry
    the same number.

    Raises the `JobStoreError` of the row's write (`PoolFull`, `HostLive`, the
    store's): the registry has given up the session it admitted, so no beat of
    it is taken and the next hello is not refused `host-live` for it."""
    var own = server.registry.own_host(host)
    var silence_limit_ms = Optional[UInt64]()
    if reports_silence_bound(hello.capabilities):
        silence_limit_ms = Optional[UInt64](server.limits.silence_limit_ns // _NS_PER_MS)
    welcome.silence_limit_ms = silence_limit_ms
    var claim = Optional[Shape]()
    var shape = Optional[Shape]()
    if own:
        claim = own.value().host.claim.copy()
        shape = Optional[Shape](own.value().host.shape.copy())
    var labels = OrderedMap[String, String]()
    for key in hello.labels.keys():
        _ = labels.insert(key.copy(), hello.labels.get(key).value())
    var row = NodeHello(
        session=Optional[SessionDigest](SessionDigest(session_digest(welcome.session))),
        pool=hello.pool.copy(),
        claim=claim^,
        shape=shape^,
        labels=labels^,
        phase=hello.phase,
        agent_process=hello.agent_process.copy(),
        agent_version=Optional[String](hello.agent_version.copy()),
        swap_bytes=hello.swap_bytes,
        agent_start_secs=hello.agent_start_secs,
        silence_limit_ms=silence_limit_ms,
    )
    var cap = Int.MAX
    var found = server.registry.pool_cap(hello.pool)
    if found:
        cap = found.value()
    var grace = UInt64(0)
    var graced = server.registry.pool_grace(hello.pool)
    if graced:
        grace = graced.value()
    try:
        var written = server.jobs[].hello_node_in_pool(host, row, cap, grace)
        _ = server.registry.renumber(host, welcome.epoch, written.record.epoch)
        welcome.epoch = written.record.epoch
    except e:
        _ = server.registry.abandon(host, welcome.epoch)
        raise e^


def serve_hello[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    server: PassServer[S, I, P, Ss, C], hello: Hello, who: Credential
) raises Refused -> Welcome:
    """The hello of the host the certificate `who` names, as the route takes it
    over the job tables: judged by the registry, the pool's cap over the rows
    (`room_in_pool`), taken, then written as the host's row (`record_hello`).

    Raises `Refused`: the registry's refusal, `403 pool-full`, `409 host-live`
    when the row holds a live session of another agent process, and `503
    state-write-failed` for a row that could not be written."""
    var host: HostId
    try:
        host = HostId.new(hello.host_id)
    except e:
        raise refused_of(Refusal.BadHostId(e^))
    var welcome: Welcome
    var admission: Admission
    try:
        admission = server.registry.judge_hello(hello, who, True)
    except e:
        raise refused_of(e^)
    room_in_pool(server, host, hello)
    welcome = server.registry.take_hello(admission^)
    try:
        record_hello(server, host, hello, welcome)
    except e:
        if e.is_host_live():
            raise refused_of(Refusal.HostLive())
        raise _unwritten()
    return welcome^


struct _Reading(BeatUpdate, Movable):
    """What a beat makes of the row it finds: its phase and its load, and the
    swap facts it reports written over the claim as the registry writes them."""

    var phase: Phase
    var load: Optional[LoadReading]
    var swap_bytes: Optional[UInt64]
    var zswap: Optional[Bool]

    def __init__(
        out self,
        phase: Phase,
        var load: Optional[LoadReading],
        swap_bytes: Optional[UInt64],
        zswap: Optional[Bool],
    ):
        self.phase = phase
        self.load = load^
        self.swap_bytes = swap_bytes
        self.zswap = zswap

    def update(mut self, record: NodeRecord) -> NodeBeat:
        var state = record.state.copy()
        state.phase = self.phase
        state.load = self.load.copy()
        var after_claim = Optional[Shape]()
        if record.claim:
            after_claim = swap_claim(record.claim.value(), self.swap_bytes, self.zswap)
        var swapped = Optional[UInt64]()
        if after_claim:
            swapped = self.swap_bytes
        var claim = record.claim.copy()
        if after_claim:
            claim = after_claim.copy()
        var bytes = record.swap_bytes
        if swapped:
            bytes = swapped
        return NodeBeat(state=state^, claim=claim^, swap_bytes=bytes)


def _reading(load: NodeLoad) -> LoadReading:
    """The scalar part of `load` the row keeps."""
    return LoadReading(
        seq=load.seq,
        mono_usec=load.mono_usec,
        cpu_usage_usec=load.node_cpu_usec(),
        working_set_bytes=load.working_set_bytes,
        active_file_bytes=load.active_file_bytes,
        actions_cpu_limited=load.actions_cpu_limited,
    )


def beat_row[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    server: PassServer[S, I, P, Ss, C], heartbeat: Heartbeat
) raises Refused -> Optional[NodeRow]:
    """Applies `heartbeat` to its host's row (`JobStore.beat_node_with`): its
    phase and its load, with the listing flags kept for the listing to settle.
    The row as written, whose version the listing's writes are conditional on;
    none for a beat whose sequence the row has already passed, which writes
    nothing and is answered from the rows.

    Raises `Refused`: `409 stale-epoch` for a beat of an epoch a later hello
    passed, `409 unknown-host` for an epoch the row holds no hello of (the agent
    says hello), and `503 state-write-failed` when the row could not be read or
    written."""
    var host: HostId
    try:
        host = HostId.new(heartbeat.host_id)
    except e:
        raise refused_of(Refusal.BadHeartbeatHostId(e^))
    var load = Optional[LoadReading]()
    if heartbeat.load:
        load = Optional[LoadReading](_reading(heartbeat.load.value()))
    var update = _Reading(heartbeat.phase, load^, heartbeat.swap_bytes, heartbeat.zswap)
    var beat: Beat
    try:
        beat = server.jobs[].beat_node_with(host, heartbeat.epoch, heartbeat.seq, update)
    except e:
        var fields = List[LogField]()
        fields.append(LogField(String("host"), host.as_str()))
        fields.append(LogField(String("error"), String(e)))
        server.log.say_fields(
            LogLevel.Warn, "a heartbeat could not be written to its host's row", fields
        )
        raise _unwritten()
    if beat.is_applied():
        return beat.row()
    if beat.is_superseded():
        return None
    if beat.is_stale_epoch():
        raise refused_of(Refusal.StaleEpoch())
    raise refused_of(Refusal.UnknownHost())


def settle[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    server: PassServer[S, I, P, Ss, C],
    row: NodeRow,
    clean: Bool,
    var missing: OrderedMap[JobId, UInt32],
    var orphans: OrderedMap[String, Orphan],
    signs: List[StartSign],
):
    """Records in `row`, at the version the beat wrote, what its applied
    listing left: the first listing since the hello is applied, whether the
    listing was `clean`, the confirmed containers `missing` left out by applied
    beats in a row, the host's `orphans`, and its start streak after the starts
    the listing showed (`signs`, `host_starts.after` at the beat's time, the
    row's `heard_at`). When a newer beat or hello moved the row first, nothing
    is written, and that one's own write stands. A write that fails is logged:
    the flag stays as it was, and the next beat's listing is judged as the first
    again. A change of the streak that was written is counted to the server's
    metrics (`host_starts.tell`)."""
    var before = row.record.state.starts.copy()
    var now = row.record.heard_at
    var starts = after(before, signs, now)
    var state = row.record.state.copy()
    state.first_listing_pending = False
    state.last_listing_clean = clean
    state.missing_in_a_row = missing^
    state.orphans = orphans^
    state.starts = starts.copy()
    try:
        var written = server.jobs[].settle_node(row, state^)
        if written:
            tell(row.record.host, before, starts, server.metrics)
    except e:
        var fields = List[LogField]()
        fields.append(LogField(String("host"), row.record.host.as_str()))
        fields.append(LogField(String("error"), String(e)))
        server.log.say_fields(
            LogLevel.Warn,
            "a heartbeat's listing flags could not be written to its host's row",
            fields,
        )


def _rows_answer[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    server: PassServer[S, I, P, Ss, C],
    context: BeatContext,
    listed: List[HeldJob],
    retired: List[String],
    room: Int,
) raises JobStoreError -> JobReply:
    """The per-job reply to a beat that changes nothing (the row applied a newer
    one first): the stops and starts that follow from the rows as they stand
    (`commands_now`), with no verdict on a result and no retired id answered,
    which the agent then reports again. Its listing's unknown jobs are named,
    and guard the host, as on a beat that applied it."""
    var unknown = unknown_of(server.jobs[], context.host, listed)
    var running = 0
    for i in range(len(unknown)):
        if not unknown.value_at(i):
            running += 1
    var judged = Judged(OrderedMap[String, StopReason](), running * 2 > len(listed))
    var served = commands_now(server.jobs[], context, listed, retired, judged, room, NoLogs())
    return JobReply(
        served[0].copy(),
        List[JobResultAck](),
        List[String](),
        True,
        served[1].copy(),
        OrderedMap[JobId, UInt32](),
        unknown.keys(),
        OrderedMap[String, Orphan](),
        judged^,
        List[StartSign](),
    )


def _context_of[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    server: PassServer[S, I, P, Ss, C], host: HostId, claim: Shape, booked: Resources
) -> BeatContext:
    """What the server knows of the host whose claim is `claim` for the start
    builder and the result commit."""
    ref capabilities = claim.capabilities()
    var ceiling = NetworkCeiling()
    try:
        ceiling = NetworkCeiling.from_capabilities(capabilities)
    except:
        pass
    return BeatContext(
        host=host.copy(),
        ceiling=ceiling^,
        host_jobs=reports_host_jobs(capabilities),
        layered_rootfs=reports_layered_rootfs(capabilities),
        vm_mounts=reports_vm_mounts(capabilities),
        mount_providers=reported_mount_providers(capabilities),
        xcodes=reported_xcodes(capabilities),
        vm_images=reported_vm_images(capabilities),
        classes=StartClasses(reports_egress_target(capabilities), OrderedSet[ClientName]()),
        shape=Optional[Resources](booked.copy()),
        os=reported_os(capabilities),
        polls_dispatch=reports_dispatch_poll(capabilities),
        metrics=server.metrics.copy(),
        limits=server.limits,
    )


def serve_host_jobs[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    server: PassServer[S, I, P, Ss, C],
    heartbeat: Heartbeat,
    applied: Optional[NodeRow],
    room: Int,
) raises Refused -> Optional[JobReply]:
    """The per-job half of the heartbeat of a host that reported
    `PER_JOB_CAPABILITY`, with room for `room` commands; none for any other
    host. The whole-host jobs placed on the host are served first (`serve_whole`:
    a ready report, a refusal, a cancel, a hello), then the listing is committed
    and the reply built (`serve_per_job`). The first listing after a hello loses
    the jobs that ran and are not listed (`lose_unlisted`). A beat the row did
    not apply is answered from the rows as they stand.

    Raises `Refused` `503 state-write-failed` for a read or a commit that
    failed."""
    var host: HostId
    try:
        host = HostId.new(heartbeat.host_id)
    except e:
        raise refused_of(Refusal.BadHeartbeatHostId(e^))
    var own = server.registry.own_host(host)
    if not own or not own.value().host.claim:
        return None
    var claim = own.value().host.claim.value().copy()
    var per_job = claim.capabilities().get(String(PER_JOB_CAPABILITY))
    if not per_job or per_job.value() != "true":
        return None
    var tainted = Bool(own.value().host.taint)
    var context = _context_of(server, host, claim, own.value().host.shape.resources())
    var sequenced = Bool(heartbeat.seq)
    var listed = heartbeat.jobs.copy()
    var retired = heartbeat.retired_jobs.copy()
    var served: JobReply
    try:
        if not applied:
            raise JobStoreError.node_moved(host)
        ref row = applied.value()
        # Every write of the listing is conditional on the version of the row
        # this beat wrote: once a newer beat or hello of the host moved it, the
        # rest of this listing changes nothing.
        var guarded = server.jobs[].guarded(host, row.version)
        var first = row.record.state.first_listing_pending
        var row_state = RowState(
            Optional[OrderedMap[JobId, UInt32]]() if sequenced
            else Optional[OrderedMap[JobId, UInt32]](row.record.state.missing_in_a_row.copy()),
            Optional[OrderedMap[String, Orphan]](row.record.state.orphans.copy()),
        )
        # The first listing after a hello loses the jobs that ran and are not
        # listed: their container went with the agent (design section 6.7,
        # step 6).
        if first:
            var held = List[String]()
            for i in range(len(listed)):
                held.append(listed[i].job_id.copy())
            for i in range(len(retired)):
                held.append(retired[i].copy())
            _ = lose_unlisted(guarded, host, held, server.metrics)
        # A whole-host job the host prepares for is moved before the listing is
        # committed (design section 5.4).
        var beat = WholeBeat(
            host.copy(),
            heartbeat.phase,
            heartbeat.exclusive_ready.copy(),
            heartbeat.exclusive_refused.copy(),
            first,
            tainted,
        )
        var taints = RegistryTaints(server.registry)
        _ = serve_whole(guarded, beat, server.whole_rules(), taints, server.metrics)
        served = serve_per_job(guarded, context, listed, retired, room, row_state^, NoLogs())
        # Whether the listing was clean is written to the row before the pass,
        # so a host that lists a job it holds no live allocation for takes no
        # start until it lists only its own (design section 8, row 37).
        settle(server, row, served.clean, served.missing.copy(), served.orphans.copy(), served.starts)
    except e:
        if not e.is_node_moved():
            server.metrics.store_write_failed()
            var fields = List[LogField]()
            fields.append(LogField(String("host"), host.as_str()))
            fields.append(LogField(String("error"), String(e)))
            server.log.say_fields(
                LogLevel.Warn, "a heartbeat's job listing could not be committed", fields
            )
            raise _unwritten()
        # A listing a newer beat or hello overtook is answered from the rows as
        # they stand.
        try:
            served = _rows_answer(server, context, listed, retired, room)
        except again:
            server.metrics.store_write_failed()
            raise _unwritten()
    return Optional[JobReply](served^)


def heartbeat[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](
    server: PassServer[S, I, P, Ss, C], beat: Heartbeat, who: Credential
) raises Refused -> HeartbeatReply:
    """The reply to `beat`, a heartbeat of a host: the registry's answer, the
    beat written as the host's row, and the per-job half added to the reply
    (`serve_host_jobs`) when the host reported the capability.

    Raises `Refused`: the registry's refusal, the row's (`beat_row`) or the
    commit's of the listing."""
    var reply: HeartbeatReply
    try:
        reply = server.registry.heartbeat(beat, who)
    except e:
        raise refused_of(e^)
    var applied = beat_row(server, beat)
    var room = MAX_COMMANDS - len(reply.commands)
    if room < 0:
        room = 0
    var served = serve_host_jobs(server, beat, applied, room)
    if served:
        var jobs = served.take()
        for i in range(len(jobs.commands)):
            reply.commands.append(jobs.commands[i].copy())
        reply.job_acks = jobs.job_acks.copy()
        reply.retired_acks = jobs.retired_acks.copy()
        reply.unknown_jobs = jobs.unknown_jobs.copy()
        var registry_exclusive = reply.exclusive.copy()
        if registry_exclusive:
            reply.exclusive = registry_exclusive^
        else:
            reply.exclusive = jobs.exclusive.copy()
    return reply^
