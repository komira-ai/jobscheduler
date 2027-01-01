# =============================================================================
# test_runtime.mojo: making, starting, reading and listing the containers of
# the crun runtime, over a node of plain directories and stand-ins for `crun`,
# the hand-over of paths, the supervisor and the clocks.
#
# Ports these tests of crates/js-agent/tests/crun_stand_in/ (runs.rs,
# creates.rs, open.rs):
#   a_run_is_made_started_read_and_removed,
#   a_staged_container_lists_as_never_started_and_starts_once,
#   a_kill_is_flagged_out_of_memory_only_at_the_leases_own_limit,
#   a_container_that_did_not_run_exits_126,
#   a_start_the_runtime_cannot_make_is_refused_and_leaves_nothing,
#   a_run_id_with_a_container_is_refused_until_it_is_removed,
#   a_start_that_cannot_run_crun_is_taken_apart,
#   a_lease_that_fails_to_be_made_is_taken_apart_at_every_step,
#   the_sidecar_is_rewritten_once_in_a_start_in_the_state_running,
#   a_record_that_fails_leaves_the_other_runtimes_lease_intact,
#   a_failed_start_whose_removal_fails_keeps_its_lease_for_a_later_removal and
#   a_runtime_with_leases_beside_the_runs_names_a_lease_directory_for_a_run.
#
# Differences from the Rust tests:
# - The stand-in `crun` script is `FakeCrun`, which records the argument list
#   of each call; the stand-in supervisor is `FakeProcesses`, which gives a
#   handle on this process (a supervisor that is alive), whose run the test ends
#   by writing the exit record itself. No
#   process is started and no privilege is needed.
# - The cgroup mount is a plain directory tree; a `crun delete` of the stand-in
#   removes the plain files of the lease's cgroup, as an emptied cgroup has
#   none.
# - The image is in the store already: the tests that make the Rust image
#   source fetch an image (`no registry in this test`) are the image step's, and
#   a start whose image is missing is refused with `the image is not in the
#   store`.
# - Not ported: the start steps, the files of a run, the CPU ceiling and peak,
#   the log tails and the usage (later steps), the off-worker creates, and the
#   wired start.
# - A test removes its node when it ends; one that fails leaves it.
#
# Catches: a lease made with a memory limit or a CPU ceiling, a chown order
# that hands a directory to the wrong user, a sidecar that is not written
# before the lease and again once it runs, a lease left behind by a start that
# fails at any step, a refused start that leaves a directory or a sidecar, a
# container read as running after its end (or its end read twice differently),
# an OOM kill of the node's memory flagged as the job's, and a run listed with
# labels other than the start's and the agent's.
# =============================================================================

from std.os import listdir, makedirs, mkdir
from std.os.path import exists, isdir
from std.testing import assert_equal, assert_false, assert_true

from js_agent_core.runtime import RunHandle, RunSpec
from js_agent_crun import Booked, Entry, Supervisor
from js_agent_crun.crun_fake import CrunWorld, HOST_ID, Node, TestRuntime, end_run, image_digest
from js_agent_crun.make import parse_u64
from js_supervise import SupervisorId
from libc.path_calls import readlink
from js_wire import Isolation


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


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _failure(mut runtime: TestRuntime, spec: RunSpec) -> String:
    """The text of the refusal of the start of `spec`; empty when it started."""
    try:
        _ = runtime.create_and_start(spec)
    except e:
        return e.message.copy()
    return String()


def _sidecar(node: Node, run_id: String) raises -> String:
    return node.scratch + "/oci-labels/" + node.name(run_id) + ".json"


