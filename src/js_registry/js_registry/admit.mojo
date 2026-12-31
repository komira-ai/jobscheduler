# =============================================================================
# admit.mojo: what the registry admits at hello.
#
# The port of crates/js-registry/src/registry/admit.rs. Admission has two steps:
# `judge` looks at the hello and the tables and refuses or admits it, changing
# nothing; `apply_hello` records what was admitted and cannot refuse. The
# registry (`registry.mojo`) takes its lock around each step, draws the
# session secret between them, and tells the placer what `apply_hello` listed.
#
# Differences from Rust:
#   - `judge` and `apply_hello` are free functions over the pools and the
#     tables, which the registry hands them while it holds its lock; the
#     session source, the clock and the placer stay with the registry.
#   - Rust's admission `Kept` is `_PriorHello`.
#   - Each `?` conversion of Rust (`map_err(Refusal::Invalid)` and the like) is
#     a small function that raises the refusal.
# =============================================================================

from js_caps import HostContract, RUNTIME, SCRATCH_QUOTA
from js_types import CordonHolder, HostId, HostState, Resources, Shape, Timestamp
from js_wire import Hello, Taint, Welcome

from .config import PoolConfig
from .config_shape import quota_default
from .credential import Binding, Credential
from .load import LoadKept
from .ordered import set_contains, set_of
from .record import Leaving, Record
from .refusal import Refusal, ShapeFault
from .session import SessionDigest
from .state import _State, pool_named, pool_slot, pool_slot_of, reserved_has


struct _Judged(Copyable, Movable):
    """What `judge` found of an admissible hello."""

    var host: HostId
    var protocol: UInt32
    var pool: Int
    var claim: Optional[Shape]
    var rebinding: Bool

    def __init__(out self, var host: HostId, protocol: UInt32, pool: Int, var claim: Optional[Shape], rebinding: Bool):
        self.host = host^
        self.protocol = protocol
        self.pool = pool
        self.claim = claim^
        self.rebinding = rebinding


struct _PriorHello(Movable):
    """What the registry holds of a host when a hello is judged or taken: the
    parts a new session keeps."""

    var binding: Optional[Binding]
    var taint: Optional[Taint]
    var cordon: Optional[Timestamp]
    var cordon_holder: Optional[CordonHolder]
    var leaving: Optional[Leaving]
    var prior_epoch: Optional[UInt64]

    def __init__(out self, state: _State, host: HostId):
        var at = state.records.find(host)
        var ending = set_contains(state.ending, host)
        self.binding = Optional[Binding]()
        self.taint = Optional[Taint]()
        self.cordon = Optional[Timestamp]()
        self.cordon_holder = Optional[CordonHolder]()
        self.leaving = Optional[Leaving]()
        self.prior_epoch = Optional[UInt64]()
        if ending:
            self.leaving = Optional[Leaving](Leaving.Releasing)
        if at >= 0:
            ref known = state.records.items[at]
            self.binding = known.binding.copy()
            self.taint = known.taint.copy()
            self.cordon = known.cordon
            self.cordon_holder = known.cordon_holder.copy()
            if not ending:
                self.leaving = known.leaving
            self.prior_epoch = Optional[UInt64](known.epoch)


struct Admission(Copyable, Movable):
    """A hello that was judged admissible, with the session secret drawn for
    it: opaque, and taken by `Registry.take_hello`."""

    var _hello: Hello
    var _credential: Credential
    var _host: HostId
    var _protocol: UInt32
    var _pool: Int
    var _claim: Optional[Shape]
    var _rebinding: Bool
    var _secret: String

    def __init__(
        out self,
        *,
        var hello: Hello,
        var credential: Credential,
        var host: HostId,
        protocol: UInt32,
        pool: Int,
        var claim: Optional[Shape],
        rebinding: Bool,
        var secret: String,
    ):
        self._hello = hello^
        self._credential = credential^
        self._host = host^
        self._protocol = protocol
        self._pool = pool
        self._claim = claim^
        self._rebinding = rebinding
        self._secret = secret^


struct Taken(Movable):
    """What `apply_hello` did: the welcome for the host, the host, and the
    shape the book listed it with, which the registry tells the placer."""

    var welcome: Welcome
    var host: HostId
    var listed: Optional[Shape]

    def __init__(out self, var welcome: Welcome, var host: HostId, var listed: Optional[Shape]):
        self.welcome = welcome^
        self.host = host^
        self.listed = listed^


def _host_of(text: String) raises Refusal -> HostId:
    try:
        return HostId.new(text)
    except e:
        raise Refusal.BadHostId(e^)


def _negotiated(hello: Hello) raises Refusal -> UInt32:
    try:
        return hello.negotiate()
    except e:
        raise Refusal.Invalid(e)


def _validated(hello: Hello) raises Refusal:
    try:
        hello.validate()
    except e:
        raise Refusal.Invalid(e)


def _contracted(contract: HostContract, hello: Hello) raises Refusal:
    try:
        contract.check(hello.capabilities)
    except e:
        raise Refusal.from_breach(e)


