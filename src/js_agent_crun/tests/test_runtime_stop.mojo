# =============================================================================
# test_runtime_stop.mojo: stopping and removing the containers of the crun
# runtime, over a node of plain directories and stand-ins for `crun`, the
# supervisor and the clocks.
#
# Ports these tests of crates/js-agent/tests/crun_stand_in/ (stop.rs, runs.rs):
#   stop_signals_term_and_a_job_that_ends_is_not_killed,
#   stop_kills_the_cgroup_of_a_job_that_ignores_term,
#   stop_of_a_container_that_is_gone_or_ended_is_not_an_error,
#   a_stop_that_cannot_end_the_job_is_an_error,
#   remove_of_a_running_container_ends_it_and_removes_it and
#   remove_of_a_container_that_is_gone_is_not_an_error.
#
# Differences from the Rust tests:
# - The stand-in `crun` records the argument list of each call; the end of a
#   job is written as its exit record by the stand-in, at the `crun kill` or at
#   the first pause after the cgroup's kill file is written, and the pauses are
#   those of a sleeper that moves a manual clock, never real ones.
# - The cgroup is a plain directory: its kill is the file `cgroup.kill`
#   holding `1`.
# - Not ported: the stop by the lifecycle's deadline and the stop of a VM
#   (not in this runtime).
#
# Catches: a stop that skips the TERM or goes straight to the cgroup kill, a
# cgroup kill of a job that already ended, a job that ignores TERM left running,
# a stop of what is not running that fails or signals, a kill that is not
# waited for, and a removal of a running container that leaves it or its
# supervisor.
# =============================================================================

from std.os import makedirs
from std.os.path import exists
from std.testing import assert_equal, assert_false, assert_true

from js_agent_core.runtime import RunHandle
from js_agent_crun.crun_fake import CrunWorld, Node, TestRuntime, end_run
from js_agent_crun.make import parse_u64
from js_supervise import SupervisorId
from libc.path_calls import readlink


def _own_id() raises -> SupervisorId:
    """The identity of this test process: a supervisor that is alive (the
    process table is the one thing the tests of the runtime read as it is)."""
    var pid = parse_u64(readlink("/proc/self"))
    if not pid:
        raise Error("this process has no pid")
    var found = SupervisorId.of(UInt32(pid.value()))
    if not found:
        raise Error("this process has no entry in the process table")
    return found.value()


