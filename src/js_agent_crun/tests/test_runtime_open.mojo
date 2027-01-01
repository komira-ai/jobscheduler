# =============================================================================
# test_runtime_open.mojo: the start-up pass a runtime makes when it opens, over
# a node of plain directories that an earlier process of the agent left, and
# the stand-ins of `crun_fake`: the runs that still stand are held and seen
# through `poll`, `list_labelled` and `remove`, and the leases that do not are
# removed.
#
# Ports these tests of crates/js-agent/tests/crun_stand_in/ (adopt.rs,
# sweep.rs):
#   a_restart_adopts_a_live_job_and_lists_it,
#   a_job_that_exited_while_no_agent_ran_is_reported_with_its_code_and_tail (the
#   code),
#   a_restart_sweeps_the_leases_of_a_dead_process and
#   a_lease_whose_sidecar_a_host_stop_left_torn_is_removed_with_its_pin (without
#   the pin).
#
# Differences from the Rust tests: the supervisors are `FakeProcesses` (the
# test says which are alive), `crun` is the recording `FakeCrun`, the cgroups
# are plain directories, and the job's log and the image pins are other steps.
#
# Catches: see the line before each test.
# =============================================================================

from std.os import makedirs
from std.os.path import exists
from std.testing import assert_equal, assert_false, assert_true

from js_agent_core.runtime import RunHandle
from js_agent_crun import Booked, Entry, Supervisor
from js_agent_crun.crun_fake import CrunWorld, HOST_ID, Node, end_run, image_digest
from js_agent_crun.fake import FakeProcesses
from js_agent_crun.labels import (
    LABEL_CPU_MILLIS,
    LABEL_DISK_BYTES,
    LABEL_GPUS,
    LABEL_LEASE,
    LABEL_MEMORY_BYTES,
    LABEL_RUN,
    LABEL_SLOT,
    LABEL_WALL_MS,
)
from js_agent_crun.ledger import Ledger
from js_agent_crun.make import parse_u64
from js_supervise import SupervisorId
from js_types import TextMap
from libc.path_calls import readlink


def _own_id() raises -> SupervisorId:
    """The identity of this test process: a supervisor that is alive (the
    process table is the one thing these tests read as it is)."""
    var pid = parse_u64(readlink("/proc/self"))
    if not pid:
        raise Error("this process has no pid")
    var found = SupervisorId.of(UInt32(pid.value()))
    if not found:
        raise Error("this process has no entry in the process table")
    return found.value()


def _sidecar(node: Node, run_id: String) raises -> String:
    return node.scratch + "/oci-labels/" + node.name(run_id) + ".json"


def _starting(node: Node, run_id: String) raises -> Entry:
    """The sidecar of `run_id` before its supervisor started: the booking, the
    labels that agree with it, and the paths its lease has here."""
    var labels = TextMap()
    _ = labels.insert(String(LABEL_RUN), run_id.copy())
    _ = labels.insert(String(LABEL_LEASE), "lease-" + run_id)
    _ = labels.insert(String(LABEL_WALL_MS), String("60000"))
    _ = labels.insert(String(LABEL_CPU_MILLIS), String("1500"))
    _ = labels.insert(String(LABEL_MEMORY_BYTES), String("1073741824"))
    _ = labels.insert(String(LABEL_DISK_BYTES), String("2048"))
    _ = labels.insert(String(LABEL_GPUS), String(""))
    _ = labels.insert(String(LABEL_SLOT), String("0"))
    var entry = Entry.new(String(HOST_ID), run_id, node.name(run_id), labels)
    entry.allocation = Optional[String]("lease-" + run_id)
    entry.booked = Optional[Booked](Booked(1500, 1073741824, Optional[UInt64](2048), List[UInt32](), 0))
    entry.wall_ms = Optional[UInt64](60000)
    entry.lease_dir = Optional[String](node.lease_dir(run_id))
    entry.cgroup = Optional[String](node.cgroup_dir(run_id))
    entry.scratch = Optional[String](node.runs + "/" + run_id)
    entry.exit_record = Optional[String](node.lease_dir(run_id) + "/exit.json")
    entry.image_digest = Optional[String](image_digest())
    return entry^


def _stand(node: Node, entry: Entry) raises:
    """Makes the directories of the lease `entry` names."""
    makedirs(entry.lease_dir.value(), exist_ok=True)
    makedirs(entry.cgroup.value(), exist_ok=True)
    makedirs(entry.scratch.value(), exist_ok=True)