def judge(
    pools: List[PoolConfig],
    state: _State,
    hello: Hello,
    credential: Credential,
    rebind: Bool,
    now: Timestamp,
) raises Refusal -> _Judged:
    """Judges `hello` from `credential` against the tables, in the order the
    refusals have: a bad host id, a protocol or a field that breaks the wire
    rules, an unknown pool, a host id reserved to another source, one that
    another pool holds, one bound to another credential or instance (unless
    `rebind` lets a certificate take it over), one that is live, a host
    contract the pool's mode breaks, a shape below the pool's, the scratch
    quota rules, and a full pool. It changes nothing."""
    var host = _host_of(hello.host_id)
    var protocol = _negotiated(hello)
    _validated(hello)
    var pool = pool_named(pools, hello.pool)
    if pool < 0:
        raise Refusal.UnknownPool()
    ref config = pools[pool_slot(pools, pool)]
    if reserved_has(state, host):
        raise Refusal.HostListed()
    var known_at = state.records.find(host)
    if known_at >= 0:
        ref held = state.records.items[known_at].pool
        if Bool(held) and held.value() != pool:
            raise Refusal.HostListed()
    var kept = _PriorHello(state, host)
    var rebinding = False
    var bound_elsewhere = False
    if kept.binding:
        rebinding = rebind and kept.binding.value().credential() != credential
        bound_elsewhere = not kept.binding.value().admits(credential, hello.instance)
    if bound_elsewhere and not rebinding:
        raise Refusal.HostBound()
    if known_at >= 0:
        ref record = state.records.items[known_at]
        var same_process = False
        if Bool(hello.agent_process) and Bool(record.agent_process):
            same_process = hello.agent_process.value() == record.agent_process.value()
        var grace = pools[pool_slot_of(pools, record)].grace_ms()
        var live = record.state(now, grace) == HostState.Live
        if live and not same_process:
            raise Refusal.HostLive()
    var pool_shape = config.shape()
    var claim = Optional[Shape]()
    try:
        claim = Optional[Shape](hello.to_shape())
    except:
        claim = Optional[Shape]()
    var compared = Optional[Resources]()
    var gpus_both = UInt64(0)
    if claim:
        var capped = pool_shape.resources().capped_by(claim.value().resources())
        gpus_both = capped.gpus()
        compared = Optional[Resources](capped^)
    var exec = config.exec()
    if exec:
        var contract = HostContract(exec.value(), gpus_both > 0)
        _contracted(contract, hello)
    var meets_pool = False
    if Bool(claim) and Bool(compared):
        meets_pool = claim.value().satisfies(compared.value(), pool_shape.capabilities())
    if not meets_pool:
        raise Refusal.ShapeNotAccepted(ShapeFault.BelowFloor)
    var booked_disk = UInt64(0)
    if claim:
        booked_disk = claim.value().resources().disk_bytes()
    var quota_pool = pool_shape.capabilities().contains(String(SCRATCH_QUOTA))
    var default = quota_default(hello.capabilities)
    var fits = Bool(default) and default.value() <= booked_disk
    if quota_pool and not fits:
        raise Refusal.ShapeNotAccepted(ShapeFault.QuotaDefaultUnfit)
    var books_no_disk = pool_shape.resources().disk_bytes() == 0 or booked_disk == 0
    if not quota_pool and books_no_disk and Bool(default):
        raise Refusal.ShapeNotAccepted(ShapeFault.QuotaWithoutPoolDisk)
    var in_pool = 0
    for i in range(len(state.records.items)):
        var named = 0
        if state.records.items[i].pool:
            named = state.records.items[i].pool.value()
        if named == pool:
            in_pool += 1
    var room = True
    var cap = config.max_machines()
    if cap:
        room = in_pool < cap.value()
    if not (Bool(kept.prior_epoch) or room):
        raise Refusal.PoolFull()
    return _Judged(host^, protocol, pool, claim^, rebinding)


def apply_hello(pools: List[PoolConfig], mut state: _State, var admission: Admission, now: Timestamp) -> Taken:
    """Records the hello of `admission`: lists the host for its claim, takes
    over the parts of the old session a new one keeps (binding, taint, cordon
    and mark), and answers the welcome. The epoch counts from the record as it
    stands now, so a host that said hello since the judgement gets the next
    one."""
    var host = admission._host.copy()
    var kept = _PriorHello(state, host)
    ref config = pools[pool_slot(pools, admission._pool)]
    var epoch = UInt64(1)
    if kept.prior_epoch:
        epoch = kept.prior_epoch.value()
        if epoch != UInt64.MAX:
            epoch += 1
    config.list_claimed(state.book, host.copy(), admission._claim)
    var runs = List[String]()
    for run in admission._hello.held:
        runs.append(run.run_id.copy())
    var binding = Optional[Binding]()
    if Bool(kept.binding) and not admission._rebinding:
        binding = kept.binding.copy()
    else:
        binding = Optional[Binding](Binding(admission._credential.copy(), admission._hello.instance.copy()))
    var runtime = admission._hello.capabilities.get(String(RUNTIME))
    state.records.put(
        host,
        Record(
            pool=Optional[Int](admission._pool),
            binding=binding^,
            epoch=epoch,
            session=Optional[SessionDigest](SessionDigest.of(admission._secret)),
            phase=admission._hello.phase,
            heard=Optional[Timestamp](now),
            seated=Optional[Timestamp](),
            agent_version=Optional[String](admission._hello.agent_version.copy()),
            swap_bytes=admission._hello.swap_bytes,
            agent_start_secs=admission._hello.agent_start_secs,
            labels=admission._hello.labels.copy(),
            held=set_of(runs),
            beats=0,
            last_seq=Optional[UInt64](),
            taint=kept.taint.copy(),
            cordon=kept.cordon,
            cordon_holder=kept.cordon_holder.copy(),
            hello_at=Optional[Timestamp](now),
            runtime=runtime^,
            leaving=kept.leaving,
            claim=admission._claim.copy(),
            load=LoadKept(),
            agent_process=admission._hello.agent_process.copy(),
            providers_down=List[String](),
        ),
    )
    var listed = state.book.shape_of(host)
    var welcome = Welcome(
        admission._protocol,
        epoch,
        config.heartbeat_interval_ms(),
        config.grace_ms(),
        config.name().as_str(),
        admission._secret.copy(),
        False,
        Optional[UInt64](),
    )
    return Taken(welcome^, host^, listed^)
