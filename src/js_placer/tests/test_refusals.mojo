# =============================================================================
# test_refusals.mojo: why a host was not given a queued job: what the walk books of the scheduler's refusals, what a pass logs of them and what it tells the metrics.
#
# The port of a_host_full_of_cpu_books_a_cpu_refusal_with_its_figures,
# a_host_full_of_memory_books_a_predicted_memory_refusal,
# a_host_over_the_flat_guard_books_a_booked_memory_refusal,
# a_pass_logs_one_line_per_host_and_counts_each_refusal,
# a_host_full_by_memory_bookings_is_refused_for_memory_and_says_so,
# a_host_refused_for_two_kinds_says_both_on_one_line,
# a_measured_hosts_refusal_line_carries_the_measurement_it_used and
# a_host_with_a_provider_down_is_refused_for_it_and_says_so of
# crates/js-sched-placer/src/refusals_tests.rs. The others of that file are in test_refusal_book.mojo.
#
# Differences from the Rust tests:
#
#   - The lines are read back from a capturing `PlaceLog` given to the engine's history
#     (`engine.sizes.log`); a line carries its target (`js_placer::refusals: `) where the Rust
#     subscriber is built without targets, and no leading padding of a DEBUG line.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import mount_provider_key
from js_jobs import Booked, Capacity, JobRecord, Needs
from js_placer.engine import Engine, Settings
from js_placer.engine_hosts import heard
from js_placer.engine_predict import take_refused
from js_placer.engine_walk import walk_jobs
from js_placer.log import PlaceLog
from js_placer.pass_sinks import JobHosts, NoStarts
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs_with
from js_placer.refusal_book import Refused, Tally
from js_placer.room import OpenHost
from js_placer.testing import Tables, at, host
from js_placer.testing_engine import candidate, engine_over, engine_with, every, submit_needs
from js_placer.testing_room import GIB, Said, Told
from js_sched import LoadConfig, Refusal, RefusalKind
from js_sched.ordered import OrderedMap
from js_types import Candidate, HostId, JobId, Resources, Shape, TextMap
from js_types.sched.usage import NodeLoad
from js_whole import WholeNodeConfig
from clock import ManualClock

comptime TARGET: String = "js_placer::refusals: "


def _need(cpu_millis: UInt64, memory_bytes: UInt64) raises -> Needs:
    return Needs.shape(Resources.new(cpu_millis, memory_bytes, 0, Optional[String]()))


# The host `a` offered to a walk.
def _open() raises -> OrderedMap[HostId, OpenHost]:
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), OpenHost())
    return open^


# Walks one new job of `needs` named `id` on `e`; whether it was placed.
def _walk(mut e: Engine, tables: Tables, id: String, var needs: Needs) raises -> Bool:
    var job = submit_needs(tables, id, needs^, 600)
    var queued = List[JobRecord]()
    queued.append(job^)
    var walked = walk_jobs(e, queued, _open(), at(0))
    return len(walked[0]) == 1


# An engine over the host `a` of 8 cores and 16 GiB, under `load`.
def _engine(load: LoadConfig) raises -> Engine:
    var settings = Settings()
    settings.load = load
    var spec = List[Tuple[String, List[UInt64]]]()
    spec.append(("a", List[UInt64]()))
    return engine_with(settings^, every(spec))


# The lines of `lines` that contain `needle`.
def _with(lines: List[String], needle: String) -> List[String]:
    var out = List[String]()
    for line in lines:
        if needle in line:
            out.append(line.copy())
    return out^


def _refusal(kind: RefusalKind, counted: UInt64, new: UInt64, limit: UInt64) -> Refusal:
    return Refusal.of(kind, counted, new, limit)