def _expected(node: Node, run_id: String, running: Bool) raises -> Entry:
    """The sidecar the runtime writes for `node.spec(run_id)`: `starting`
    before the supervisor, `running` after it."""
    var labels = node.spec(run_id).labels.copy()
    _ = labels.insert(String("jobscheduler.dev/agent"), String(HOST_ID))
    _ = labels.insert(String("jobscheduler.dev/created-ms"), String("5000"))
    _ = labels.insert(String("jobscheduler.dev/network"), String("none"))
    var entry = Entry.new(String(HOST_ID), run_id, node.name(run_id), labels)
    entry.allocation = Optional[String]("lease-" + run_id)
    entry.booked = Optional[Booked](
        Booked(1500, 1073741824, Optional[UInt64](2048), List[UInt32](), 0)
    )
    entry.wall_ms = Optional[UInt64](60000)
    entry.lease_dir = Optional[String](node.lease_dir(run_id))
    entry.cgroup = Optional[String](node.cgroup_dir(run_id))
    entry.scratch = Optional[String](node.runs + "/" + run_id)
    entry.exit_record = Optional[String](node.lease_dir(run_id) + "/exit.json")
    entry.image_digest = Optional[String](image_digest())
    if running:
        var id = _own_id()
        return entry.running(5000, Supervisor(id.pid, id.start))
    return entry^


def _no_lease_left(node: Node) raises:
    """Nothing of a lease is in the store, the cgroups or the ledger."""
    var names = listdir(node.scratch)
    assert_equal(len(names), 3, "only the store, the configs and the ledger")
    assert_equal(len(listdir(node.scratch + "/oci-labels")), 0, "no sidecar")
    assert_equal(len(listdir(node.mount + "/actions")), 1, "only helpers")


# Catches: a lease with a memory limit or a CPU ceiling, the directories of a lease handed to the wrong user or in the wrong order, a sidecar other than the one the spec lists, a run whose end is read wrongly or twice differently, and a removal that leaves the lease, its cgroup, its temporary directory or its sidecar.
def test_a_run_is_made_started_read_and_removed() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    var opened = len(world.chowns())
    var cgroup = node.cgroup_dir("r1-exit")
    world.delete_clears(cgroup)
    var id = runtime.create_and_start(node.spec("r1-exit"))
    assert_true(id.id.startswith("js-"))
    assert_true(id.id.endswith("-r1-exit"))
    assert_equal(id.id, node.name("r1-exit"))
    var dir = node.lease_dir("r1-exit")
    var tmp = node.scratch + "/.tmp-" + id.id
    var handed = List[String]()
    for i in range(opened, len(world.chowns())):
        handed.append(world.chowns()[i])
    var expected = List[String]()
    expected.append(dir + " 900:901")
    expected.append(dir + "/root 101000:201000")
    expected.append(dir + "/upper 101000:201000")
    expected.append(dir + "/work 101000:201000")
    expected.append(dir + "/rw 900:901")
    expected.append(dir + "/rw/home 101000:201000")
    expected.append(tmp + " 900:901")
    expected.append(tmp + "/tmp 101000:201000")
    expected.append(tmp + "/var-tmp 101000:201000")
    expected.append(node.runs + "/r1-exit 101000:201000")
    expected.append(cgroup + " 900:901")
    expected.append(cgroup + "/cgroup.procs 900:901")
    expected.append(cgroup + "/cgroup.threads 900:901")
    expected.append(cgroup + "/cgroup.subtree_control 900:901")
    assert_equal(len(handed), len(expected))
    for i in range(len(expected)):
        assert_equal(handed[i], expected[i])
    # The lease's cgroup: the booking and nothing that limits memory or CPU.
    assert_equal(_get(cgroup + "/cpu.weight"), "150")
    assert_equal(_get(cgroup + "/memory.oom.group"), "1")
    assert_equal(_get(cgroup + "/cgroup.subtree_control"), "+cpu +memory +pids")
    assert_equal(len(listdir(cgroup)), 3, "exactly the three files")
    assert_false(exists(cgroup + "/memory.max"))
    assert_false(exists(cgroup + "/memory.high"))
    assert_false(exists(cgroup + "/memory.swap.max"))
    assert_false(exists(cgroup + "/memory.zswap.max"))
    assert_false(exists(cgroup + "/cpu.max"))
    # The bundle runs the init and then the image's program and the run's arguments.
    var config = _get(dir + "/bundle/config.json")
    assert_true('"/dev/js-init"' in config)
    assert_true('"/bin/tool"' in config)
    assert_true('"--go"' in config)
    assert_true('"A=1"' in config)
    assert_true('"TMPDIR=/tmp"' in config)
    assert_true(exists(dir + "/etc/resolv.conf"))
    # The sidecar says it runs, and what the run booked.
    assert_equal(_get(_sidecar(node, "r1-exit")), String(_expected(node, "r1-exit", True)))
    assert_equal(len(runtime.host.processes.starts), 1)
    assert_equal(runtime.host.processes.starts[0], id.id)
    # It runs until its supervisor wrote the record; the end is read once.
    assert_true(runtime.poll(id).is_running())
    end_run(dir, 3)
    var first = runtime.poll(id)
    assert_true(first.is_exited())
    assert_equal(first.exit.code, Int32(3))
    assert_false(first.exit.oom_killed)
    var second = runtime.poll(id)
    assert_true(second.is_exited())
    assert_equal(second.exit.code, Int32(3))
    var found = runtime.list_labelled()
    assert_equal(len(found), 1)
    assert_equal(found[0].id.id, id.id)
    assert_equal(found[0].running_ms, UInt64(0))
    assert_false(found[0].never_started)
    assert_equal(len(found[0].labels), 7)
    assert_equal(found[0].labels.get("jobscheduler.dev/agent").value(), "node-1")
    assert_equal(found[0].labels.get("jobscheduler.dev/created-ms").value(), "5000")
    assert_equal(found[0].labels.get("jobscheduler.dev/network").value(), "none")
    assert_equal(found[0].labels.get("jobscheduler.dev/run-id").value(), "r1-exit")
    runtime.remove(id)
    assert_false(exists(dir))
    assert_false(exists(cgroup))
    assert_false(exists(tmp))
    assert_false(exists(_sidecar(node, "r1-exit")))
    assert_true(runtime.poll(id).is_gone())
    assert_equal(len(runtime.list_labelled()), 0)
    runtime.remove(id)
    assert_equal(
        world.crun_calls()[len(world.crun_calls()) - 1],
        "--root " + dir + "/crun delete --force " + id.id,
    )
    node.finish()


