# =============================================================================
# test_jobs_ports.mojo: the host ports and the network level of the queued jobs
# a pass places: a port is booked with the allocation and held by one job per
# host until it is freed, a host whose advertised ceiling is below what a job
# asks is not capable of it, and a job that asks for neither is placed as
# before. Every clock is manual; nothing sleeps.
#
# The port of the ten tests of crates/js-lease-server/src/sched/
# jobs_ports_tests.rs that were not ported: two_jobs_asking_for_the_same_host_
# port_land_on_different_hosts, the_second_job_waits_when_only_one_host_has_the_
# port_free, a_job_with_no_ports_is_unaffected, a_freed_allocation_releases_its_
# ports, a_cancelled_before_start_job_releases_its_ports,
# ports_commit_with_the_placement, a_host_isolation_job_books_its_ports_like_any_
# other, booked_ports_survive_a_restart, a_whole_host_job_conflicts_with_every_
# port_holder and a_ceiling_change_is_seen_on_the_next_report. The three tests of
# the host's ceiling (a_host_whose_ceiling_lacks_the_port_is_not_capable,
# a_host_that_advertised_no_ports_is_not_capable_of_a_job_with_ports and
# a_host_whose_network_ceiling_is_below_the_job_level_is_not_capable) are in
# js_sched/tests/test_admission_ever.mojo.
#
# Differences from the Rust tests: `PortsAtStart` reads the allocation through a
# second job store over the same store; the whole-host request of
# a_whole_host_job_conflicts_with_every_port_holder is made to the engine held
# through `placer.engine()`; the server of a_ceiling_change_is_seen_on_the_next_
# report is `testing_place.served()`; a `Duration` is a number of milliseconds
# or nanoseconds.
#
# Catches: a pass that offers a host a port a placement of the same pass just
# booked there; a port that is never held, and one held past the free; a port
# let go at the job's end instead of the allocation's free; a port kept by an
# allocation freed without a confirmation of a stop; ports booked in a second
# commit, and a failed commit that keeps its ports; a host job that skips the
# port checks; ports kept only in the memory of the engine that placed the job;
# a change that lets a port job and a whole-host booking share a host; a ceiling
# read once and kept.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs import Booked, DeclaredPort, JobId, JobRecord, JobSpec, JobState, NetworkPolicy, RandomIds
from js_placer.engine import Placed
from js_placer.engine_hosts import place_one, release
from js_placer.map import worker
from js_placer.pass_sinks import JobStarts, NoStarts
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs, waiting
from js_placer.room import OpenHost
from js_placer.walker import JOB_TERM, job_request
from js_sched import Prediction
from js_sched.ceiling import BeyondCeiling, within_ceiling
from js_sched.ordered import OrderedMap
from js_sched.scheduler.handoff import forget_queued
from js_sched.scheduler.recover import Recovered, recover
from js_sched.scheduler.view import next_operation
from js_types import HostId, JobNetwork, ProviderId, Resources
from js_types.sched import WorkerId
from js_wire import NetworkCeiling, PortRange

from js_server_passes.alloc import Freed, answer_retired, free_allocation
from js_server_passes.place import place_jobs as server_place_jobs
from js_server_passes.testing import Tables as Rigged
from js_server_passes.testing import placed, spec, tables
from js_server_passes.testing_engine import GIB
from js_server_passes.testing_place import (
    NoMetrics,
    booked,
    clock,
    finish,
    host,
    on_the_machine,
    open,
    pass_of,
    placer_on,
    queue,
    queue_spec,
    run_to_exit,
    served,
    sized,
    state,
)
from js_server_passes.testing_rig import Tables, Under
from js_server_passes.testing_engine import config_of, hello_of, pool, rig_of


