# =============================================================================
# test_jobs_rows_more.mojo: the hosts a pass offers when the bindings are in the
# store (`Offerer.read_rows` with the bindings of `BindingStore.scan_stored`),
# and what the placement engine is told of a host known by its row.
#
# The port of the tests `a_read_offers_the_open_hosts_of_the_rows_and_the_
# registry_and_no_closed_one`, `a_server_with_its_bindings_in_files_scans_no_
# stored_binding`, `the_scan_of_stored_bindings_returns_the_readable_ones`, `a_
# host_known_by_its_row_is_told_to_the_engine_at_its_whole_memory` and `a_lost_
# host_offered_by_its_row_keeps_the_shape_its_hello_told_the_engine` of
# crates/js-lease-server/src/sched/jobs_rows_tests.rs.
#
# Differences from the Rust tests:
# - The server is a `Rig` over a pool of twelve machines placing with `js-sched`
#   (memory percent 90), whose platform lists the `static` provider; its
#   bindings are a `BindingStore` over the rig's store, or over a file when the
#   test says the server keeps them there.
# - A pass reads the rows (`read_rows`), then scans the bindings the store holds
#   and puts them in what it read, as the Rust read does at the same point (the
#   scan is the last read), then offers (`offered_from`).
# - A `Duration` is a number of nanoseconds; a registry hello goes to the
#   registry directly (past the route), so no row is written.
# - The engine's capacity of a host is the scheduler's (`js_sched` view).
#
# Catches an offer that drops a host another server took the hello of, one that
# keeps offering a host a row, a binding or the registry's own record closes, a
# taint row of a held host that is never carried to the binding, a tainted host
# left out of the tainted hosts or a host closed for a passing cause put in
# them, and a pass that stops on one binding it cannot read; a scan that reads
# the store of a server that has none, fails whole on one bad value or returns a
# binding without its taint; a row's path that tells the engine the cut share of
# a host's memory where its hello told the whole.
# =============================================================================

from clock import ManualClock
from std.testing import assert_equal, assert_true

from js_jobs import NodeHello, NodeState, ScaleMark
from js_jobs._ordered import OrderedMap as LabelMap
from js_jobs_suite.interfere import INJECTED
from js_placer.map import worker
from js_registry import Binding, HostState
from js_registry.credential import Credential
from js_sched.scheduler.view import capacity as sched_capacity
from js_registry.ordered import OrderedMap
from js_server_passes.binding_store import BindingStore
from js_server_passes.place import PlacerSeen
from js_server_passes.rank import static_provider
from js_server_passes.rows import Offered, RowsError
from js_server_passes.testing import booked as booked_share, placed
from js_server_passes.testing_engine import GIB, JOIN, T0, Rig, Under, config_of, hello_of, pool, rig_of
from js_server_passes.testing_place import host, on_the_machine
from js_server_passes.testing_rows import shape_with
from js_state import Cond, Txn
from js_types import CordonHolder, HostId, ProviderId, Resources, Shape, TextMap, Timestamp
from js_types.cordon import Asker
from js_wire import HeldRun, HeldState, Phase, Taint
from json import JsonValue

comptime WHOLE: UInt64 = 251_388_604_416
"""The whole memory of the host the engine tests claim."""

comptime CUT: UInt64 = 226_249_743_974
"""90% of `WHOLE`: what the row books and the scheduler holds."""

comptime _TEN_MINUTES: UInt64 = 600 * 1_000_000_000