# A placer over the host `a` of 8 cores and `memory` bytes that says its lines to `log`, with `a` heard.
def _placer(memory: UInt64, log: PlaceLog) raises -> SchedPlacer[ManualClock]:
    var placer = SchedPlacer[ManualClock](Settings(), ManualClock())
    var `guard` = placer.engine()
    `guard`.cell[].engine.sizes.log = log.copy()
    `guard`.release()
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    placer.host_up(host("a"), Shape.new(Resources.new(8_000, memory, 0, Optional[String]()), caps^))
    placer.heard(host("a"), Optional[NodeLoad]())
    return placer^


def _hosts(var open: OrderedMap[HostId, OpenHost]) raises -> JobHosts:
    var hello = List[HostId]()
    hello.append(host("a"))
    return JobHosts(open^, hello^, List[HostId](), Optional[WholeNodeConfig]())


def _said(told: Told) -> List[Said]:
    return told.pairs()


# Behaviour: a host that holds a job booking eight cores refuses a job of two cores for the
# CPU slack, and the walk books it for the host with the job's name and the figures:
# 8000 m charged, 2000 m new, 8800 m allowed (the default slack of 1.1).
def test_a_host_full_of_cpu_books_a_cpu_refusal_with_its_figures() raises:
    var e = _engine(LoadConfig())
    var tables = Tables()
    assert_true(_walk(e, tables, "j1", _need(8_000, GIB)))
    assert_false(_walk(e, tables, "j2", _need(2_000, GIB)))
    var refused = take_refused(e)
    assert_equal(refused.count(host("a"), RefusalKind.Cpu), UInt64(1))
    var latest = refused.latest(host("a"), RefusalKind.Cpu).value().copy()
    assert_equal(String(latest.job.as_str()), "j2")
    assert_true(latest.refusal == _refusal(RefusalKind.Cpu, 8_000, 2_000, 8_800))
    assert_equal(refused.count(host("a"), RefusalKind.PredictedMemory), UInt64(0))
    assert_true(take_refused(e).is_empty(), "taking empties the book")


# Behaviour: a host holding a job of 12 GiB refuses one of 8 GiB for predicted memory, with
# the memory counted and the job's as the figures.
def test_a_host_full_of_memory_books_a_predicted_memory_refusal() raises:
    var e = _engine(LoadConfig())
    var tables = Tables()
    assert_true(_walk(e, tables, "j1", _need(1_000, 12 * GIB)))
    assert_false(_walk(e, tables, "j2", _need(1_000, 8 * GIB)))
    var refused = take_refused(e)
    var latest = refused.latest(host("a"), RefusalKind.PredictedMemory).value().copy()
    assert_equal(latest.refusal.counted, 12 * GIB)
    assert_equal(latest.refusal.new, 8 * GIB)
    assert_equal(refused.count(host("a"), RefusalKind.Cpu), UInt64(0))


# Behaviour: with memory slack on the predicate, the flat memory guard is what refuses the
# second job, and the walk books it as booked memory with the flat sum held.
def test_a_host_over_the_flat_guard_books_a_booked_memory_refusal() raises:
    var load = LoadConfig()
    load.s_mem_permille = 500
    var e = _engine(load)
    var tables = Tables()
    assert_true(_walk(e, tables, "j1", _need(1_000, 12 * GIB)))
    assert_false(_walk(e, tables, "j2", _need(1_000, 8 * GIB)))
    var refused = take_refused(e)
    var latest = refused.latest(host("a"), RefusalKind.BookedMemory).value().copy()
    assert_equal(latest.refusal.counted, 12 * GIB)
    assert_equal(latest.refusal.new, 8 * GIB)
    assert_equal(refused.count(host("a"), RefusalKind.PredictedMemory), UInt64(0))


