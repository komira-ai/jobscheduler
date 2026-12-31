# =============================================================================
# test_jobs_rows.mojo: the hosts a pass offers, read from the job store
# (`Offerer.offered`): what each open host carries and which hosts a start
# streak holds back.
#
# The port of the tests `a_read_offers_a_host_by_the_rule_its_agent_enforces`,
# `a_host_with_no_claim_is_offered_the_shapes_capacity_without_slack`,
# `a_host_held_back_by_its_starts_is_offered_only_for_its_probe` and `a_read_
# offers_a_host_the_open_file_table_its_claim_reports` of crates/js-lease-
# server/src/sched/jobs_rows_tests.rs.
#
# Differences from the Rust tests: the server is an `Offerer` over a registry
# of the pool `burst` (memory percent 90) and the job tables of a rig; the
# placer is a recording `HostSeen`; a `Duration` is a number of nanoseconds; the
# held-back test binds no host in the store (the bindings the store holds are
# `scan_stored`'s, which is not ported, and the test's assertions do not read
# them).
#
# Not ported, and why: `a_read_offers_the_open_hosts_of_the_rows_and_the_
# registry_and_no_closed_one`, `a_server_with_its_bindings_in_files_scans_no_
# stored_binding` and `the_scan_of_stored_bindings_returns_the_readable_ones`
# read the bindings the store holds as JSON rows (`BindingStore::scan_stored`,
# not ported); `a_host_known_by_its_row_is_told_to_the_engine_at_its_whole_
# memory` and `a_lost_host_offered_by_its_row_keeps_the_shape_its_hello_told_
# the_engine` assert what the placement engine (not ported) knows and books.
# `jobs_rows_two_tests.rs` needs the engine.
#
# Catches a capacity read from the wrong source (slack on a host that does not
# report load admission, none on one that does), a memory not cut to the pool's
# percent, a host with no claim given slack, a scratch quota read from a host
# that does not enforce one, a held-back host offered, a probe offered to more
# than one job or not at its time, a failed read of the store's clock or of a
# probed host's allocations that places anyway, and an open-file table not
# carried to the offer or its budget not booked.
# =============================================================================

from clock import ManualClock
from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from js_caps import HostOpenFiles, OPEN_FILES_BUDGET, OPEN_FILES_DEFAULT, OPEN_FILES_PER_JOB
from js_config.numbers import CpuSlack
from js_jobs import NodeHello, NodeState, StartStreak
from js_jobs._ordered import OrderedMap as LabelMap
from js_jobs_suite.interfere import INJECTED
from js_registry import SequentialSessions
from js_registry.testing import TestPlacer
from js_server_passes.rank import static_provider
from js_state import StoreTime
from js_types import HostId, MemoryPercent, ProviderId, Shape, TextMap as Caps, Timestamp
from js_wire import LOAD_ADMISSION_CAPABILITY, Phase

from js_server_passes.rows import HostSeen, Offered, Offerer, RowsError
from js_server_passes.testing import START_MS, Tables, booked, placed, spec
from js_server_passes.testing_rows import POOL_NAME, Pool, clocked_tables, host_id, pool_config, resources, shape_with

comptime GIB: UInt64 = 1 << 30
comptime _Placed = Offerer[TestPlacer, SequentialSessions, ManualClock]


struct _Told(HostSeen, Copyable, Movable):
    """A placer that records the hosts it was told of."""

    var hosts: ArcPointer[List[String]]

    def __init__(out self):
        self.hosts = ArcPointer[List[String]](List[String]())

    def host_seen(self, host: HostId, shape: Shape):
        self.hosts[].append(String(host.as_str()))


struct _World(Movable):
    """A server over a fake store: its offerer (the registry holds no host
    yet), the placer and the job tables."""

    var rig: Tables
    var offerer: _Placed
    var told: _Told

    def __init__(out self) raises:
        self.rig = clocked_tables()
        var config = pool_config()^.with_memory_percent(MemoryPercent.new(90))
        var clock = ManualClock(START_MS * 1_000_000)
        var registry = Pool(config^, clock^, SequentialSessions(), TestPlacer())
        var providers = List[ProviderId]()
        providers.append(static_provider())
        self.offerer = _Placed(registry^, providers^, CpuSlack.default())
        self.told = _Told()

    def row(mut self, host: String, claim: Optional[Shape]) raises:
        """The row of `host` as another server's hello wrote it, in `burst`,
        serving, of the usual shape and claiming `claim`."""
        _ = self.rig.jobs.hello_node(
            host_id(host),
            NodeHello(
                session=None,
                pool=String(POOL_NAME),
                claim=claim.copy(),
                shape=Optional[Shape](_usual()),
                labels=LabelMap[String, String](),
                phase=Phase.Serving,
                agent_process=None,
                agent_version=None,
                swap_bytes=None,
                agent_start_secs=None,
                silence_limit_ms=None,
            ),
        )

    def offered(mut self) raises RowsError -> Offered:
        """Runs a pass's read of the hosts at the registry's time."""
        return self.offerer.offered(
            self.rig.jobs, self.told.copy(), Timestamp.from_millis(START_MS), None
        )