struct _World(Movable):
    """A server of a pool of up to twelve machines placing with `js-sched`: its
    agent side, whose registry holds no host yet, and the keeper of its
    bindings."""

    var rig: Rig
    var keeper: BindingStore[Under, ManualClock]

    def __init__(out self, bindings_in_store: Bool) raises:
        var extra = List[String]()
        extra.append("--placement")
        extra.append("js-sched")
        var config = config_of(pool(12, 8000, "memory_schedulable_percent = 90"), extra)
        var providers = List[ProviderId]()
        providers.append(static_provider())
        self.rig = rig_of(config, Optional[List[ProviderId]](providers^))
        if bindings_in_store:
            self.keeper = BindingStore[Under, ManualClock].in_store(self.rig.store.copy(), self.rig.clock.copy())
        else:
            self.keeper = BindingStore[Under, ManualClock](
                String(), OrderedMap[HostId, Binding](), self.rig.clock.copy()
            )

    def register(self, name: String) raises:
        """`name` says hello to the registry (past the route, so no row is
        written)."""
        _ = self.rig.registry().hello(hello_of(name, 16_000, 32 * GIB), Credential.of_token(JOIN))

    def row(self, name: String, pool: String, shape: Optional[Shape], phase: Phase) raises:
        """The row of `name` as another server's hello wrote it: in `pool`, of
        `shape` when it has one, announcing `phase`."""
        _ = self.rig.jobs[].hello_node(
            host(name),
            NodeHello(
                session=None,
                pool=pool.copy(),
                claim=shape.copy(),
                shape=shape.copy(),
                labels=LabelMap[String, String](),
                phase=phase,
                agent_process=None,
                agent_version=None,
                swap_bytes=None,
                agent_start_secs=None,
                silence_limit_ms=None,
            ),
        )

    def serving_row(self, name: String) raises:
        """The row of `name` as a hello wrote it, of the usual shape and
        serving."""
        self.row(name, "burst", Optional[Shape](_usual()), Phase.Serving)

    def bind(self, name: String, value: List[UInt8]) raises:
        """Stores `value` as the bytes of the binding row of `name`."""
        var put = Txn().put(String("hosts/binding/") + name, value.copy(), Cond.any())
        assert_true(self.rig.store[].txn(put^).is_ok(), "the binding row is stored")

    def bind_with(self, name: String, extra: List[Tuple[String, String]]) raises:
        """Stores a readable binding of `name` that `extra` adds fields to."""
        var credential = String("a") * 64
        for pair in extra:
            if pair[0] == "credential":
                credential = pair[1].copy()
        var value = JsonValue.empty_object()
        value.set_member("version", JsonValue.from_u64(1))
        value.set_member("credential", JsonValue.from_string(credential^))
        for pair in extra:
            if pair[0] != "credential":
                value.set_member(pair[0].copy(), JsonValue.from_string(pair[1].copy()))
        self.bind(name, List[UInt8](value.serialize().as_bytes()))

    def offered(mut self) raises RowsError -> Offered:
        """Runs a pass's read of the hosts at the registry's time: the rows, the
        bindings the store holds, then the offer."""
        var read = self.rig.agents.offerer.read_rows(self.rig.jobs[], None)
        try:
            var scanned = self.keeper.scan_stored(self.rig.agents.server.log.copy())
            if scanned:
                read.stored = scanned.value().copy()
        except e:
            raise RowsError(String(e))
        return self.rig.agents.offerer.offered_from(
            read, PlacerSeen(self.rig.agents.placer), Timestamp.from_millis(T0)
        )


def _usual() raises -> Shape:
    """The shape the tests' rows book: eight cores and 16 GiB on `x86_64`."""
    var caps = List[Tuple[String, String]]()
    caps.append(("arch", "x86_64"))
    return shape_with(caps)


def _taint() -> Taint:
    """A taint by the registry's own record."""
    return Taint(String("residue"), None, None)


def _names(hosts: List[HostId]) -> List[String]:
    """The host ids as text, in order."""
    var out = List[String]()
    for id in hosts:
        out.append(String(id.as_str()))
    return out^


