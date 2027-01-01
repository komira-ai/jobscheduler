# =============================================================================
# test_jobs_whole_inputs.mojo: the pass for a whole-host job that carries its inputs (layers and mounts, a benchmark's tree and its results): held to the hosts that report what it needs, marked through a stream of small jobs, and committed alone on its host.
#
# Covers js_placer/placer_passes.mojo, js_placer/engine_walk.mojo and js_placer/whole_jobs.mojo; the port of crates/js-sched-placer/src/jobs_whole_inputs_tests.rs.
#
# Differences from Rust:
#
#   - The edits of a job spec are an `Int` selecting the input (0 a layer, 1 a host mount, 2 a provider mount) applied by `_edit`, with the capabilities a host reports for it in `_reports`.
#   - `pass_on` offers the hosts named by filtering `Rig.open()`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, ClientName, EndReason, JobEnd, JobId, JobRecord, JobSpec, JobState, Needs, NewJob, Output
from js_placer.pass_sinks import JobHosts
from js_placer.placer_passes import place_jobs_with
from js_placer.room import OpenHost
from js_placer.testing import host, spec_of
from js_placer.testing_engine import hosts, settings, whole
from js_placer.testing_jobs import Recorder, Rig, caps, read_job, reports
from js_sched.ordered import OrderedMap
from js_types import ExecMode, HostId, Resources
from js_whole import WholeNodeConfig
from js_wire import HostPort, JobMount, Layer, MountMode, MountSource, PortProtocol, Propagation


def _mount_of(var source: MountSource) -> JobMount:
    # A mount at `/data` of `source`, read-only.
    return JobMount(
        source=source^,
        target="/data",
        mode=MountMode.ReadOnly,
        sub_path=Optional[String](),
        no_exec=False,
        propagation=Propagation.Private,
    )


def _needs_flag(mut spec: JobSpec, key: String):
    _ = spec.constraints.capabilities.insert(key, "true")


def _provider_tree(mut spec: JobSpec):
    spec.mounts = List[JobMount]()
    spec.mounts.append(_mount_of(MountSource.from_provider("tierstore", "tree")))
    _needs_flag(spec, "layered-rootfs")
    _needs_flag(spec, "mount-provider.tierstore")


def _edit(index: Int, mut spec: JobSpec):
    # The inputs a whole-host job may carry, each with what a submit records for it.
    if index == 0:
        spec.layers = List[Layer]()
        spec.layers.append(Layer.from_host_path("/srv/layer"))
        spec.constraints.exec = Optional[ExecMode](ExecMode.Container)
        _needs_flag(spec, "layered-rootfs")
    elif index == 1:
        spec.mounts = List[JobMount]()
        spec.mounts.append(_mount_of(MountSource.from_host_path("/srv/data")))
        _needs_flag(spec, "layered-rootfs")
    else:
        _provider_tree(spec)


def _reports(index: Int) -> List[Tuple[String, String]]:
    # The capabilities of a host that can run the input `index`.
    if index == 0:
        return caps("layered-rootfs", "true", "exec", "container")
    if index == 1:
        return caps("layered-rootfs", "true")
    return caps("layered-rootfs", "true", "mount-provider.tierstore", "true")


def _name(index: Int) -> String:
    if index == 0:
        return "a layer"
    if index == 1:
        return "a host mount"
    return "a provider mount"


def _whole_with(rig: Rig, id: String, index: Int) raises -> JobRecord:
    # Records the queued whole-host job `id`, of ten minutes, with the input `index` (`-1` for none).
    var spec = spec_of(Needs.whole_host(), 600)
    if index >= 0:
        _edit(index, spec)
    var new = NewJob(
        id=Optional[JobId](JobId.parse(id)),
        spec=spec^,
        priority=0,
        client=Optional[ClientName](),
    )
    return rig.tables.jobs.insert_queued(new).record.copy()


def _one(id: JobId) -> List[JobId]:
    var out = List[JobId]()
    out.append(id.copy())
    return out^


def _is(placed: List[JobId], id: JobId) -> Bool:
    return len(placed) == 1 and placed[0] == id


def test_a_whole_host_job_with_inputs_is_committed_only_on_a_host_that_reports_them() raises:
    for index in range(3):
        var rig = Rig.reporting(reports(caps(), _reports(index)))
        var w = _whole_with(rig, "w", index)
        rig.at(1_000)
        var recorder = Recorder()
        assert_true(_is(rig.go(recorder), w.id))
        assert_true(read_job(rig, w.id).host.value() == host("b"))
        var allocation = rig.tables.jobs.get_allocation(w.id).value().copy()
        assert_true(allocation.booked == Booked.whole_host())
        var started = recorder.started()
        assert_equal(len(started), 1)
        assert_true(started[0][0] == w.id and started[0][1] == host("b"))

        var short = caps("layered-rootfs", "true") if index == 2 else caps()
        var rig2 = Rig.reporting(reports(caps(), short))
        var w2 = _whole_with(rig2, "w", index)
        rig2.at(1_000)
        var recorder2 = Recorder()
        assert_equal(len(rig2.go(recorder2)), 0)
        assert_true(read_job(rig2, w2.id).state == JobState.Queued)
        assert_false(Bool(rig2.tables.jobs.get_mark(w2.id)))
        assert_equal(len(recorder2.started()), 0)