# Catches: a sidecar that is not there before the lease is made, one that is rewritten more than once or not in the state running with its supervisor, and a staged container that is not listed as never started.
def test_a_staged_container_is_recorded_starting_and_rewritten_running_once_started() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    world.delete_clears(node.cgroup_dir("r1"))
    var name = runtime.stage(node.spec("r1"))
    assert_equal(_get(_sidecar(node, "r1")), String(_expected(node, "r1", False)))
    var found = runtime.list_labelled()
    assert_equal(len(found), 1)
    assert_true(found[0].never_started)
    assert_equal(len(runtime.list_labelled()), 1, "listing removes nothing")
    var id = RunHandle(name.copy())
    assert_true(runtime.poll(id).is_running())
    runtime.stop(id, 0)
    assert_equal(len(world.crun_calls()), 0, "a container never started is not signalled")
    runtime.start_staged(id)
    assert_equal(_get(_sidecar(node, "r1")), String(_expected(node, "r1", True)))
    var again = String()
    try:
        runtime.start_staged(id)
    except e:
        again = e.message.copy()
    assert_true("was started" in again)
    var gone = String()
    try:
        runtime.start_staged(RunHandle(String("js-unknown")))
    except e:
        gone = e.message.copy()
    assert_true("is gone" in gone)
    end_run(node.lease_dir("r1"), 0)
    runtime.remove(id)
    node.finish()


# Catches: a kill flagged as the job's out of memory when the node's own memory ran short (or the other way round), and a node kill that is not told to the caller.
def test_a_kill_is_flagged_out_of_memory_only_at_the_leases_own_limit() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    world.delete_clears(node.cgroup_dir("r1-oom"))
    world.delete_clears(node.cgroup_dir("r1-busy"))
    var own = runtime.create_and_start(node.spec("r1-oom"))
    var busy = runtime.create_and_start(node.spec("r1-busy"))
    _put(node.cgroup_dir("r1-oom") + "/memory.events", "low 0\nhigh 0\nmax 1\noom 1\noom_kill 1\n")
    _put(node.cgroup_dir("r1-busy") + "/memory.events", "low 0\nhigh 0\nmax 0\noom 0\noom_kill 1\n")
    end_run(node.lease_dir("r1-oom"), 137)
    end_run(node.lease_dir("r1-busy"), 137)
    var a = runtime.poll(own)
    assert_equal(a.exit.code, Int32(137))
    assert_true(a.exit.oom_killed)
    assert_false(runtime.host_memory_kill(own))
    var b = runtime.poll(busy)
    assert_equal(b.exit.code, Int32(137))
    assert_false(b.exit.oom_killed)
    assert_true(runtime.host_memory_kill(busy))
    runtime.remove(own)
    runtime.remove(busy)
    node.finish()