def _usual() raises -> Shape:
    """The shape the tests' rows book: eight cores and 16 GiB on `x86_64`."""
    var caps = List[Tuple[String, String]]()
    caps.append(("arch", "x86_64"))
    return shape_with(caps)


def _claim(cores: UInt64, gib: UInt64, extra: List[Tuple[String, String]], arch: String = "x86_64") raises -> Shape:
    var caps = Caps()
    for pair in extra:
        _ = caps.insert(pair[0].copy(), pair[1].copy())
    _ = caps.insert("arch", arch.copy())
    return Shape.new(resources(cores * 1000, gib * GIB, 0, Optional[String]()), caps^)


def test_a_read_offers_a_host_by_the_rule_its_agent_enforces() raises:
    """A host that reports no load admission is held to the smaller of the
    pool's shape and its claim with the memory cut to the pool's percent and no
    CPU slack, and carries the scratch quota it enforces; one that reports load
    admission is held to its cores with the slack."""
    var w = _World()
    var old_caps = List[Tuple[String, String]]()
    old_caps.append(("scratch-quota", "project"))
    old_caps.append(("scratch-default-gib", "3"))
    var new_caps = List[Tuple[String, String]]()
    new_caps.append((String(LOAD_ADMISSION_CAPABILITY), "true"))
    w.row("far-new", Optional[Shape](_claim(8, 16, new_caps)))
    w.row("far-old", Optional[Shape](_claim(4, 8, old_caps)))
    var offered = w.offered()
    var old = offered.open.get(host_id("far-old")).value().copy()
    assert_true(not old.load_admission, "far-old reports no load admission")
    assert_true(Bool(old.quota_disk_bytes) and old.quota_disk_bytes.value() == 3 * GIB, "its quota")
    var ninety = MemoryPercent.new(90)
    var old_capacity = old.capacity.value().copy()
    assert_equal(old_capacity.cpu_millis, 4000)
    assert_equal(old_capacity.memory_bytes, ninety.of(8 * GIB))
    assert_equal(old_capacity.disk_bytes, 0)
    assert_equal(old_capacity.accelerators, 0)
    assert_true(not old_capacity.open_files, "no open-file table")
    var new = offered.open.get(host_id("far-new")).value().copy()
    assert_true(new.load_admission, "far-new reports load admission")
    assert_true(not new.quota_disk_bytes, "no quota")
    var slacked = new.capacity.value().copy()
    assert_equal(slacked.cpu_millis, 8800)
    assert_equal(slacked.memory_bytes, ninety.of(16 * GIB))
    assert_equal(slacked.disk_bytes, 0)
    assert_equal(slacked.accelerators, 0)
    assert_true(not slacked.open_files, "no open-file table")
    assert_equal(len(w.told.hosts[]), 2, "the engine is told of both hosts")


def test_a_host_with_no_claim_is_offered_the_shapes_capacity_without_slack() raises:
    """A host whose row keeps no claim is offered what its shape books, with no
    load admission and no quota."""
    var w = _World()
    w.row("far-bare", None)
    var offered = w.offered()
    var bare = offered.open.get(host_id("far-bare")).value().copy()
    assert_true(not bare.load_admission, "no load admission")
    assert_true(not bare.quota_disk_bytes, "no quota")
    assert_equal(bare.capacity.value().cpu_millis, 8000)


def _hold(w: _World, next_probe: StoreTime) raises:
    """Records a streak of three failed starts on `far-held`, its probe due at
    `next_probe`."""
    var row = w.rig.jobs.read_node(host_id("far-held")).value().copy()
    var state = row.record.state.copy()
    state.starts = StartStreak(failed=3, probes=0, next_probe=Optional[StoreTime](next_probe))
    assert_true(Bool(w.rig.jobs.settle_node(row, state^)), "the streak is recorded")


def _fails_with_injected(mut w: _World) raises -> Bool:
    try:
        _ = w.offered()
    except e:
        assert_true(INJECTED in e.message, e.message)
        return True
    return False