def test_a_whole_host_job_with_a_host_port_stays_queued() raises:
    var layered = caps("layered-rootfs", "true")
    var rig = Rig.reporting(reports(layered, layered))
    var spec = spec_of(Needs.whole_host(), 600)
    spec.host_ports = List[HostPort]()
    spec.host_ports.append(HostPort(8080, Optional[UInt16](), PortProtocol.Tcp))
    _needs_flag(spec, "layered-rootfs")
    var new = NewJob(
        id=Optional[JobId](JobId.parse("w")),
        spec=spec^,
        priority=0,
        client=Optional[ClientName](),
    )
    var w = rig.tables.jobs.insert_queued(new).record.copy()
    rig.at(1_000)
    var recorder = Recorder()
    assert_equal(len(rig.go(recorder)), 0)
    assert_true(read_job(rig, w.id).state == JobState.Queued)
    assert_false(Bool(rig.tables.jobs.get_mark(w.id)))
    assert_equal(len(recorder.started()), 0)

    var rig2 = Rig.quiet()
    var w2 = whole(rig2.tables, "w")
    rig2.at(1_000)
    assert_true(_is(rig2.go(Recorder()), w2.id))
    assert_true(read_job(rig2, w2.id).host.value() == host("a"))


def _pass_on(mut rig: Rig, names: List[String]) raises -> List[JobId]:
    # A pass of `rig` with the pool's settings, both hosts having said hello and been heard from, offering the hosts `names`: the jobs it placed.
    rig.beat()
    var open = OrderedMap[HostId, OpenHost]()
    var offered = rig.open()
    for name in names:
        open.insert(host(name), offered.get(host(name)).value().copy())
    var both = List[String]()
    both.append("a")
    both.append("b")
    var on = JobHosts(open^, hosts(both), List[HostId](), Optional[WholeNodeConfig](settings()))
    var recorder = Recorder()
    return place_jobs_with(rig.placer, rig.tables.jobs, on, recorder.copy(), recorder.copy())


def _small(rig: Rig, id: String, wall_secs: UInt64) raises -> JobId:
    # Records the queued share job `id` of one core and 1 GiB that may run `wall_secs`.
    var resources = Resources.new(1000, UInt64(1) << 30, 0, Optional[String]())
    var spec = spec_of(Needs.shape(resources^), wall_secs)
    return rig.tables.submit_with(id, spec^).id.copy()


def _finish(rig: Rig, id: JobId) raises:
    # Starts the placed job `id` and ends it with an exit, freeing its allocation.
    _ = rig.tables.jobs.transition(id, JobState.Placed, JobState.Starting)
    _ = rig.tables.jobs.transition(id, JobState.Starting, JobState.Running)
    _ = rig.tables.jobs.end_and_free(id, JobEnd.exited(0, Output()), EndReason.Exited)


def _names(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def test_a_whole_host_job_with_its_tree_is_marked_and_started_through_a_stream_of_small_jobs() raises:
    var rig = Rig.backfilling()
    var busy_a = _small(rig, "busy-a", 600)
    assert_true(_is(_pass_on(rig, _names("a")), busy_a))
    var busy_b = _small(rig, "busy-b", 120)
    assert_true(_is(_pass_on(rig, _names("b")), busy_b))
    rig.at(1_000)
    var w = _whole_with(rig, "w", 2)
    assert_equal(len(_pass_on(rig, _names("a", "b"))), 0)
    var mark = rig.tables.jobs.get_mark(w.id).value().copy()
    assert_true(mark.host == host("a"))

    var on_a = List[JobId]()
    on_a.append(busy_a.copy())
    for round in range(5):
        rig.at(2_000 + UInt64(round) * 10_000)
        var long = _small(rig, "long-" + String(round), 3_600)
        var short = _small(rig, "short-" + String(round), 60)
        _ = _pass_on(rig, _names("a", "b"))
        assert_true(read_job(rig, long).host.value() == host("b"))
        assert_true(read_job(rig, w.id).state == JobState.Queued)
        var short_host = read_job(rig, short).host.copy()
        if short_host and short_host.value() == host("a"):
            on_a.append(short.copy())
    rig.at(60_000)
    var backfill = _small(rig, "backfill", 60)
    var outlives = _small(rig, "outlives", 3_600)
    assert_true(_is(_pass_on(rig, _names("a")), backfill))
    assert_true(read_job(rig, backfill).host.value() == host("a"))
    assert_true(read_job(rig, outlives).state == JobState.Queued)
    on_a.append(backfill.copy())

    rig.at(600_000)
    for id in on_a:
        _finish(rig, id)
    var late = _small(rig, "late", 3_600)
    var placed = _pass_on(rig, _names("a", "b"))
    var found = False
    for id in placed:
        if id == w.id:
            found = True
    assert_true(found)
    assert_true(read_job(rig, w.id).host.value() == host("a"))
    var allocation = rig.tables.jobs.get_allocation(w.id).value().copy()
    assert_true(allocation.booked == Booked.whole_host())
    assert_false(Bool(rig.tables.jobs.get_mark(w.id)))
    assert_true(read_job(rig, outlives).host.value() == host("b"))
    assert_true(read_job(rig, late).host.value() == host("b"))


def main() raises:
    test_a_whole_host_job_with_inputs_is_committed_only_on_a_host_that_reports_them()
    test_a_whole_host_job_with_a_host_port_stays_queued()
    test_a_whole_host_job_with_its_tree_is_marked_and_started_through_a_stream_of_small_jobs()