def _is(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want), String(", ").join(got))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _strings(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def _fails_with_injected(mut w: _World) raises -> Bool:
    """Whether the read of the hosts fails, naming the injected failure."""
    try:
        _ = w.offered()
    except e:
        assert_true(INJECTED in String(e), String(e))
        return True
    return False


def test_a_read_offers_the_open_hosts_of_the_rows_and_the_registry_and_no_closed_one() raises:
    """Over a server that keeps bindings in the store, a host with an open
    serving row and a clean listing is offered, as is a live host of the registry
    with no row; a row with no booked shape, of another pool, not serving or not
    clean, a `taint/` row, a `hostmark/` row, a stored binding holding a taint, a
    host of a provider the platform does not list, and a registry host closed by
    its own taint, mark, cordon, release or listing are left out. A `taint/` row
    of a held host is put on the registry's record once. The tainted hosts are
    offered apart, and a binding that cannot be read is skipped."""
    var w = _World(True)
    for name in _strings(
        "held-open",
        "held-taint",
        "held-adopted",
        "held-adopted-twice",
        "held-mark",
        "held-cordon",
        "held-unclean",
        "held-norow",
        "held-norow-tainted",
    ):
        w.register(name)
    var busy = hello_of("held-releasing", 16_000, 32 * GIB)
    busy.held.append(HeldRun(String("run-1"), HeldState.Running))
    _ = w.rig.registry().hello(busy, Credential.of_token(JOIN))
    var registry = w.rig.registry()
    _ = registry.taint_host(host("held-taint"), _taint())
    _ = registry.taint_host(host("held-adopted-twice"), _taint())
    _ = registry.taint_host(host("held-norow-tainted"), _taint())
    registry.drain(host("held-mark"))
    var holder = Asker.Holder(CordonHolder.new("ops-1"))
    _ = registry.cordon(host("held-cordon"), _TEN_MINUTES, holder)
    for name in _strings(
        "held-open",
        "held-taint",
        "held-adopted",
        "held-adopted-twice",
        "held-mark",
        "held-cordon",
        "held-releasing",
        "held-unclean",
    ):
        w.serving_row(name)
    # Rows that no registry of this server holds.
    for name in _strings("far-open", "far-bound-taint", "far-unranked", "far-taint", "far-marked"):
        w.serving_row(name)
    w.row("far-no-shape", "burst", None, Phase.Serving)
    w.row("far-other-pool", "elsewhere", Optional[Shape](_usual()), Phase.Serving)
    w.row("far-draining", "burst", Optional[Shape](_usual()), Phase.Draining)
    w.serving_row("far-unclean")
    # Rows whose last listing was not clean, as the beat that applied it settles them.
    for name in _strings("held-unclean", "far-unclean"):
        var row = w.rig.jobs[].read_node(host(name)).value().copy()
        var state = row.record.state.copy()
        state.last_listing_clean = False
        assert_true(Bool(w.rig.jobs[].settle_node(row, state^)), "the listing is recorded")
    # Taints and marks the rows hold.
    _ = placed(w.rig.jobs[], "job-t1", "held-adopted", on_the_machine(1), booked_share(1))
    _ = placed(w.rig.jobs[], "job-t2", "held-adopted-twice", on_the_machine(1), booked_share(1))
    _ = placed(w.rig.jobs[], "job-t3", "far-taint", on_the_machine(1), booked_share(1))
    assert_true(w.rig.jobs[].mark_host(host("far-marked"), ScaleMark.Releasing, None), "the mark is set")
    # Bindings the store holds: open, tainted, naming an instance (of a provider
    # the platform does not list), and two that cannot be read.
    w.bind_with("far-open", List[Tuple[String, String]]())
    var tainted = List[Tuple[String, String]]()
    tainted.append(("taint_reason", "residue"))
    w.bind_with("far-bound-taint", tainted^)
    var named = List[Tuple[String, String]]()
    named.append(("instance_provider", "cloud"))
    named.append(("instance_id", "i-1"))
    w.bind_with("far-unranked", named^)
    w.bind("far-garbage", List[UInt8](String("not json").as_bytes()))
    var short = List[Tuple[String, String]]()
    short.append(("credential", "short"))
    w.bind_with("far-bad-credential", short^)

    # A read that fails at any read of the hosts (the `node/`, `taint/` and
    # `hostmark/` rows, the unclean hosts and the stored bindings, five reads or
    # more) says so, and the pass places nothing; the read past the last one is
    # the first that answers.
    var reads_before = 0
    var first = Optional[Offered]()
    while True:
        w.rig.store[].fail_read_after(reads_before)
        try:
            first = Optional[Offered](w.offered())
            break
        except e:
            assert_true(INJECTED in String(e), String(e))
        reads_before += 1
    w.rig.store[].fail_read_after(1_000_000_000)
    assert_true(reads_before >= 5, "at least five reads: " + String(reads_before))
    var offered = first.take()
    # Once the unclean hosts were read whole, a pass reads only the rows that
    # changed since; a failure at any of those reads, the changed row's
    # included, places nothing either.
    var changed = w.rig.jobs[].read_node(host("far-open")).value().copy()
    var same = changed.record.state.copy()
    assert_true(Bool(w.rig.jobs[].settle_node(changed, same^)), "the row is written again")
    var again = 0
    while True:
        w.rig.store[].fail_read_after(again)
        if not _fails_with_injected(w):
            break
        again += 1
    w.rig.store[].fail_read_after(1_000_000_000)
    assert_true(again >= 5, "at least five reads again: " + String(again))

    _is(_names(offered.open.keys()), _strings("far-open", "held-norow", "held-open"))
    _is(
        _names(offered.hello.keys()),
        _strings(
            "far-bound-taint",
            "far-draining",
            "far-marked",
            "far-no-shape",
            "far-open",
            "far-other-pool",
            "far-taint",
            "far-unclean",
            "far-unranked",
            "held-adopted",
            "held-adopted-twice",
            "held-cordon",
            "held-mark",
            "held-norow",
            "held-norow-tainted",
            "held-open",
            "held-releasing",
            "held-taint",
            "held-unclean",
        ),
    )
    # The hosts a taint closes: by a `taint/` row alone (`far-taint`), a stored
    # binding's taint alone (`far-bound-taint`), the registry's record (with a
    # row or without one) and a row taken on by the record; not a host closed
    # only by a mark, a cordon, a release under way, an unclean listing or a
    # phase that is not serving.
    _is(
        _names(offered.tainted.keys()),
        _strings(
            "far-bound-taint",
            "far-taint",
            "held-adopted",
            "held-adopted-twice",
            "held-norow-tainted",
            "held-taint",
        ),
    )
    # Only a taint row the registry's record does not hold yet is taken on.
    assert_equal(len(offered.adopted), 1)
    assert_equal(String(offered.adopted[0][0].as_str()), "held-adopted")
    assert_equal(String(offered.adopted[0][1]), "job-t1")
    var found = False
    for view in registry.hosts():
        if view.id == host("held-adopted"):
            found = True
            assert_true(Bool(view.taint), "the record holds the taint")
            var run = view.taint.value().run_id
            assert_true(Bool(run) and run.value() == "job-t1", "the taint names the job")
    assert_true(found, "the registry holds held-adopted")


def test_a_server_with_its_bindings_in_files_scans_no_stored_binding() raises:
    """A server that keeps its bindings in files has no stored bindings to scan,
    and its read of the hosts still offers a host with a row."""
    var w = _World(False)
    assert_true(not w.keeper.scan_stored(w.rig.agents.server.log.copy()), "no scan in file mode")
    w.serving_row("far-open")
    var offered = w.offered()
    _is(_names(offered.open.keys()), _strings("far-open"))


def test_the_scan_of_stored_bindings_returns_the_readable_ones() raises:
    """The scan of the stored bindings returns every binding it can read, by
    host, with its taint, and leaves out the ones it cannot read (not JSON, a
    credential that is not a credential)."""
    var w = _World(True)
    var tainted = List[Tuple[String, String]]()
    tainted.append(("taint_reason", "residue"))
    w.bind_with("bound", tainted^)
    w.bind_with("plain", List[Tuple[String, String]]())
    w.bind("garbage", List[UInt8](String("not json").as_bytes()))
    var short = List[Tuple[String, String]]()
    short.append(("credential", "short"))
    w.bind_with("bad-credential", short^)
    var found = w.keeper.scan_stored(w.rig.agents.server.log.copy()).value().copy()
    _is(_names(found.keys()), _strings("bound", "plain"))
    assert_true(Bool(found.get(host("bound")).value().taint()), "the bound host holds its taint")
    assert_true(not found.get(host("plain")).value().taint(), "the plain host holds none")
    w.rig.store[].fail_read_after(0)
    var failed = False
    try:
        _ = w.keeper.scan_stored(w.rig.agents.server.log.copy())
    except e:
        failed = True
        assert_true(INJECTED in String(e), String(e))
    assert_true(failed, "a failed scan is an error")


def _capped_claim() raises -> Shape:
    """The claim of a host of 88 cores and `WHOLE` memory with a memory cap of
    `WHOLE`."""
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    _ = caps.insert("memory-cap-bytes", String(WHOLE))
    return Shape.new(Resources.new(88_000, WHOLE, 0, Optional[String]()), caps^)


def _with_memory(shape: Shape, memory_bytes: UInt64) raises -> Shape:
    """`shape` with its memory set to `memory_bytes`."""
    var resources = Resources.new(shape.resources().cpu_millis(), memory_bytes, 0, Optional[String]())
    return Shape.new(resources^, shape.capabilities().copy())


def test_a_host_known_by_its_row_is_told_to_the_engine_at_its_whole_memory() raises:
    """A host this server knows by its `node/` row alone (another server took
    its hello), whose claim reports `WHOLE` with a memory cap of `WHOLE`, is told
    to the engine at its whole memory, exactly, with the cap: the shape a hello
    tells it, and not the 90% share the row books it at; and the scheduler books
    90% of it, `CUT`, once."""
    var w = _World(False)
    var booked = _with_memory(_capped_claim(), CUT)
    # The row books the cut share, the claim the whole.
    _ = w.rig.jobs[].hello_node(
        host("far-capped"),
        NodeHello(
            session=None,
            pool=String("burst"),
            claim=Optional[Shape](_capped_claim()),
            shape=Optional[Shape](booked.copy()),
            labels=LabelMap[String, String](),
            phase=Phase.Serving,
            agent_process=None,
            agent_version=None,
            swap_bytes=None,
            agent_start_secs=None,
            silence_limit_ms=None,
        ),
    )
    var offered = w.offered()
    assert_true(offered.open.contains(host("far-capped")), "the host is offered")
    var `guard` = w.rig.agents.placer.engine()
    assert_true(`guard`.cell[].engine.knows(host("far-capped"), _capped_claim()), "told at its whole memory")
    assert_true(not `guard`.cell[].engine.knows(host("far-capped"), booked), "not at the cut share")
    var capacity = sched_capacity(`guard`.cell[].engine.sched, worker(host("far-capped")))
    assert_equal(capacity.value().memory_bytes, CUT)
    `guard`.release()


def test_a_lost_host_offered_by_its_row_keeps_the_shape_its_hello_told_the_engine() raises:
    """A host whose hello this server took, and whose record here has gone lost
    while its row stays live (its beats now land on another server), keeps the
    shape its hello told the engine, its whole memory and cap, when a pass offers
    it by its row; and the scheduler still books 90% of that memory."""
    var w = _World(False)
    var hello = hello_of("near-capped", 88_000, WHOLE)
    _ = hello.capabilities.insert("memory-cap-bytes", String(WHOLE))
    _ = w.rig.registry().hello(hello, Credential.of_token(JOIN))
    var told = _capped_claim()
    var before = w.rig.agents.placer.engine()
    assert_true(before.cell[].engine.knows(host("near-capped"), told), "the hello told the engine")
    before.release()
    _ = w.rig.jobs[].hello_node(
        host("near-capped"),
        NodeHello(
            session=None,
            pool=String("burst"),
            claim=Optional[Shape](_capped_claim()),
            shape=Optional[Shape](_with_memory(_capped_claim(), CUT)),
            labels=LabelMap[String, String](),
            phase=Phase.Serving,
            agent_process=None,
            agent_version=None,
            swap_bytes=None,
            agent_start_secs=None,
            silence_limit_ms=None,
        ),
    )
    w.rig.advance(60_000)
    var lost = False
    for view in w.rig.registry().hosts():
        if view.id == host("near-capped"):
            lost = view.state == HostState.Lost
    assert_true(lost, "the host has gone lost")
    var offered = w.offered()
    assert_true(offered.open.contains(host("near-capped")), "the host is offered by its row")
    var `guard` = w.rig.agents.placer.engine()
    assert_true(`guard`.cell[].engine.knows(host("near-capped"), told), "the engine keeps the hello's shape")
    var capacity = sched_capacity(`guard`.cell[].engine.sched, worker(host("near-capped")))
    assert_equal(capacity.value().memory_bytes, CUT)
    `guard`.release()


def main() raises:
    test_a_read_offers_the_open_hosts_of_the_rows_and_the_registry_and_no_closed_one()
    test_a_server_with_its_bindings_in_files_scans_no_stored_binding()
    test_the_scan_of_stored_bindings_returns_the_readable_ones()
    test_a_host_known_by_its_row_is_told_to_the_engine_at_its_whole_memory()
    test_a_lost_host_offered_by_its_row_keeps_the_shape_its_hello_told_the_engine()