def test_a_host_held_back_by_its_starts_is_offered_only_for_its_probe() raises:
    """A host three starts failed in a row is not offered before its probe time
    (a failed read of the store's clock places nothing), offered for one job from
    it, and not again once the probe it was sent is a live allocation."""
    var w = _World()
    w.row("far-open", Optional[Shape](_usual()))
    w.row("far-held", Optional[Shape](_usual()))
    var now = w.rig.jobs.now()
    _hold(w, now.saturating_add(30 * 1_000_000_000))
    w.rig.store[].fail_clock(True)
    assert_true(_fails_with_injected(w), "a failed read of the clock places nothing")
    w.rig.store[].fail_clock(False)
    var offered = w.offered()
    assert_true(offered.hello.contains(host_id("far-held")), "heard from")
    assert_true(not offered.open.contains(host_id("far-held")), "held back")
    assert_true(not offered.open.get(host_id("far-open")).value().start_limit, "far-open is not limited")

    _hold(w, now)
    offered = w.offered()
    var limit = offered.open.get(host_id("far-held")).value().start_limit
    assert_true(Bool(limit) and limit.value() == 1, "a probe is offered for one job")
    assert_true(not offered.open.get(host_id("far-open")).value().start_limit, "far-open is not limited")

    var reads_before = 0
    while True:
        w.rig.store[].fail_read_after(reads_before)
        if not _fails_with_injected(w):
            break
        reads_before += 1
    w.rig.store[].fail_read_after(1_000_000_000)
    assert_true(reads_before >= 5, "at least five reads: " + String(reads_before))
    _ = w.rig.store[].take_reads()
    _ = w.offered()
    var reads = w.rig.store[].take_reads()
    var probe_read = -1
    for i in range(len(reads)):
        if reads[i].is_scan() and reads[i].key.endswith("/far-held/"):
            probe_read = i
            break
    assert_true(probe_read >= 0, "the probed host's allocations are read")
    w.rig.store[].fail_read_after(probe_read)
    assert_true(_fails_with_injected(w), "a failed read of the probed host's allocations places nothing")
    w.rig.store[].fail_read_after(1_000_000_000)

    _ = placed(w.rig.jobs, "job-probe", "far-held", spec(None), booked(1))
    offered = w.offered()
    assert_true(not offered.open.contains(host_id("far-held")), "the probe was sent")
    assert_true(offered.open.contains(host_id("far-open")), "far-open is offered")


def test_a_read_offers_a_host_the_open_file_table_its_claim_reports() raises:
    """A host whose claim reports an open-file table carries it and books its
    budget; a host that reports an incomplete or inconsistent one, or none,
    carries none."""
    var w = _World()
    var mac = List[Tuple[String, String]]()
    mac.append((String(OPEN_FILES_BUDGET), "245760"))
    mac.append((String(OPEN_FILES_PER_JOB), "65536"))
    mac.append((String(OPEN_FILES_DEFAULT), "2457"))
    var odd = List[Tuple[String, String]]()
    odd.append((String(OPEN_FILES_BUDGET), "245760"))
    odd.append((String(OPEN_FILES_PER_JOB), "2000"))
    odd.append((String(OPEN_FILES_DEFAULT), "2457"))
    w.row("far-mac", Optional[Shape](_claim(8, 16, mac, "arm64")))
    w.row("far-odd", Optional[Shape](_claim(8, 16, odd, "arm64")))
    w.row("far-none", Optional[Shape](_claim(8, 16, List[Tuple[String, String]](), "arm64")))
    var offered = w.offered()
    var mac_offer = offered.open.get(host_id("far-mac")).value().copy()
    var table = HostOpenFiles.new(245_760, 65_536, 2_457)
    assert_true(Bool(mac_offer.open_files) and mac_offer.open_files.value() == table.value(), "the table")
    var booked_files = mac_offer.capacity.value().open_files
    assert_true(Bool(booked_files) and booked_files.value() == 245_760, "the budget is booked")
    var names: List[String] = ["far-odd", "far-none"]
    for name in names:
        var offer = offered.open.get(host_id(name)).value().copy()
        assert_true(not offer.open_files, name + " carries no table")
        assert_true(not offer.capacity.value().open_files, name + " books no open files")


def main() raises:
    test_a_read_offers_a_host_by_the_rule_its_agent_enforces()
    test_a_host_with_no_claim_is_offered_the_shapes_capacity_without_slack()
    test_a_host_held_back_by_its_starts_is_offered_only_for_its_probe()
    test_a_read_offers_a_host_the_open_file_table_its_claim_reports()
    print("test_jobs_rows: ok")
