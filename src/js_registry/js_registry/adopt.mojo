# =============================================================================
# adopt.mojo: the registry as a cache of the store's `node/<host>` rows: a
# session another server's hello wrote is adopted, and a hello admitted here is
# numbered by the store (`renumber_host`) or given up when the store could not
# record it (`abandon_host`).
#
# The port of crates/js-registry/src/registry/adopt.rs. The functions change the
# tables of one `_State`; `Registry` takes the lock around each and tells the
# placer of an adopted host.
#
# Differences from Rust:
#   - `Adopted` is a struct with comptime members, as the other enums here.
#   - `NodeSession.silent_for` is `UInt64` nanoseconds, and `session` is the
#     32 bytes of the digest as a list.
#   - `adopt_session` answers the shape the book lists the host with, which the
#     registry tells the placer, beside the verdict.
# =============================================================================

from js_caps import RUNTIME
from js_types import CordonHolder, HostId, Shape, TextMap, Timestamp
from js_wire import Phase, Taint

from .config import PoolConfig
from .credential import Binding
from .load import LoadKept
from .ordered import set_contains
from .record import Leaving, Record
from .session import SessionDigest
from .state import _State, pool_named


@fieldwise_init
struct NodeSession(Copyable, Movable):
    """A session another server's hello wrote, as a caller read it from the
    store."""

    # The epoch of the hello that began the session.
    var epoch: UInt64
    # The digest of the session secret (`session_digest`); none when the row
    # keeps none, and then no heartbeat matches the session.
    var session: Optional[List[UInt8]]
    # The name of the pool the host joined.
    var pool: String
    # The shape the host announced.
    var claim: Optional[Shape]
    # The labels the host announced.
    var labels: TextMap
    # The phase the host last announced.
    var phase: Phase
    # The agent process id of the hello, when it sent one.
    var agent_process: Optional[String]
    # The agent version of the hello, when the row keeps one.
    var agent_version: Optional[String]
    # The swap size of the hello, in bytes, when the row keeps one.
    var swap_bytes: Optional[UInt64]
    # The agent start time of the hello, in whole seconds since the epoch,
    # when the row keeps one.
    var agent_start_secs: Optional[UInt64]
    # How long before now the row was last heard, by the store's clock, in
    # nanoseconds.
    var silent_for: UInt64
    # The binding the row keeps, used when the registry holds none for the
    # host.
    var binding: Optional[Binding]


@fieldwise_init
struct Adopted(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What `adopt` did with a session."""

    var _v: UInt8

    # The session is now the registry's record of the host.
    comptime Installed = Adopted(_v=0)
    # The registry holds this epoch or a newer one: nothing changed.
    comptime Kept = Adopted(_v=1)
    # The session names a pool the registry has not: nothing changed.
    comptime UnknownPool = Adopted(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self._v == 0:
            writer.write("Installed")
        elif self._v == 1:
            writer.write("Kept")
        else:
            writer.write("UnknownPool")


@fieldwise_init
struct Adoption(Copyable, Movable):
    """The verdict on a session, and the shape the book lists the host with
    when it was installed."""

    # What was done.
    var adopted: Adopted
    # The shape to tell the placer; none unless the session was installed.
    var told: Optional[Shape]


def adopt_session(
    pools: List[PoolConfig], mut state: _State, host: HostId, node: NodeSession, now: Timestamp
) -> Adoption:
    """Takes the session of `host` that another server's hello wrote into the
    tables, as if its hello had been admitted here, when the registry holds no
    record of the host, holds one with no session, or holds one of an older
    epoch than `node.epoch`. The record keeps its taint, cordon, holder, mark
    and binding (the binding of `node` when it has none). No admission check
    runs: the row is the decision another server already made."""
    var pool = pool_named(pools, node.pool)
    if pool < 0:
        return Adoption(Adopted.UnknownPool, Optional[Shape]())
    var at = state.records.find(host)
    var newer = at < 0
    if at >= 0:
        ref known = state.records.items[at]
        newer = (not known.session) or known.epoch < node.epoch
    if not newer:
        return Adoption(Adopted.Kept, Optional[Shape]())
    var silent_ms = node.silent_for // 1_000_000
    var heard_ms = UInt64(0)
    if now.millis() > silent_ms:
        heard_ms = now.millis() - silent_ms
    var heard = Timestamp.from_millis(heard_ms)
    var leaving = Optional[Leaving]()
    var binding = Optional[Binding]()
    var taint = Optional[Taint]()
    var cordon = Optional[Timestamp]()
    var cordon_holder = Optional[CordonHolder]()
    if at >= 0:
        ref known = state.records.items[at]
        leaving = known.leaving
        binding = known.binding.copy()
        taint = known.taint.copy()
        cordon = known.cordon
        cordon_holder = known.cordon_holder.copy()
    if set_contains(state.ending, host):
        leaving = Optional[Leaving](Leaving.Releasing)
    if not binding:
        binding = node.binding.copy()
    pools[pool].list_claimed(state.book, host, node.claim)
    var runtime = Optional[String]()
    if node.claim:
        runtime = node.claim.value().capabilities().get(String(RUNTIME))
    var session = Optional[SessionDigest]()
    if node.session:
        session = Optional[SessionDigest](SessionDigest.from_bytes(node.session.value()))
    state.records.put(
        host,
        Record(
            pool=Optional[Int](pool),
            binding=binding^,
            epoch=node.epoch,
            session=session^,
            phase=node.phase,
            heard=Optional[Timestamp](heard),
            seated=Optional[Timestamp](),
            agent_version=node.agent_version.copy(),
            swap_bytes=node.swap_bytes,
            agent_start_secs=node.agent_start_secs,
            labels=node.labels.copy(),
            held=List[String](),
            beats=0,
            last_seq=Optional[UInt64](),
            taint=taint^,
            cordon=cordon,
            cordon_holder=cordon_holder^,
            hello_at=Optional[Timestamp](heard),
            runtime=runtime^,
            leaving=leaving,
            claim=node.claim.copy(),
            load=LoadKept(),
            agent_process=node.agent_process.copy(),
            providers_down=List[String](),
        ),
    )
    return Adoption(Adopted.Installed, state.book.shape_of(host))


def renumber_host(mut state: _State, host: HostId, from_epoch: UInt64, to_epoch: UInt64) -> Bool:
    """Gives the record of `host` whose epoch is `from_epoch` the epoch
    `to_epoch`; false, and nothing changed, when there is no such record."""
    var at = state.records.find(host)
    if at < 0 or state.records.items[at].epoch != from_epoch:
        return False
    state.records.items[at].epoch = to_epoch
    return True


def abandon_host(mut state: _State, host: HostId, epoch: UInt64, now: Timestamp) -> Bool:
    """Ends the session of `host` when the registry holds it in session epoch
    `epoch`, as if the host had not said hello since a restart: its taint,
    cordon and binding are kept, and its retention counts from `now`. False,
    and nothing changed, otherwise."""
    var at = state.records.find(host)
    if at < 0:
        return False
    ref record = state.records.items[at]
    if record.epoch != epoch or not record.session:
        return False
    record.session = Optional[SessionDigest]()
    record.heard = Optional[Timestamp]()
    record.seated = Optional[Timestamp](now)
    return True