# Catches: a container that did not run (crun's own error, or the init's report) read as the program's exit status, and a failing program that is read as one that did not run.
def test_a_container_that_did_not_run_exits_126() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    world.delete_clears(node.cgroup_dir("r1-fail"))
    world.delete_clears(node.cgroup_dir("r1-report"))
    world.delete_clears(node.cgroup_dir("r1-plain"))
    var fail = runtime.create_and_start(node.spec("r1-fail"))
    var report = runtime.create_and_start(node.spec("r1-report"))
    var plain = runtime.create_and_start(node.spec("r1-plain"))
    _put(node.lease_dir("r1-fail") + "/crun.log", '{"level":"error","msg":"cgroup: no"}\n')
    _put(node.lease_dir("r1-report") + "/init-report", "no such program\n")
    _put(node.lease_dir("r1-plain") + "/crun.log", '{"level":"warning","msg":"slow"}\n')
    end_run(node.lease_dir("r1-fail"), 1)
    end_run(node.lease_dir("r1-report"), 1)
    end_run(node.lease_dir("r1-plain"), 1)
    assert_equal(runtime.poll(fail).exit.code, Int32(126))
    assert_equal(runtime.poll(report).exit.code, Int32(126))
    assert_equal(runtime.poll(plain).exit.code, Int32(1), "a warning is not an error")
    assert_false(runtime.poll(fail).exit.oom_killed)
    runtime.remove(fail)
    runtime.remove(report)
    runtime.remove(plain)
    node.finish()


# Catches: a start refused after something was made, a refusal that reads differently from the runtime's words, and a refused start that lists a container, leaves a sidecar or a lease directory.
def test_a_start_the_runtime_cannot_make_is_refused_and_leaves_nothing() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    var host = node.spec("r1")
    host.isolation = Isolation.Host
    assert_true("without --allow-host-jobs" in _failure(runtime, host))
    var gpu = node.spec("r2")
    gpu.gpu_indices.append(0)
    assert_true("cannot use a GPU" in _failure(runtime, gpu))
    var loose = node.spec("r3")
    loose.image = String("registry.example/job:1")
    assert_true("not pinned" in _failure(runtime, loose))
    var bad = node.spec("a/b")
    assert_equal(_failure(runtime, bad), 'run id "a/b" cannot name a container')
    assert_equal(len(runtime.list_labelled()), 0)
    _no_lease_left(node)
    # An image that is not in the store, and one that has no config.
    var unknown = node.spec("r4")
    unknown.image = "registry.example/other@sha256:" + String("b") * 64
    assert_true("is not in the store" in _failure(runtime, unknown))
    _no_lease_left(node)
    var hex = String("c") * 64
    makedirs(node.scratch + "/oci-images/" + hex + "/rootfs")
    var no_config = node.spec("r5")
    no_config.image = "registry.example/other@sha256:" + hex
    assert_true("the config kept for the image cannot be read" in _failure(runtime, no_config))
    _no_lease_left(node)
    # A scratch directory the job cannot be given.
    world.refuse_chown_of("/runs/r6")
    world.delete_clears(node.cgroup_dir("r6"))
    assert_true("give the run's scratch directory to the job" in _failure(runtime, node.spec("r6")))
    assert_equal(len(runtime.list_labelled()), 0)
    _no_lease_left(node)
    node.finish()


# Catches: a second container of one run id that is made, and one that stays refused after the first is removed.
def test_a_run_id_with_a_container_is_refused_until_it_is_removed() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    world.delete_clears(node.cgroup_dir("r1"))
    var id = runtime.create_and_start(node.spec("r1"))
    assert_true("exists" in _failure(runtime, node.spec("r1")))
    assert_equal(len(runtime.list_labelled()), 1, "the first is left as it was")
    end_run(node.lease_dir("r1"), 0)
    runtime.remove(id)
    assert_equal(_failure(runtime, node.spec("r1")), "")
    end_run(node.lease_dir("r1"), 0)
    runtime.remove(id)
    node.finish()