# Behaviour: in a pass where a host refuses a queued job for CPU (the job behind it, the same
# size, is not offered the host: it would wait too), the pass logs one debug line for the refusal
# naming the job, the host, the reason and the figures, one debug line for the host with the
# count and the figures of the latest refusal, one info line for the pass with the count (so
# the default log level says that and why hosts are not full, in one line whatever the number
# of hosts), and tells the metrics the refusal by host and reason. A second pass logs its own
# lines and tells the metrics again.
def test_a_pass_logs_one_line_per_host_and_counts_each_refusal() raises:
    var log = PlaceLog.capturing_debug_targets()
    var placer = _placer(16 * GIB, log)
    var tables = Tables()
    var on = _hosts(_open())
    var told = Told()
    _ = submit_needs(tables, "j1", _need(8_000, GIB), 600)
    var first = place_jobs_with(placer, tables.jobs, on, NoStarts(), told.copy())
    assert_equal(len(first), 1)
    assert_equal(first[0], JobId.parse("j1"))
    assert_equal(len(told.pairs()), 0, "nothing refused yet")
    _ = log.taken()
    _ = submit_needs(tables, "j2", _need(2_000, GIB), 600)
    _ = submit_needs(tables, "j3", _need(2_000, GIB), 600)
    for round in range(1, 3):
        assert_equal(len(place_jobs_with(placer, tables.jobs, on, NoStarts(), told.copy())), 0)
        var logged = log.taken()
        var summary = _with(logged, "a host refused queued jobs in this pass")
        assert_equal(len(summary), 1, String("\n").join(logged))
        assert_true(summary[0].startswith("DEBUG "), summary[0])
        assert_true("host=a" in summary[0], summary[0])
        assert_true(
            "cpu x1 (latest job j2: counted 8000m + new 2000m > limit 8800m (no fresh load reading: charged by bookings))"
            in summary[0],
            summary[0],
        )
        var each = _with(logged, "a host refused a queued job")
        assert_equal(len(each), 1, String("\n").join(logged))
        assert_true(each[0].startswith("DEBUG "), each[0])
        assert_true('job=j2 host=a reason="cpu" detail=counted 8000m' in each[0], each[0])
        var pass_lines = _with(logged, "queued jobs were refused in this pass")
        assert_equal(len(pass_lines), 1, String("\n").join(logged))
        assert_equal(
            pass_lines[0],
            " INFO " + TARGET + "queued jobs were refused in this pass hosts=1 reasons=cpu x1 refusals=a: cpu x1",
        )
        assert_equal(len(told.pairs()), round)
    assert_true(told.pairs()[0] == Said(host("a"), "cpu"))


# Behaviour: a host whose live bookings fill the memory it offers (3 of 4 GiB booked by a job
# that fit and was placed, a job of 2 GiB queued, its CPU free) is refused the job by the
# walk's ledger before the scheduler sees it, and the pass says so as it says the scheduler's
# refusals: one info line for the host, whose refusals read in full
# `booked-memory x1 (latest job j2: counted 3072MiB + new 2048MiB > limit 4096MiB)`, and the
# metrics told the refusal by host and reason. Catches a host full by memory dropped with
# nothing said, so that every refusal the log shows is a CPU one although memory is what
# filled the host.
def test_a_host_full_by_memory_bookings_is_refused_for_memory_and_says_so() raises:
    var log = PlaceLog.capturing_debug_targets()
    var placer = _placer(4 * GIB, log)
    var tables = Tables()
    var offer = OpenHost()
    offer.capacity = Optional[Capacity](
        Capacity(
            cpu_millis=8_000,
            memory_bytes=4 * GIB,
            disk_bytes=0,
            accelerators=0,
            open_files=Optional[UInt64](),
        )
    )
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), offer^)
    var on = _hosts(open^)
    var told = Told()
    _ = submit_needs(tables, "j1", _need(1_000, 3 * GIB), 600)
    var first = place_jobs_with(placer, tables.jobs, on, NoStarts(), told.copy())
    assert_equal(len(first), 1)
    assert_equal(first[0], JobId.parse("j1"))
    _ = log.taken()
    _ = submit_needs(tables, "j2", _need(1_000, 2 * GIB), 600)
    assert_equal(len(place_jobs_with(placer, tables.jobs, on, NoStarts(), told.copy())), 0)
    var logged = log.taken()
    var summary = _with(logged, "a host refused queued jobs in this pass")
    assert_equal(len(summary), 1, String("\n").join(logged))
    var at_refusals = summary[0].find("refusals=").or_else(-1)
    assert_true(at_refusals >= 0, summary[0])
    assert_equal(
        String(summary[0][byte = at_refusals + 9 :]),
        "booked-memory x1 (latest job j2: counted 3072MiB + new 2048MiB > limit 4096MiB)",
    )
    assert_equal(len(told.pairs()), 1)
    assert_true(told.pairs()[0] == Said(host("a"), "booked-memory"))


