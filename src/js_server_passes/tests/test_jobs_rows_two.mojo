# =============================================================================
# test_jobs_rows_two.mojo: two servers over one set of job tables, placing on
# the `node/<host>` rows (design `multi-instance.md`, G5 and G7): a host that
# said hello to one server is placed on by the other; a host job, a port, a
# scale-down mark and the pool's cap are decided in the placing transaction on
# the rows the store holds, whichever server wrote them. Each server has its
# own registry, placer and store handle; the hosts say hello through the route,
# so their rows are written as in production. Every clock is manual; nothing
# sleeps, and an interleaving is made by a hook of a store handle.
#
# The port of the six tests of crates/js-lease-server/src/sched/
# jobs_rows_two_tests.rs: a_pass_places_jobs_on_hosts_that_said_hello_to_
# another_server, a_contained_job_is_not_placed_beside_a_host_job_another_
# server_placed_in_between, the_placing_transaction_refuses_a_host_a_host_job_
# tainted_in_between, a_port_a_live_allocation_holds_refuses_a_second_job_from_
# either_server, a_scale_down_mark_one_server_set_stops_the_other_placing_on_
# the_host and two_servers_admit_one_host_into_a_pool_one_below_its_cap.
#
# Differences from the Rust tests:
# - The tables are the in-memory store of the rig, which both servers open
#   (`testing_pair`), not a Postgres database.
# - Server A's pass of a host job, which the Rust hook plays just before
#   server B's placing transaction, is the hook's two commits on the store:
#   the host job queued at priority 10 and placed on `host-a`, which writes the
#   taint row in the placing transaction. A hook is a store step in Mojo, so
#   it does not run A's engine; B's assertions read the store only.
# - two_servers_admit_one_host_into_a_pool_one_below_its_cap is the race made
#   in both orders without threads: A's hello of `host-4` first and then B's of
#   `host-5` (B is refused `pool-full`, before anything of its hello is
#   written), and, in a database of its own, the row of `host-4` written by a
#   hook just before B's row write (B is refused `503 state-write-failed` at
#   the write, and `pool-full` at its next hello). Rust takes whichever the
#   threads reach, and asserts one of the two refusals.
#
# Catches: a server that offers its placement pass only the hosts whose hellos
# it took itself; a pass that trusts the hosts it read at the start of the pass,
# which books a job beside a host job that taints the host; a placing
# transaction that checks the host's `taint/` row only for host jobs, or not at
# all; a placement that checks ports against its own picture of the
# allocations; a server that knows only the marks of its own registry; a cap
# counted over each server's own hosts, which admits both and so a fifth host,
# and a loser of the race that is admitted on retry.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    Booked,
    Capacity,
    DeclaredPort,
    JobId,
    JobSpec,
    JobState,
    JobStoreError,
    NetworkPolicy,
    NewJob,
    NodeHello,
    Placement,
    ScaleMark,
)
from js_jobs._ordered import OrderedMap as LabelMap
from js_jobs_suite.hooks import Hook
from js_types import HostState, Shape, Timestamp
from js_wire import Phase

from js_server_passes.place import PlacerSeen, place_jobs
from js_server_passes.testing_engine import T0
from js_server_passes.testing_pair import Said, Server, first_server, placement_of, say_hello, server_beside
from js_server_passes.testing_place import host, on_the_machine, queue, queue_spec, shape, sized, state


def _none() -> List[Tuple[String, String]]:
    return List[Tuple[String, String]]()