# Catches: a supervisor that cannot be started leaving a lease, a cgroup, a sidecar or a listed container behind, and a start error that does not name crun.
def test_a_start_that_cannot_run_crun_is_taken_apart() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    world.delete_clears(node.cgroup_dir("r1"))
    runtime.host.processes.start_fails = "the pipe of the supervisor cannot be made"
    var why = _failure(runtime, node.spec("r1"))
    assert_equal(why, "start crun: the pipe of the supervisor cannot be made")
    assert_equal(len(runtime.list_labelled()), 0)
    assert_false(exists(node.lease_dir("r1")))
    assert_false(exists(node.cgroup_dir("r1")))
    _no_lease_left(node)
    node.finish()


# Catches: a lease that is left behind when its make fails at a step (its cgroup, a directory, the hand-over of the cgroup, the bundle), and a failure that does not name the step.
def test_a_lease_that_fails_to_be_made_is_taken_apart_at_every_step() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    # A cgroup that is there.
    makedirs(node.cgroup_dir("r1"))
    world.delete_clears(node.cgroup_dir("r1"))
    assert_true("make the lease's cgroup" in _failure(runtime, node.spec("r1")))
    _no_lease_left(node)
    # A directory that cannot be given.
    world.refuse_chown_of("refuse")
    assert_true("make a lease directory" in _failure(runtime, node.spec("refuse-2")))
    world.refuse_chown_of("")
    _no_lease_left(node)
    # The cgroup's files that cannot be given to the job user.
    world.delete_clears(node.cgroup_dir("r3"))
    world.refuse_chown_of("cgroup.threads")
    assert_true("give the lease's cgroup to the job user" in _failure(runtime, node.spec("r3")))
    world.refuse_chown_of("")
    _no_lease_left(node)
    # A file where the bundle is to be made.
    world.delete_clears(node.cgroup_dir("r4"))
    world.block_the_bundle()
    assert_true("write the bundle" in _failure(runtime, node.spec("r4")))
    assert_equal(len(runtime.list_labelled()), 0)
    _no_lease_left(node)
    node.finish()


# Catches: a sidecar of another runtime that a failed record removes or rewrites, and a start that goes on to make a lease over it.
def test_a_record_that_fails_leaves_the_other_runtimes_lease_intact() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    _put(_sidecar(node, "r1"), "another runtime's lease")
    var why = _failure(runtime, node.spec("r1"))
    assert_true(why.startswith("record the lease's labels: "))
    assert_equal(_get(_sidecar(node, "r1")), "another runtime's lease")
    assert_false(exists(node.lease_dir("r1")))
    assert_equal(len(runtime.list_labelled()), 0)
    node.finish()


# Catches: a start that fails after the make and leaves no way to remove it again, and a container dropped from the book while its removal failed.
def test_a_failed_start_whose_removal_fails_keeps_its_lease_for_a_later_removal() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    world.delete_clears(node.cgroup_dir("r1"))
    runtime.host.processes.start_fails = "the supervisor did not say it is ready"
    world.fail_delete()
    assert_equal(
        _failure(runtime, node.spec("r1")), "start crun: the supervisor did not say it is ready"
    )
    var found = runtime.list_labelled()
    assert_equal(len(found), 1, "the run stays held")
    assert_true(found[0].never_started)
    assert_true(exists(node.lease_dir("r1")))
    assert_true(exists(_sidecar(node, "r1")))
    world.heal_delete()
    runtime.remove(found[0].id)
    assert_equal(len(runtime.list_labelled()), 0)
    assert_false(exists(node.lease_dir("r1")))
    assert_false(exists(_sidecar(node, "r1")))
    node.finish()