# Behaviour: a host refused for two kinds in one pass has one debug line that names both,
# each with its count and its latest figures in its own unit (a cold cap counts cold
# placements), the metrics are told each refusal, and a book with a host in it is not empty.
def test_a_host_refused_for_two_kinds_says_both_on_one_line() raises:
    var log = PlaceLog.capturing_debug_targets()
    var job = JobId.parse("j9")
    var kinds = OrderedMap[RefusalKind, Tally]()
    kinds.insert(
        RefusalKind.BookedMemory,
        Tally(2, job.copy(), _refusal(RefusalKind.BookedMemory, 20 * GIB, 16 * GIB, 32 * GIB)),
    )
    kinds.insert(RefusalKind.ColdCap, Tally(1, job.copy(), _refusal(RefusalKind.ColdCap, 3, 1, 3)))
    var refused = Refused()
    refused.hosts.insert(host("a"), kinds^)
    assert_false(refused.is_empty())
    var told = Told()
    refused.announce(log, told.copy())
    var logged = String("\n").join(log.taken())
    assert_true(
        "booked-memory x2 (latest job j9: counted 20480MiB + new 16384MiB > limit 32768MiB); "
        "cold-cap x1 (latest job j9: counted 3cold + new 1cold > limit 3cold)" in logged,
        logged,
    )
    assert_equal(len(told.pairs()), 3)


# Behaviour: on a host whose fresh readings measure 9000 m while its one job books 4000 m,
# a job of 200 m is refused for CPU, and the host's debug line of the pass carries the figures the
# predicate used: the measurement counted (9000 m) and the measurement itself, where a host
# with no fresh reading says it was charged by its bookings (see
# `test_a_pass_logs_one_line_per_host_and_counts_each_refusal`). Catches a refusal line that
# prints a measurement of 0 m for a host whose load was measured.
def test_a_measured_hosts_refusal_line_carries_the_measurement_it_used() raises:
    var log = PlaceLog.capturing_debug_targets()
    var e = _engine(LoadConfig())
    e.sizes.log = log.copy()
    var tables = Tables()
    assert_true(_walk(e, tables, "j1", _need(4_000, GIB)))
    for seq in range(1, 3):
        var load = NodeLoad.default()
        load.seq = UInt64(seq)
        load.mono_usec = UInt64(seq) * 5_000_000
        load.cpu_usage_usec = UInt64(seq) * 45_000_000
        load.memory_working_set_bytes = GIB
        heard(e, host("a"), Optional[NodeLoad](load^), at(0))
    assert_false(_walk(e, tables, "j2", _need(200, GIB)))
    take_refused(e).announce(log, Told())
    var logged = String("\n").join(log.taken())
    assert_true(
        "refusals=cpu x1 (latest job j2: counted 9000m + new 200m > limit 8800m (measured 9000m))" in logged,
        logged,
    )