def _one(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _two(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _is(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _port(port: UInt16) -> List[UInt16]:
    var out = List[UInt16]()
    out.append(port)
    return out^


def _ceiling(level: JobNetwork, ports: List[UInt16]) raises -> NetworkCeiling:
    """The ceiling of a host that gives `level` and forwards each of `ports`."""
    var ranges = List[PortRange]()
    for port in ports:
        ranges.append(PortRange.new(port, port).value())
    return NetworkCeiling(level, ranges^)


def _open_with(names: List[String], ceiling: NetworkCeiling) raises -> OrderedMap[HostId, OpenHost]:
    """The hosts `names`, each advertising `ceiling`."""
    var out = OrderedMap[HostId, OpenHost]()
    for name in names:
        var offer = OpenHost()
        offer.ceiling = NetworkCeiling(ceiling.level, ceiling.ports.copy())
        out.insert(host(name), offer^)
    return out^


def _forwarding(names: List[String], port: UInt16) raises -> OrderedMap[HostId, OpenHost]:
    """The hosts `names`, each at the level allow-list and forwarding the host
    port `port`."""
    return _open_with(names, _ceiling(JobNetwork.AllowList, _port(port)))


def _pass_with(
    placer: SchedPlacer[ManualClock], mut jobs: Rigged, open: OrderedMap[HostId, OpenHost]
) raises -> List[String]:
    """One pass of `placer` over `jobs` on `open`: the jobs it placed."""
    var placed_now = place_jobs(placer, jobs.jobs, open.copy(), NoStarts(), NoMetrics())
    var out = List[String]()
    for id in placed_now:
        out.append(String(id))
    return out^


def _ported(ports: List[UInt16]) raises -> JobSpec:
    """A job of one core and 2 GiB at the level allow-list declaring each of the
    host `ports`."""
    var job = sized(2)
    job.network = NetworkPolicy.AllowList
    var declared = List[DeclaredPort]()
    for port in ports:
        declared.append(DeclaredPort(host=port, container=80))
    job.ports = declared^
    return job^


def _on(jobs: Rigged, id: String) raises -> String:
    """The host the allocation of the job `id` is on."""
    return String(jobs.jobs.get_allocation(JobId.parse(id)).value().host.as_str())


def _ports_of(jobs: Rigged, id: String) raises -> List[UInt16]:
    """The host ports the allocation of the job `id` holds."""
    return jobs.jobs.get_allocation(JobId.parse(id)).value().host_ports.copy()


def _is_ports(got: List[UInt16], want: List[UInt16]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def test_two_jobs_asking_for_the_same_host_port_land_on_different_hosts() raises:
    var placer = placer_on(clock(), _two("host-a", "host-b"))
    var t = tables()
    _ = placed(t.jobs, "job-load", "host-b", sized(4), booked(4))
    var hosts = _forwarding(_two("host-a", "host-b"), 8080)
    _ = queue_spec(t.jobs, "job-a", _ported(_port(8080)), 0)
    _ = queue_spec(t.jobs, "job-b", _ported(_port(8080)), 0)
    _is(_pass_with(placer, t, hosts), _two("job-a", "job-b"))
    assert_true(_on(t, "job-a") != _on(t, "job-b"))
    _is_ports(_ports_of(t, "job-a"), _port(8080))
    _is_ports(_ports_of(t, "job-b"), _port(8080))


def test_the_second_job_waits_when_only_one_host_has_the_port_free() raises:
    var placer = placer_on(clock(), _one("host-a"))
    var t = tables()
    var hosts = _forwarding(_one("host-a"), 8080)
    var a = queue_spec(t.jobs, "job-a", _ported(_port(8080)), 0)
    _ = queue_spec(t.jobs, "job-b", _ported(_port(8080)), 0)
    _is(_pass_with(placer, t, hosts), _one("job-a"))
    assert_true(state(t.jobs, "job-b") == JobState.Queued)
    assert_equal(waiting(placer), 0)
    finish(t.jobs, a)
    _is(_pass_with(placer, t, hosts), _one("job-b"))
    assert_equal(_on(t, "job-b"), "host-a")


def _portless_placements(ceiling: NetworkCeiling) raises -> List[Tuple[String, String]]:
    """Placements of a batch of jobs that ask for no network and no port, in
    queue order, over two hosts each advertising `ceiling`, as the job and the
    host."""
    var placer = placer_on(clock(), _two("host-a", "host-b"))
    var t = tables()
    var sizes = List[UInt64]()
    sizes.append(4)
    sizes.append(2)
    sizes.append(8)
    sizes.append(1)
    sizes.append(3)
    sizes.append(6)
    sizes.append(5)
    for n in range(len(sizes)):
        _ = queue(t.jobs, "job-" + String(n), sizes[n], 0)
    var hosts = _open_with(_two("host-a", "host-b"), ceiling)
    var out = List[Tuple[String, String]]()
    for job in _pass_with(placer, t, hosts):
        out.append((job.copy(), _on(t, job)))
    return out^


def test_a_job_with_no_ports_is_unaffected() raises:
    var none = _portless_placements(NetworkCeiling())
    var wide = NetworkCeiling(JobNetwork.Open, List[PortRange]())
    wide.ports.append(PortRange.new(1, 65535).value())
    var with_wide = _portless_placements(wide)
    assert_equal(len(none), len(with_wide))
    for i in range(len(none)):
        assert_equal(none[i][0], with_wide[i][0])
        assert_equal(none[i][1], with_wide[i][1])
    assert_true(len(none) > 0)


def test_a_freed_allocation_releases_its_ports() raises:
    var placer = placer_on(clock(), _one("host-a"))
    var t = tables()
    var hosts = _forwarding(_one("host-a"), 8080)
    var a = queue_spec(t.jobs, "job-a", _ported(_port(8080)), 0)
    _is(_pass_with(placer, t, hosts), _one("job-a"))
    run_to_exit(t.jobs, a)
    _ = queue_spec(t.jobs, "job-b", _ported(_port(8080)), 0)
    _is(_pass_with(placer, t, hosts), List[String]())
    _ = free_allocation(t.jobs, a, Freed.HostConfirmed)
    _is(_pass_with(placer, t, hosts), _one("job-b"))


def test_a_cancelled_before_start_job_releases_its_ports() raises:
    var placer = placer_on(clock(), _one("host-a"))
    var t = tables()
    var hosts = _forwarding(_one("host-a"), 8080)
    var a = queue_spec(t.jobs, "job-a", _ported(_port(8080)), 0)
    _is(_pass_with(placer, t, hosts), _one("job-a"))
    _ = queue_spec(t.jobs, "job-b", _ported(_port(8080)), 0)
    _is(_pass_with(placer, t, hosts), List[String]())
    _ = t.jobs.request_cancel(a)
    answer_retired(t.jobs, host("host-a"), a)
    _is(_pass_with(placer, t, hosts), _one("job-b"))


struct _PortsAtStart(JobStarts, Copyable, Movable):
    """A `JobStarts` that records the host ports the job's allocation row holds
    when its start is handed on."""

    var jobs: ArcPointer[Tables]
    var seen: ArcPointer[List[List[UInt16]]]

    def __init__(out self, store: ArcPointer[Under]) raises:
        self.jobs = ArcPointer[Tables](Tables.new(store.copy(), RandomIds()))
        self.seen = ArcPointer[List[List[UInt16]]](List[List[UInt16]]())

    def placed(self, job: JobId, host: HostId):
        try:
            var allocation = self.jobs[].get_allocation(job).value().copy()
            self.seen[].append(allocation.host_ports.copy())
        except:
            pass

    def tainted(self, host: HostId, job: JobId):
        pass


def test_ports_commit_with_the_placement() raises:
    var placer = placer_on(clock(), _one("host-a"))
    var t = tables()
    var hosts = _forwarding(_one("host-a"), 8080)
    var starts = _PortsAtStart(t.store)
    var a = queue_spec(t.jobs, "job-a", _ported(_port(8080)), 0)
    _ = place_jobs(placer, t.jobs, hosts.copy(), starts.copy(), NoMetrics())
    assert_equal(len(starts.seen[]), 1)
    _is_ports(starts.seen[][0], _port(8080))
    finish(t.jobs, a)

    _ = queue_spec(t.jobs, "job-b", _ported(_port(8080)), 0)
    t.store[].fail_next()
    var refused = place_jobs(placer, t.jobs, hosts.copy(), starts.copy(), NoMetrics())
    assert_equal(len(refused), 0)
    var b = JobId.parse("job-b")
    assert_false(Bool(t.jobs.get_allocation(b)))
    assert_true(state(t.jobs, "job-b") == JobState.Queued)
    _ = queue_spec(t.jobs, "job-c", _ported(_port(8080)), 5)
    _is(_pass_with(placer, t, hosts), _one("job-c"))
    assert_equal(len(starts.seen[]), 1)


def test_a_host_isolation_job_books_its_ports_like_any_other() raises:
    var placer = placer_on(clock(), _one("host-a"))
    var t = tables()
    var hosts = _forwarding(_one("host-a"), 8080)
    for i in range(len(hosts)):
        hosts.value_mut(i).host_jobs = True
    var starts = _PortsAtStart(t.store)
    var host_job = _ported(_port(8080))
    host_job.constraints = on_the_machine(1).constraints.copy()
    _ = queue_spec(t.jobs, "job-a", host_job^, 0)
    _ = place_jobs(placer, t.jobs, hosts.copy(), starts.copy(), NoMetrics())
    assert_equal(len(starts.seen[]), 1)
    _is_ports(starts.seen[][0], _port(8080))
    _ = queue_spec(t.jobs, "job-b", _ported(_port(8080)), 0)
    _is(_pass_with(placer, t, hosts), List[String]())


def test_booked_ports_survive_a_restart() raises:
    var time = clock()
    var t = tables()
    var first = placer_on(time, _two("host-a", "host-b"))
    var both = _forwarding(_two("host-a", "host-b"), 8080)
    _ = queue_spec(t.jobs, "job-a", _ported(_port(8080)), 0)
    _is(_pass_with(first, t, both), _one("job-a"))
    var held_on = _on(t, "job-a")

    var second = placer_on(time, _two("host-a", "host-b"))
    _ = queue_spec(t.jobs, "job-b", _ported(_port(8080)), 0)
    var only = _forwarding(_one(held_on), 8080)
    _is(_pass_with(second, t, only), List[String]())
    assert_true(state(t.jobs, "job-b") == JobState.Queued)
    _is(_pass_with(second, t, both), _one("job-b"))
    assert_true(_on(t, "job-b") != held_on)


def _whole_host_granted(placer: SchedPlacer[ManualClock], template: JobRecord, host_name: String) raises -> Bool:
    """Whether the engine of `placer` grants a request that books the whole of
    `host_name`, as a lease of a whole-host class does, now; the grant is let go
    again at once. `template` is the record of a job the request is named
    after."""
    var record = template.copy()
    record.id = JobId.parse("job-whole")
    var resources = Resources.new(1000, GIB, 0, Optional[String]())
    var request = job_request(record, resources)
    request.whole_worker = True
    var now = placer.now()
    var charge = Prediction(cpu_millis=1000, memory_bytes=GIB, cold=False, life_minutes=1)
    var only = List[WorkerId]()
    only.append(worker(host(host_name)))
    var `guard` = placer.engine()
    var operation = next_operation(`guard`.cell[].engine.sched)
    recover(`guard`.cell[].engine.sched, JOB_TERM, operation, operation.value, List[Recovered]())
    var granted = place_one(`guard`.cell[].engine, operation, request^, 60 * 1_000_000_000, charge, only^, now)
    var ok = Bool(granted)
    if granted:
        release(`guard`.cell[].engine, Placed(granted.value().lease, operation))
    _ = forget_queued(`guard`.cell[].engine.sched, operation)
    `guard`.release()
    return ok


def test_a_whole_host_job_conflicts_with_every_port_holder() raises:
    var hosts = _forwarding(_one("host-a"), 8080)
    var placer = placer_on(clock(), _one("host-a"))
    var t = tables()
    _ = placed(t.jobs, "job-w", "host-a", spec(None), Booked.whole_host())
    _ = queue_spec(t.jobs, "job-p", _ported(_port(8080)), 0)
    _is(_pass_with(placer, t, hosts), List[String]())
    assert_true(state(t.jobs, "job-p") == JobState.Queued)

    var again = placer_on(clock(), _one("host-a"))
    var u = tables()
    var a = queue_spec(u.jobs, "job-a", _ported(_port(8080)), 0)
    _is(_pass_with(again, u, hosts), _one("job-a"))
    var record = u.jobs.get_job(a).value().copy()
    assert_false(_whole_host_granted(again, record, "host-a"))
    finish(u.jobs, a)
    _is(_pass_with(again, u, hosts), List[String]())
    assert_true(_whole_host_granted(again, record, "host-a"))


def test_a_ceiling_change_is_seen_on_the_next_report() raises:
    var extra = List[String]()
    extra.append("--placement")
    extra.append("js-sched")
    var r = rig_of(config_of(pool(1, 8000, ""), extra), Optional[List[ProviderId]]())
    var first = _ceiling(JobNetwork.AllowList, _port(8080))
    var hello = hello_of("h1", 16_000, 32 * GIB)
    first.insert_into(hello.capabilities)
    r.hello(hello^)
    var a = queue_spec(r.jobs[], "job-a", _ported(_port(8080)), 0)
    _ = server_place_jobs(r.agents)
    assert_true(state(r.jobs[], "job-a") == JobState.Placed)
    finish(r.jobs[], a)

    r.advance(3_600_000)
    var again = hello_of("h1", 16_000, 32 * GIB)
    _ceiling(JobNetwork.AllowList, _port(9000)).insert_into(again.capabilities)
    r.hello(again^)
    _ = queue_spec(r.jobs[], "job-b", _ported(_port(8080)), 0)
    _ = queue_spec(r.jobs[], "job-c", _ported(_port(9000)), 0)
    _ = server_place_jobs(r.agents)
    assert_true(state(r.jobs[], "job-b") == JobState.Queued)
    assert_true(state(r.jobs[], "job-c") == JobState.Placed)


def main() raises:
    test_two_jobs_asking_for_the_same_host_port_land_on_different_hosts()
    test_the_second_job_waits_when_only_one_host_has_the_port_free()
    test_a_job_with_no_ports_is_unaffected()
    test_a_freed_allocation_releases_its_ports()
    test_a_cancelled_before_start_job_releases_its_ports()
    test_ports_commit_with_the_placement()
    test_a_host_isolation_job_books_its_ports_like_any_other()
    test_booked_ports_survive_a_restart()
    test_a_whole_host_job_conflicts_with_every_port_holder()
    test_a_ceiling_change_is_seen_on_the_next_report()