def _get(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _started(node: Node, world: CrunWorld, mut runtime: TestRuntime, run_id: String) raises -> RunHandle:
    world.delete_clears(node.cgroup_dir(run_id))
    return runtime.create_and_start(node.spec(run_id))


def _refusal(mut runtime: TestRuntime, id: RunHandle, grace_ms: UInt64) -> String:
    """The text of the failure of the stop of `id`; empty when it did not fail."""
    try:
        runtime.stop(id, grace_ms)
    except e:
        return e.message.copy()
    return String()


def _kills(world: CrunWorld) -> Int:
    var n = 0
    for call in world.crun_calls():
        if " kill " in call:
            n += 1
    return n


# Catches: a stop that does not signal TERM with crun's own `kill`, a cgroup kill
# of a job that ended on the TERM, and a wait that sleeps when the job has ended.
def test_stop_signals_term_and_a_job_that_ends_is_not_killed() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    var id = _started(node, world, runtime, "r1")
    var dir = node.lease_dir("r1")
    world.kill_ends(dir, 143)
    assert_equal(_refusal(runtime, id, 5000), "")
    assert_equal(
        world.crun_calls()[0],
        "--root " + dir + "/crun --log " + dir + "/crun.log --log-format json kill " + id.id + " 15",
    )
    assert_equal(len(world.crun_calls()), 1)
    assert_false(exists(node.cgroup_dir("r1") + "/cgroup.kill"))
    assert_equal(len(world.sleeps()), 0)
    var status = runtime.poll(id)
    assert_true(status.is_exited())
    assert_equal(status.exit.code, Int32(143))
    runtime.remove(id)
    node.finish()


# Catches: a job that ignores TERM left running, a cgroup kill that is written
# before the grace is over, and a grace that is not waited for in looks of 50 ms.
def test_stop_kills_the_cgroup_of_a_job_that_ignores_term() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    var id = _started(node, world, runtime, "r1")
    var dir = node.lease_dir("r1")
    world.sleep_ends(dir, node.cgroup_dir("r1"))
    assert_equal(_refusal(runtime, id, 200), "")
    assert_equal(_kills(world), 1)
    assert_equal(_get(node.cgroup_dir("r1") + "/cgroup.kill"), "1")
    var sleeps = world.sleeps()
    assert_equal(len(sleeps), 5, "four looks of the grace and the look after the kill")
    for s in sleeps:
        assert_equal(s, Int64(50))
    var status = runtime.poll(id)
    assert_true(status.is_exited())
    assert_equal(status.exit.code, Int32(137))
    runtime.remove(id)
    node.finish()


# Catches: a `crun kill` that fails ending the stop (the cgroup kill is what is
# for), and a stop that ends at once without the cgroup kill.
def test_a_failed_crun_kill_is_followed_by_the_cgroup_kill() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    var id = _started(node, world, runtime, "r1")
    world.fail_kill()
    world.sleep_ends(node.lease_dir("r1"), node.cgroup_dir("r1"))
    assert_equal(_refusal(runtime, id, 0), "")
    assert_equal(_get(node.cgroup_dir("r1") + "/cgroup.kill"), "1")
    runtime.remove(id)
    node.finish()


# Catches: an error for a container that is gone, that never started or that
# has ended, and a signal sent to one.
def test_stop_of_a_container_that_is_gone_or_ended_is_not_an_error() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    assert_equal(_refusal(runtime, RunHandle(String("js-unknown")), 1000), "")
    world.delete_clears(node.cgroup_dir("r2"))
    var staged = RunHandle(runtime.stage(node.spec("r2")))
    assert_equal(_refusal(runtime, staged, 1000), "")
    var id = _started(node, world, runtime, "r1")
    end_run(node.lease_dir("r1"), 0)
    assert_equal(_refusal(runtime, id, 1000), "")
    assert_equal(len(world.crun_calls()), 0)
    assert_equal(len(world.sleeps()), 0)
    runtime.remove(id)
    runtime.remove(staged)
    node.finish()


# Catches: a job that survives its cgroup kill reported stopped, and a cgroup
# that cannot be killed reported as anything but the kill's own failure.
def test_a_stop_that_cannot_end_the_job_is_an_error() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var settings = node.settings()
    settings.kill_wait_ms = 100
    var runtime = node.open_on(settings^, world)
    var id = _started(node, world, runtime, "r1")
    assert_equal(_refusal(runtime, id, 0), id.id + " still runs after its kill")
    assert_equal(len(world.sleeps()), 2, "two looks of 50 ms after the kill")
    # A cgroup whose kill file cannot be written: a directory is in its place.
    var other = _started(node, world, runtime, "r2")
    makedirs(node.cgroup_dir("r2") + "/cgroup.kill")
    assert_true(_refusal(runtime, other, 0).startswith("kill the lease's cgroup: "))
    node.finish()


# Catches: a removal of a running container that leaves its supervisor, its
# lease, its cgroup or its sidecar, and one that is not told the supervisor
# that does not end (which is an error that keeps the container held).
def test_remove_of_a_running_container_ends_it_and_removes_it() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    var id = _started(node, world, runtime, "r1")
    var dir = node.lease_dir("r1")
    world.sleep_ends(dir, node.cgroup_dir("r1"))
    runtime.remove(id)
    assert_equal(len(runtime.host.processes.ended), 0, "it ended by the cgroup's kill")
    assert_false(exists(dir))
    assert_false(exists(node.cgroup_dir("r1")))
    assert_true(runtime.poll(id).is_gone())
    # A supervisor that does not end by the kill is ended by force, and one
    # that is still there after that is an error that keeps the run held.
    var stuck = _started(node, world, runtime, "r2")
    var why = String()
    try:
        runtime.remove(stuck)
    except e:
        why = e.message.copy()
    assert_true(why.startswith("end the supervisor: process "))
    assert_true(why.endswith(" is still there"))
    assert_equal(len(runtime.host.processes.ended), 1)
    assert_true(exists(node.lease_dir("r2")))
    assert_equal(len(runtime.list_labelled()), 1, "the run stays held")
    end_run(node.lease_dir("r2"), 0)
    runtime.remove(stuck)
    assert_false(exists(node.lease_dir("r2")))
    node.finish()


# Catches: a removal of a container the book does not hold that fails, a
# removal of the leftovers of another agent's lease, and a removal that leaves
# the sidecar of a lease the book has lost.
def test_remove_of_a_container_that_is_gone_is_not_an_error() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    runtime.remove(RunHandle(String("js-never")))
    assert_equal(len(world.crun_calls()), 0)
    # A sidecar of another agent is not this runtime's to remove.
    var name = node.name("r9")
    with open(node.scratch + "/oci-labels/" + name + ".json", "w") as f:
        f.write("not json")
    var why = String()
    try:
        runtime.remove(RunHandle(name.copy()))
    except e:
        why = e.message.copy()
    assert_true(why.startswith("remove the leftovers of " + name + ": its sidecar is not well formed: "))
    node.finish()


def main() raises:
    test_stop_signals_term_and_a_job_that_ends_is_not_killed()
    test_stop_kills_the_cgroup_of_a_job_that_ignores_term()
    test_a_failed_crun_kill_is_followed_by_the_cgroup_kill()
    test_stop_of_a_container_that_is_gone_or_ended_is_not_an_error()
    test_a_stop_that_cannot_end_the_job_is_an_error()
    test_remove_of_a_running_container_ends_it_and_removes_it()
    test_remove_of_a_container_that_is_gone_is_not_an_error()
    print("test_runtime_stop: PASS")