# Catches: a running time that is not the wall clock since the start, and one reported for a container that has not started.
def test_a_running_container_is_listed_with_the_time_it_has_run() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    world.delete_clears(node.cgroup_dir("r1"))
    world.delete_clears(node.cgroup_dir("r2"))
    var id = runtime.create_and_start(node.spec("r1"))
    world.set_wall_ms(7500)
    var staged = runtime.stage(node.spec("r2"))
    var found = runtime.list_labelled()
    assert_equal(len(found), 2)
    assert_equal(found[0].id.id, id.id)
    assert_equal(found[0].running_ms, UInt64(2500))
    assert_equal(found[1].id.id, staged)
    assert_equal(found[1].running_ms, UInt64(0))
    end_run(node.lease_dir("r1"), 0)
    runtime.remove(id)
    runtime.remove(RunHandle(staged.copy()))
    node.finish()


# Catches: leases made where the runs' directories are but not where the lifecycle made them, a lease made over a directory that is not empty, and a lease directory named for a run id that names no lease.
def test_a_runtime_with_leases_beside_the_runs_names_a_lease_directory_for_a_run() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world, True)
    assert_equal(runtime.lease_dir("r1").value(), node.lease_dir("r1", True))
    assert_equal(runtime.tmp_dir("r1").value(), node.leases + "/.tmp-" + node.name("r1"))
    assert_false(Bool(runtime.lease_dir("a/b")))
    var plain = node.runtime(world)
    assert_false(Bool(plain.lease_dir("r1")))
    assert_false(Bool(plain.tmp_dir("r1")))
    makedirs(node.runs + "/r1")
    # The lifecycle has not made the directories: the start is refused.
    assert_true("make a lease directory" in _failure(runtime, node.spec("r1")))
    # The lifecycle made them, and the temporary one holds something.
    mkdir(runtime.lease_dir("r1").value())
    mkdir(runtime.tmp_dir("r1").value())
    _put(runtime.tmp_dir("r1").value() + "/left", "x")
    world.delete_clears(node.cgroup_dir("r1"))
    assert_true("make the job's temporary directory" in _failure(runtime, node.spec("r1")))
    # Nothing made by the lifecycle is left either: the runtime took them down.
    assert_false(exists(node.lease_dir("r1", True)))
    mkdir(runtime.lease_dir("r1").value())
    mkdir(runtime.tmp_dir("r1").value())
    var id = runtime.create_and_start(node.spec("r1"))
    assert_true(isdir(node.lease_dir("r1", True) + "/bundle"))
    end_run(node.lease_dir("r1", True), 0)
    runtime.remove(id)
    assert_false(exists(node.lease_dir("r1", True)))
    node.finish()


# Catches: a runtime that claims GPUs or VMs it cannot run, and a usage or a log tail made up when nothing is read.
def test_what_the_runtime_does_not_offer_is_said_so() raises:
    var node = Node()
    var world = CrunWorld(_own_id())
    var runtime = node.runtime(world)
    assert_false(runtime.supports_gpus())
    var refusal = runtime.check_vm("vm-image").value().copy()
    assert_equal(refusal.code, "vm-unavailable")
    assert_equal(refusal.why, "this agent runs no VMs")
    assert_false(Bool(runtime.usage(RunHandle(String("x")))))
    assert_false(Bool(runtime.log_tail(RunHandle(String("x")))))
    node.finish()


def main() raises:
    test_a_run_is_made_started_read_and_removed()
    test_a_staged_container_is_recorded_starting_and_rewritten_running_once_started()
    test_a_kill_is_flagged_out_of_memory_only_at_the_leases_own_limit()
    test_a_container_that_did_not_run_exits_126()
    test_a_start_the_runtime_cannot_make_is_refused_and_leaves_nothing()
    test_a_run_id_with_a_container_is_refused_until_it_is_removed()
    test_a_start_that_cannot_run_crun_is_taken_apart()
    test_a_lease_that_fails_to_be_made_is_taken_apart_at_every_step()
    test_a_record_that_fails_leaves_the_other_runtimes_lease_intact()
    test_a_failed_start_whose_removal_fails_keeps_its_lease_for_a_later_removal()
    test_a_running_container_is_listed_with_the_time_it_has_run()
    test_a_runtime_with_leases_beside_the_runs_names_a_lease_directory_for_a_run()
    test_what_the_runtime_does_not_offer_is_said_so()
    print("test_runtime: PASS")
