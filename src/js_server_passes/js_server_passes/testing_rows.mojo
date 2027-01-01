# =============================================================================
# testing_rows.mojo: the registry and the `node/` rows the tests of admission
# and of the node rows read.
#
# The port of the helpers of crates/js-lease-server/src/agent_api_peer_rig.rs
# (`peer_of`, `shape_with`, `Row`, `write_row`) and of the `join` of
# crates/js-lease-server/src/agent_api_job_rig.rs that the tests of
# `node_rows.rs` and `admit_rows_tests.rs` use.
#
# This module is in the package, not in `tests/`, so that the tests of the
# passes build on one copy and its lines are measured.
#
# Differences from the Rust code:
# - A server is its registry (`pool_registry`) and its job store handle, over
#   the job tables of a `testing.Tables` rig: Rust's `Rig` also holds the
#   agents, the route and the placer, none of which these tests read. A peer
#   server (`peer_of`) is another `JobStore` over the store of the first, with a
#   registry of its own that holds no host.
# - `join` says the hello to the registry and writes the row the way
#   `record_hello` does (the claim and the shape the registry holds, the labels
#   and the phase of the hello), without the route, the session digest and the
#   pool cap.
# - `StandIn` is a machine provider whose catalog and launching a test sets, and
#   which counts the calls of its catalog: Rust's tests use `ElasticFake`.
# - The pool is the Rust rig's pool `burst` (eight cores, 16 GiB, `x86_64`, up
#   to four hosts, placed by what its hosts report), booking whole hosts.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock
from js_elastic import (
    AcquireRequest,
    Acquired,
    BlockTerms,
    BootStep,
    Capacity,
    CapacityProvider,
    Held,
    Hello as ProviderHello,
    HostRef,
    NoEvents,
    Observed,
    Offer,
    PriceUnit,
    ProviderCaps,
    ProviderError,
    Purchase,
    Quota,
    ReadyCatalog,
    Released,
)
from js_jobs import NodeHello
from js_jobs._ordered import OrderedMap
from js_jobs.ids import RandomIds
from js_jobs.store.job_store import JobStore
from js_jobs_suite.interfere import Interfere
from js_jobs_suite.shared import Shared
from js_registry import PoolConfig, Registry, SequentialSessions
from js_registry.testing import TestPlacer, class_, cred, hello, provider_id, resources
from js_state_conformance import FakeBackend
from js_types import Accelerator, ExecMode, HostId, IsaLevel, ProviderId, Shape, TextMap
from js_wire import HOST_JOBS_CAPABILITY, Phase

from .admission import JobAdmission, PoolAdmit
from .testing import Tables, START_MS, tables

comptime Jobs = JobStore[Interfere[Shared[FakeBackend.S]], RandomIds]
"""The job store of a `testing.Tables` rig."""

comptime Admitting = JobAdmission[
    Interfere[Shared[FakeBackend.S]], RandomIds, StandIn, ManualClock, TestPlacer, SequentialSessions, ManualClock
]
"""Admission over a registry of the tests and the job store of a rig."""

comptime Launch = PoolAdmit[StandIn, ManualClock]
"""The pool's launching providers, as the tests give them."""

comptime Pool = Registry[TestPlacer, SequentialSessions, ManualClock]
"""The registry of the tests."""

comptime POOL_NAME = "burst"
"""The pool the hosts of the tests join."""


def host_id(name: String) raises -> HostId:
    """The host id `name`."""
    return HostId.new(name)


def clocked_tables() raises -> Tables:
    """Empty job tables whose clock is at `START_MS` milliseconds."""
    var rig = tables()
    rig.clock.advance_ns(START_MS * 1_000_000)
    return rig^


def pool_config() raises -> PoolConfig:
    """The pool `burst`: up to four hosts of eight cores and 16 GiB on
    `x86_64`, each placed by what its hello reports."""
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    var shape = Shape.new(resources(8000, UInt64(16) << 30, 0, Optional[String]()), caps^)
    return PoolConfig.new(provider_id(POOL_NAME), class_(), shape^, 4).placing_by_hello()


def pool_registry(clock: ManualClock) raises -> Pool:
    """A registry of the pool `burst` that holds no host, reading `clock`."""
    return Pool(pool_config(), clock.copy(), SequentialSessions(), TestPlacer())


def peer_of(rig: Tables) raises -> ArcPointer[Jobs]:
    """A second server's job store over the store of `rig`: the rows the first
    one wrote are the second one's, which holds no host in its registry."""
    return ArcPointer[Jobs](Jobs.new(rig.store.copy(), RandomIds()))


def shape_with(caps: List[Tuple[String, String]]) raises -> Shape:
    """A shape of eight cores and 16 GiB with the capabilities `caps`."""
    var map = TextMap()
    for pair in caps:
        _ = map.insert(pair[0].copy(), pair[1].copy())
    return Shape.new(resources(8000, UInt64(17_179_869_184), 0, Optional[String]()), map^)


@fieldwise_init
struct Row(Copyable, Movable):
    """What a row written by `write_row` announces."""

    # The host.
    var host: String
    # The pool the host joined.
    var pool: String
    # Whether the host's claim reports `host-jobs`; a host with no claim when
    # none.
    var host_jobs: Optional[Bool]
    # Whether the row has a booked shape.
    var booked: Bool


def row(host: String, pool: String, host_jobs: Optional[Bool]) -> Row:
    """A row of `host` in the pool `pool`, with a booked shape, whose claim says
    `host_jobs`."""
    return Row(host.copy(), pool.copy(), host_jobs, True)