def _running(node: Node, run_id: String, id: SupervisorId) raises -> Entry:
    """The sidecar of `run_id` as a supervisor `id` started it, its lease made
    and its sidecar in the ledger."""
    var entry = _starting(node, run_id).running(5000, Supervisor(id.pid, id.start))
    _stand(node, entry)
    Ledger.open(node.scratch, String(HOST_ID)).record(entry)
    return entry^


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


# Catches: a runtime that opens without looking at what an earlier process left: a run whose supervisor wrote its exit
# record while no agent ran is held and reported with its code; a lease that never started, a lease whose sidecar a stop
# left torn and a lease no sidecar records are removed with their cgroups, directories and sidecars; what is removed is
# said in the report of the pass, and the run that stands is listed and removed like one this process made.
def test_opening_holds_a_run_that_ended_and_removes_the_leases_that_never_ran() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var ended = _running(node, "r1", SupervisorId(7, 99))
    end_run(ended.lease_dir.value(), 3)
    var never = _starting(node, "r2")
    _stand(node, never)
    Ledger.open(node.scratch, String(HOST_ID)).record(never)
    var torn = _starting(node, "t1")
    _stand(node, torn)
    var bytes = torn.to_json()
    var text = String(unsafe_from_utf8=Span(bytes))
    _put(_sidecar(node, "t1"), String(text[byte=0 : text.byte_length() // 2]))
    makedirs(node.lease_dir("u1"))

    var runtime = node.runtime(world)
    var report = runtime.swept()
    assert_equal(len(report.adopted), 1)
    assert_equal(report.adopted[0], "r1")
    var removed = List[String]()
    for i in range(len(report.removed)):
        removed.append(report.removed[i].run_id.copy())
    assert_equal(len(removed), 3)
    assert_true("r2" in removed and "t1" in removed and "u1" in removed, String(len(removed)))
    assert_equal(len(report.failed), 0)
    assert_equal(runtime.held(), 1)
    var gone: List[String] = ["r2", "t1", "u1"]
    for i in range(len(gone)):
        assert_false(exists(node.lease_dir(gone[i])), gone[i])
        assert_false(exists(node.cgroup_dir(gone[i])), gone[i])
    assert_false(exists(_sidecar(node, "r2")))
    assert_false(exists(_sidecar(node, "t1")))
    assert_true(exists(_sidecar(node, "r1")))
    assert_true(exists(ended.lease_dir.value()))

    var id = RunHandle(node.name("r1"))
    var status = runtime.poll(id)
    assert_true(status.is_exited())
    assert_equal(status.exit.code, Int32(3))
    var found = runtime.list_labelled()
    assert_equal(len(found), 1)
    assert_equal(found[0].id.id, node.name("r1"))
    assert_false(found[0].never_started)
    assert_equal(found[0].labels.get(String(LABEL_RUN)).value(), "r1")
    world.delete_clears(node.cgroup_dir("r1"))
    runtime.remove(id)
    assert_true(runtime.poll(id).is_gone())
    assert_false(exists(node.lease_dir("r1")))
    assert_false(exists(node.cgroup_dir("r1")))
    assert_false(exists(_sidecar(node, "r1")))
    node.finish()


# Catches: a run whose supervisor still lives, and whose record is not written, that the opening does not hold as running
# (or holds as ended): it is polled as running until its supervisor writes the record and then as exited with its code,
# and a supervisor that is not alive and left no record is not held.
def test_opening_holds_a_run_whose_supervisor_still_lives() raises:
    var node = Node()
    var own = _own_id()
    var world = CrunWorld(own)
    var live = _running(node, "r1", own)
    var dead = _running(node, "r2", SupervisorId(7, 99))
    var processes = FakeProcesses()
    processes.supervisor = own
    processes.live.append(own)
    var runtime = node.open_with(node.settings(), world, processes^)
    assert_equal(len(runtime.swept().adopted), 1)
    assert_equal(runtime.swept().adopted[0], "r1")
    assert_equal(len(runtime.swept().removed), 1)
    assert_equal(runtime.swept().removed[0].run_id, "r2")
    assert_equal(runtime.held(), 1)
    assert_false(exists(dead.lease_dir.value()))
    var id = RunHandle(node.name("r1"))
    assert_true(runtime.poll(id).is_running())
    end_run(live.lease_dir.value(), 5)
    var status = runtime.poll(id)
    assert_true(status.is_exited())
    assert_equal(status.exit.code, Int32(5))
    node.finish()


def main() raises:
    test_opening_holds_a_run_that_ended_and_removes_the_leases_that_never_ran()
    test_opening_holds_a_run_whose_supervisor_still_lives()
    print("test_runtime_open: PASS")
