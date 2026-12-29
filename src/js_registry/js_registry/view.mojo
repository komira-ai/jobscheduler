# =============================================================================
# view.mojo: the listing's view of one host.
#
# The port of `Registry::viewer` of crates/js-registry/src/registry/view.rs: what
# each host is, read from its record and its pool's settings. `Registry.hosts`
# and the cordon calls build their rows from it. A lost host shows no load and
# no figure of its load.
# =============================================================================

from js_types import HostId, HostMark, HostState, LeaseId, RequestId, Timestamp
from js_types.sched.usage import NodeLoad

from .config import PoolConfig
from .host_view import HostView
from .load import LoadSeconds
from .record import Record
from .state import pool_slot_of


def view_of(pools: List[PoolConfig], id: HostId, record: Record, now: Timestamp) -> HostView:
    """The listing of one host at `now`: its state, its claim and the shape it
    is listed with; a lost host shows no load and no figure of its load."""
    ref pool = pools[pool_slot_of(pools, record)]
    var state = record.state(now, pool.grace_ms())
    var lost = state == HostState.Lost
    var cordon_until = Optional[Timestamp]()
    if Bool(record.cordon) and record.cordon.value() > now:
        cordon_until = record.cordon
    var mark = Optional[HostMark]()
    if record.leaving:
        mark = Optional[HostMark](record.leaving.value().mark())
    var load = Optional[NodeLoad]()
    var seconds = LoadSeconds()
    var oom = Optional[UInt64]()
    var swap = Optional[UInt64]()
    var rss = Optional[UInt64]()
    if not lost:
        load = record.load.latest.copy()
        seconds = LoadSeconds(
            cpu_millis=record.load.seconds.cpu_millis.copy(),
            cpu_pressure_some_permille=record.load.seconds.cpu_pressure_some_permille.copy(),
        )
        oom = record.load.actions_oom_events
        swap = record.load.host_swap_used_bytes
        rss = record.load.agent_rss_bytes
    return HostView(
        id=id.copy(),
        state=state,
        phase=record.phase,
        lease=Optional[LeaseId](),
        leases=List[LeaseId](),
        shape=pool.fit_of(record.claim),
        memory=pool.headroom_of(record.claim),
        claim=record.claim.copy(),
        by_hello=pool.places_by_hello(),
        labels=record.labels.copy(),
        agent_version=record.agent_version.copy(),
        epoch=record.epoch,
        heard_since_hello=(not record.session) or record.beats > 0,
        releasing=not record.quiet(),
        taint=record.taint.copy(),
        mark=mark,
        reserved_for=Optional[RequestId](),
        drain_deadline=Optional[Timestamp](),
        cordon_until=cordon_until,
        cordon_holder=record.cordon_holder_at(now),
        load=load^,
        load_seconds=seconds^,
        actions_oom_events=oom,
        host_swap_used_bytes=swap,
        swap_bytes=record.swap_bytes,
        agent_rss_bytes=rss,
        agent_start_secs=record.agent_start_secs,
    )