def write_row(jobs: Jobs, said: Row, phase: Phase) raises:
    """Writes the `node/` row of a host as its first hello would, in `phase`, the
    way a server that took the hello does, without a registry."""
    var claim = Optional[Shape]()
    if said.host_jobs:
        var value = String("false")
        if said.host_jobs.value():
            value = String("true")
        var pairs = List[Tuple[String, String]]()
        pairs.append(("arch", "x86_64"))
        pairs.append((String(HOST_JOBS_CAPABILITY), value))
        claim = Optional[Shape](shape_with(pairs))
    var shape = Optional[Shape]()
    if said.booked:
        var pairs = List[Tuple[String, String]]()
        pairs.append(("arch", "x86_64"))
        shape = Optional[Shape](shape_with(pairs))
    var labels = OrderedMap[String, String]()
    _ = labels.insert("zone", "z1")
    _ = jobs.hello_node(
        host_id(said.host),
        NodeHello(
            session=None,
            pool=said.pool.copy(),
            claim=claim^,
            shape=shape^,
            labels=labels^,
            phase=phase,
            agent_process=None,
            agent_version=None,
            swap_bytes=None,
            agent_start_secs=None,
            silence_limit_ms=None,
        ),
    )


def join(registry: Pool, jobs: Jobs, name: String, host_jobs: Bool = False) raises:
    """Says the hello of the host `name` (pool `burst`, serving, capabilities
    `per-job` and `arch=x86_64`) to `registry`, and writes the row of the host
    into `jobs` with the claim and the shape the registry holds for it."""
    var said = hello(name)
    said.pool = String(POOL_NAME)
    var caps = TextMap()
    _ = caps.insert("per-job", "true")
    _ = caps.insert("arch", "x86_64")
    if host_jobs:
        _ = caps.insert(String(HOST_JOBS_CAPABILITY), "true")
    said.capabilities = caps^
    _ = registry.hello(said, cred("t"))
    var id = host_id(name)
    var own = registry.own_host(id).value().copy()
    var labels = OrderedMap[String, String]()
    for key in said.labels.keys():
        _ = labels.insert(key.copy(), said.labels.get(key).value())
    _ = jobs.hello_node(
        id,
        NodeHello(
            session=None,
            pool=said.pool.copy(),
            claim=own.host.claim.copy(),
            shape=Optional[Shape](own.host.shape.copy()),
            labels=labels^,
            phase=said.phase,
            agent_process=said.agent_process.copy(),
            agent_version=Optional[String](said.agent_version.copy()),
            swap_bytes=said.swap_bytes,
            agent_start_secs=said.agent_start_secs,
            silence_limit_ms=None,
        ),
    )


def offer_of(id: String, cpu_millis: UInt64, memory_bytes: UInt64, price_cents: Optional[UInt64]) raises -> Offer:
    """An offer of a Linux `x86_64` container machine of `cpu_millis` and
    `memory_bytes` for `price_cents` an hour."""
    return Offer(
        id=id.copy(),
        zone=Optional[String](),
        cpu_millis=cpu_millis,
        memory_bytes=memory_bytes,
        disk_bytes=UInt64(100) << 30,
        accelerator=Optional[Accelerator](),
        os="linux",
        arch="x86_64",
        isa_level=Optional[IsaLevel](),
        exec=ExecMode.Container,
        price_cents_per_hour=price_cents,
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=Optional[Purchase](),
        quota=Optional[Quota](),
        block=Optional[BlockTerms](),
    )


struct StandIn(CapacityProvider, Copyable, Movable):
    """A machine provider for the tests: its id, whether it launches, what it
    could ever offer, the offers its catalog answers or the error it fails
    with, and how many times its catalog was asked. A copy is the same
    provider."""

    comptime Catalog = ReadyCatalog
    comptime Events = NoEvents

    var _name: String
    var _launches: Bool
    var _caps: ProviderCaps
    var _offers: List[Offer]
    var _error: Optional[ProviderError]
    var _asked: ArcPointer[Int]

    def __init__(
        out self,
        name: String,
        launches: Bool,
        var caps: ProviderCaps,
        var offers: List[Offer],
        var error: Optional[ProviderError],
    ):
        """A provider named `name` that launches or not."""
        self._name = name.copy()
        self._launches = launches
        self._caps = caps^
        self._offers = offers^
        self._error = error^
        self._asked = ArcPointer[Int](0)

    def asked(self) -> Int:
        """How many times its catalog was asked."""
        return self._asked[]

    def id(self) -> ProviderId:
        return ProviderId(_checked=self._name)

    def can_launch(self) -> Bool:
        return self._launches

    def capabilities(self) -> ProviderCaps:
        return self._caps.copy()

    def catalog(self) -> ReadyCatalog:
        self._asked[] += 1
        if self._error:
            return ReadyCatalog.failed(self._error.value())
        return ReadyCatalog.offers(self._offers.copy())

    def capacity(self) -> Capacity:
        return Capacity(supplied=0, can_add=Optional[UInt32]())

    def host_prep(self, offer: Offer) -> List[BootStep]:
        return List[BootStep]()

    def payload_limit(self) -> Int:
        return 0

    def acquire(self, request: AcquireRequest) -> Acquired:
        return Acquired.Unknown()

    def list(self) raises ProviderError -> List[Held]:
        return List[Held]()

    def release(self, id: HostRef) -> Released:
        return Released.Unknown()

    def observe(self, id: HostRef) -> Observed:
        return Observed.Unknown()

    def verify_instance(self, hello: ProviderHello) -> Optional[HostRef]:
        return Optional[HostRef]()