def _is(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _one_core() -> Booked:
    """The one-core booking a direct placement uses."""
    return Booked.shape(1000, UInt64(1) << 30, 0, 0, 0)


def _capacity() -> Capacity:
    """What a host of the rigs can hold, as the placing transaction is held to
    it."""
    return Capacity(
        cpu_millis=8800, memory_bytes=UInt64(16) << 30, disk_bytes=0, accelerators=1, open_files=Optional[UInt64]()
    )


def _place_directly(server: Server, id: String, host_name: String) raises -> Optional[JobStoreError]:
    """Places the queued job `id` on `host_name` straight through the store
    handle of `server`, the way a pass does, in the placing transaction: the
    refusal, if there was one."""
    var job = JobId.parse(id)
    var on = host(host_name)
    try:
        _ = server.rig.jobs[].place_claimed(job, on, _one_core(), Placement(), Optional[Capacity](_capacity()))
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _ported(port: UInt16) raises -> JobSpec:
    """A job of one core and 1 GiB at the level allow-list declaring the host
    port `port`."""
    var job = sized(1)
    job.network = NetworkPolicy.AllowList
    var declared = List[DeclaredPort]()
    declared.append(DeclaredPort(host=port, container=80))
    job.ports = declared^
    return job^


def _welcomed(mut server: Server, name: String) raises:
    var said = say_hello(server, name, _none())
    assert_true(said.is_welcome(), name + " is refused " + said.code())


def test_a_pass_places_jobs_on_hosts_that_said_hello_to_another_server() raises:
    var a = first_server()
    var b = server_beside(a)
    _welcomed(a, "host-a")
    _welcomed(a, "host-b")
    assert_equal(len(b.rig.agents.server.registry.hosts()), 0, "B took no hello")
    # Each job takes more than half a host's memory, so the two do not fit one host.
    _ = queue(b.rig.jobs[], "job-1", 10, 0)
    _ = queue(b.rig.jobs[], "job-2", 10, 0)
    var taints = place_jobs(b.rig.agents)
    assert_equal(len(taints), 0)
    var one = placement_of(b, "job-1")
    var two = placement_of(b, "job-2")
    assert_true(one[0] == JobState.Placed)
    assert_true(two[0] == JobState.Placed)
    var hosts = List[String]()
    hosts.append(one[1].value())
    hosts.append(two[1].value())
    if hosts[0] > hosts[1]:
        hosts.swap_elements(0, 1)
    _is(hosts, ["host-a", "host-b"])


def _host_job_before_b_commits(mut b: Server) raises:
    """Sets the hook that plays server A's pass of a host job on `host-a` just
    before server B's placing transaction: it queues the host job `job-host` at
    a higher priority than any job B read and places it on `host-a`."""
    var job = NewJob(
        id=Optional[JobId](JobId.parse("job-host")), spec=on_the_machine(1), priority=10, client=None
    )
    var hook = Hook.insert_queued(job^, True).then(
        Hook.place_claimed(JobId.parse("job-host"), host("host-a"), _one_core())
    )
    b.rig.store[].before_next(hook^)


def test_a_contained_job_is_not_placed_beside_a_host_job_another_server_placed_in_between() raises:
    var a = first_server()
    var b = server_beside(a)
    _welcomed(a, "host-a")
    _ = queue(b.rig.jobs[], "job-contained", 1, 0)
    _host_job_before_b_commits(b)
    _ = place_jobs(b.rig.agents)
    var host_job = placement_of(b, "job-host")
    assert_true(host_job[0] == JobState.Placed, "A's pass ran before B's commit")
    assert_equal(host_job[1].value(), "host-a")
    var contained = placement_of(b, "job-contained")
    assert_true(contained[0] == JobState.Queued)
    assert_false(Bool(contained[1]))
    var taints = b.rig.jobs[].host_taints()
    assert_equal(String(taints.get(host("host-a")).value().job), "job-host")


def test_the_placing_transaction_refuses_a_host_a_host_job_tainted_in_between() raises:
    var a = first_server()
    var b = server_beside(a)
    _welcomed(a, "host-a")
    _ = queue(b.rig.jobs[], "job-contained", 1, 0)
    _host_job_before_b_commits(b)
    var refused = _place_directly(b, "job-contained", "host-a")
    assert_true(placement_of(b, "job-host")[0] == JobState.Placed, "the hook ran")
    assert_true(Bool(refused) and refused.value().is_host_tainted(), "the placing transaction refuses")
    var contained = placement_of(b, "job-contained")
    assert_true(contained[0] == JobState.Queued)
    assert_false(Bool(contained[1]))


def _second_job_wanting_the_port_is_refused(mut first: Server, mut second: Server) raises:
    """Places a job declaring the host port 8080 through `first` on `host-a`,
    which said hello to `first`; then queues a second job declaring it through
    `second` and asserts that `second`'s pass leaves it queued and that its
    placing transaction answers `PortTaken` with the port."""
    var ceiling = List[Tuple[String, String]]()
    ceiling.append(("egress", "allow-list"))
    ceiling.append(("egress-ports", "8080"))
    var said = say_hello(first, "host-a", ceiling)
    assert_true(said.is_welcome(), said.code())
    _ = queue_spec(first.rig.jobs[], "job-p1", _ported(8080), 0)
    assert_equal(len(place_jobs(first.rig.agents)), 0)
    assert_true(placement_of(first, "job-p1")[0] == JobState.Placed)
    _ = queue_spec(second.rig.jobs[], "job-p2", _ported(8080), 0)
    _ = place_jobs(second.rig.agents)
    var waiting = placement_of(second, "job-p2")
    assert_true(waiting[0] == JobState.Queued)
    assert_false(Bool(waiting[1]))
    var refused = _place_directly(second, "job-p2", "host-a")
    assert_true(Bool(refused) and refused.value().is_port_taken(), "the placing transaction refuses")
    assert_equal(refused.value().port, 8080)


def test_a_port_a_live_allocation_holds_refuses_a_second_job_from_either_server() raises:
    var a = first_server()
    var b = server_beside(a)
    _second_job_wanting_the_port_is_refused(a, b)
    var c = first_server()
    var d = server_beside(c)
    _second_job_wanting_the_port_is_refused(d, c)


def test_a_scale_down_mark_one_server_set_stops_the_other_placing_on_the_host() raises:
    var a = first_server()
    var b = server_beside(a)
    _welcomed(a, "host-a")
    assert_true(a.rig.jobs[].mark_host(host("host-a"), ScaleMark.Draining, None), "the mark is put")
    _ = queue(b.rig.jobs[], "job-m", 1, 0)
    var now = Timestamp.from_millis(T0)
    var offered = b.rig.agents.offerer.offered(b.rig.jobs[], PlacerSeen(b.rig.agents.placer), now, None)
    assert_false(offered.open.contains(host("host-a")), "marked hosts are not offered")
    _ = place_jobs(b.rig.agents)
    var waiting = placement_of(b, "job-m")
    assert_true(waiting[0] == JobState.Queued)
    assert_false(Bool(waiting[1]))
    var refused = _place_directly(b, "job-m", "host-a")
    assert_true(Bool(refused) and refused.value().is_host_marked(), "the placing transaction refuses")

    var read = a.rig.jobs[].read_host_mark(host("host-a")).value().copy()
    assert_true(a.rig.jobs[].unmark_host(host("host-a"), read.version), "the mark is lifted")
    _ = place_jobs(b.rig.agents)
    var placed = placement_of(b, "job-m")
    assert_true(placed[0] == JobState.Placed)
    assert_equal(placed[1].value(), "host-a")


def _live_hosts(server: Server) -> List[String]:
    var live = List[String]()
    for view in server.rig.agents.server.registry.hosts():
        if view.state == HostState.Live:
            live.append(String(view.id.as_str()))
    return live^


def _is_live(server: Server, name: String) -> Bool:
    for live in _live_hosts(server):
        if live == name:
            return True
    return False


def _row_of_another_server() raises -> NodeHello:
    """The hello row server A writes for a host: in `burst`, serving, of the
    usual shape."""
    return NodeHello(
        session=None,
        pool=String("burst"),
        claim=Optional[Shape](shape()),
        shape=Optional[Shape](shape()),
        labels=LabelMap[String, String](),
        phase=Phase.Serving,
        agent_process=None,
        agent_version=None,
        swap_bytes=None,
        agent_start_secs=None,
        silence_limit_ms=None,
    )


def test_two_servers_admit_one_host_into_a_pool_one_below_its_cap() raises:
    # A admits `host-4` and then B is refused `host-5`: the pool's cap is
    # counted over every server's rows.
    var a = first_server()
    var b = server_beside(a)
    for name in ["host-1", "host-2", "host-3"]:
        _welcomed(a, String(name))
    _welcomed(a, "host-4")
    var late = say_hello(b, "host-5", _none())
    assert_false(late.is_welcome())
    assert_equal(late.code(), "pool-full")
    assert_equal(len(a.rig.jobs[].nodes().rows), 4)
    assert_false(_is_live(b, "host-5"), "B holds no live host of that name")

    # A's row of `host-4` lands between B's room check and B's row write: B is
    # refused at the write, and then at its next hello.
    var c = first_server()
    var d = server_beside(c)
    for name in ["host-1", "host-2", "host-3"]:
        _welcomed(c, String(name))
    var grace = d.rig.agents.server.registry.pool_grace("burst").value()
    d.rig.store[].before_next(Hook.hello_node_in_pool(host("host-4"), _row_of_another_server(), 4, grace))
    var lost = say_hello(d, "host-5", _none())
    assert_false(lost.is_welcome())
    assert_equal(lost.refused.value().status, 503)
    assert_equal(lost.code(), "state-write-failed")
    assert_equal(len(c.rig.jobs[].nodes().rows), 4)
    var again = say_hello(d, "host-5", _none())
    assert_false(again.is_welcome())
    assert_equal(again.code(), "pool-full", "the loser's next hello")
    assert_equal(len(c.rig.jobs[].nodes().rows), 4)
    assert_false(_is_live(d, "host-5"), "an abandoned session is no live host")


def main() raises:
    test_a_pass_places_jobs_on_hosts_that_said_hello_to_another_server()
    test_a_contained_job_is_not_placed_beside_a_host_job_another_server_placed_in_between()
    test_the_placing_transaction_refuses_a_host_a_host_job_tainted_in_between()
    test_a_port_a_live_allocation_holds_refuses_a_second_job_from_either_server()
    test_a_scale_down_mark_one_server_set_stops_the_other_placing_on_the_host()
    test_two_servers_admit_one_host_into_a_pool_one_below_its_cap()
    print("test_jobs_rows_two: ok")