# Behaviour: a host whose agent reports a provider down that a queued job names, and that
# could run the job but for it, is refused the job as `provider-down`, and the pass says so
# on the host's debug line as it says the scheduler's refusals, naming the job and the providers
# down there that it names: `provider-down x1 (latest job j1: tierstore down on the host)`,
# and counts it on the pass's info line (`refusals=a: provider-down x1`),
# and tells the metrics the refusal by host and reason. The refusal itself is one debug line,
# as each of the scheduler's is: `job=j1 host=a reason="provider-down" detail=tierstore down on
# the host`. A host that reports the provider down but could not run the job anyway (too small
# for it), and one with every provider serving, are not refused for it. Catches a host kept off
# every job for a provider down with no line that says so (the host stays live and its jobs go
# elsewhere in silence).
def test_a_host_with_a_provider_down_is_refused_for_it_and_says_so() raises:
    var log = PlaceLog.capturing_debug_targets()
    var hosts = List[Candidate]()
    for entry in [("a", 8_000), ("b", 1_000), ("c", 8_000)]:
        var made = candidate(entry[0], List[UInt64]())
        var caps = made.shape.capabilities()
        for provider in ["cache", "tierstore"]:
            _ = caps.insert(mount_provider_key(provider), "true")
        made.shape = Shape.new(Resources.new(UInt64(entry[1]), 16 * GIB, 0, Optional[String]()), caps^)
        hosts.append(made^)
    var e = engine_over(hosts)
    e.sizes.log = log.copy()
    var tables = Tables()
    var job = submit_needs(tables, "j1", _need(2_000, GIB), 600)
    _ = job.spec.constraints.capabilities.insert(mount_provider_key("tierstore"), "true")
    var open = OrderedMap[HostId, OpenHost]()
    for name in ["a", "b", "c"]:
        var offer = OpenHost()
        if name != "c":
            offer.providers_down.append("cache")
            offer.providers_down.append("tierstore")
        open.insert(host(name), offer^)
    var queued = List[JobRecord]()
    queued.append(job^)
    var walked = walk_jobs(e, queued, open, at(0))
    assert_equal(len(walked[0]), 1)
    assert_true(walked[0][0].host == host("c"))
    var told = Told()
    var refused = take_refused(e)
    assert_false(refused.is_empty(), "a book with a provider down is not empty")
    refused.announce(log, told.copy())
    var logged = log.taken()
    var said = _with(logged, "a host refused queued jobs in this pass")
    assert_equal(len(said), 1, String("\n").join(logged))
    assert_true(said[0].startswith("DEBUG "), said[0])
    assert_true("host=a" in said[0], said[0])
    assert_true(
        "refusals=provider-down x1 (latest job j1: tierstore down on the host)" in said[0],
        said[0],
    )
    var each = _with(logged, "a host refused a queued job")
    assert_equal(len(each), 1, String("\n").join(logged))
    assert_equal(
        each[0],
        "DEBUG " + TARGET + 'a host refused a queued job job=j1 host=a reason="provider-down"'
        " detail=tierstore down on the host",
    )
    var pass_lines = _with(logged, "queued jobs were refused in this pass")
    assert_equal(len(pass_lines), 1, String("\n").join(logged))
    assert_equal(
        pass_lines[0],
        " INFO " + TARGET + "queued jobs were refused in this pass hosts=1 reasons=provider-down x1"
        " refusals=a: provider-down x1",
    )
    assert_equal(len(told.pairs()), 1)
    assert_true(told.pairs()[0] == Said(host("a"), "provider-down"))


def main() raises:
    test_a_host_full_of_cpu_books_a_cpu_refusal_with_its_figures()
    test_a_host_full_of_memory_books_a_predicted_memory_refusal()
    test_a_host_over_the_flat_guard_books_a_booked_memory_refusal()
    test_a_pass_logs_one_line_per_host_and_counts_each_refusal()
    test_a_host_full_by_memory_bookings_is_refused_for_memory_and_says_so()
    test_a_host_refused_for_two_kinds_says_both_on_one_line()
    test_a_measured_hosts_refusal_line_carries_the_measurement_it_used()
    test_a_host_with_a_provider_down_is_refused_for_it_and_says_so()
    print("test_refusals: PASS")
