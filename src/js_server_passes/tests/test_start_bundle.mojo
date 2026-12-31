# =============================================================================
# test_start_bundle.mojo: the start of a native job, which runs an image as a
# bundle: its program, arguments and network, and the jobs that are not native.
#
# The port of the tests of crates/js-lease-server/src/job_start_tests.rs
# `a_native_job_without_a_command_runs_the_bundle_named_entrypoint_with_its_args`,
# `the_default_entrypoint_drops_the_registry_path_and_the_tag`,
# `a_native_command_names_an_entrypoint_a_bundle_path_or_an_absolute_program`,
# `a_native_runs_network_follows_the_jobs_network`,
# `a_native_start_leaves_out_a_system_or_architecture_it_cannot_parse`,
# `a_job_that_is_not_native_has_no_run_and_its_command_then_args` and
# `a_native_program_the_wire_refuses_is_unsendable`.
#
# Differences from the Rust tests: a loop over cases is a loop over indices
# with the cases built in the body; a start is compared by its JSON.
# Catches: a native job sent as a container command, or one that loses its
# mounts, its system or its environment; a tag or a registry path leaking into
# the program; a prefix added twice, an absolute path turned into an
# entrypoint, or the command's tail dropped or put after the arguments; a
# network level widened or narrowed; a guessed value sent for an unknown
# spelling; the native form applied to a container job; a program passed to an
# agent unchecked.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import NetworkPolicy
from js_types import Arch, ExecMode, JobNetwork, Os
from js_wire import Layer, NetworkLevel

from js_server_passes.start import Unsendable
from js_server_passes.testing_start import (
    allow_list,
    bundle_digest,
    host_layer,
    layered,
    mounts_text,
    native_records,
    native_start,
    open_ceiling,
    refused_with,
    build_with,
)


def test_a_native_job_without_a_command_runs_the_bundle_named_entrypoint_with_its_args() raises:
    var made = native_records("registry.example/team/kbf-task")
    var job = made[0].copy()
    var allocation = made[1].copy()
    var start = native_start(job, allocation)
    var run = start.run.value().copy()
    assert_equal(run.program, "@bundle/kbf-task")
    assert_equal(len(run.args), 2)
    assert_equal(run.args[0], "--task")
    assert_equal(run.args[1], "build")
    assert_true(len(run.env) == 0 and len(run.inputs) == 0 and len(run.outputs) == 0)
    assert_equal(run.cwd, "")
    assert_true(run.network == NetworkLevel.Off)
    assert_equal(len(start.command), 0)
    assert_true(start.os.value() == Os.Macos)
    assert_true(start.arch.value() == Arch.Arm64)
    assert_true(start.network == JobNetwork.None_)
    assert_equal(len(start.env), len(job.spec.env.keys()))
    assert_equal(start.env.get(String("MODE")).value(), "test")
    assert_equal(
        start.image,
        "registry.example/team/kbf-task@sha256:" + bundle_digest(),
    )
    assert_equal(mounts_text(start.mounts), mounts_text(job.spec.mounts))
    assert_equal(len(start.mounts), 2)


def test_the_default_entrypoint_drops_the_registry_path_and_the_tag() raises:
    var names = List[String]()
    names.append("kbf-task")
    names.append("kbf-task:v1")
    names.append("host:5000/team/kbf-task:v1")
    names.append("host:5000/kbf-task")
    for name in names:
        var made = native_records(name)
        var start = native_start(made[0], made[1])
        assert_equal(start.run.value().program, "@bundle/kbf-task", msg=name)


def test_a_native_command_names_an_entrypoint_a_bundle_path_or_an_absolute_program() raises:
    var firsts = List[String]()
    firsts.append("tool")
    firsts.append("@bundle/other")
    firsts.append("/usr/bin/env")
    var programs = List[String]()
    programs.append("@bundle/tool")
    programs.append("@bundle/other")
    programs.append("/usr/bin/env")
    for i in range(3):
        var made = native_records("reg/kbf-task")
        var job = made[0].copy()
        job.spec.command = List[String]()
        job.spec.command.append(firsts[i])
        job.spec.command.append("sub")
        var start = native_start(job, made[1])
        var run = start.run.value().copy()
        assert_equal(run.program, programs[i], msg=firsts[i])
        assert_equal(len(run.args), 3, msg=firsts[i])
        assert_equal(run.args[0], "sub", msg=firsts[i])
        assert_equal(run.args[1], "--task", msg=firsts[i])
        assert_equal(run.args[2], "build", msg=firsts[i])
        assert_equal(len(start.command), 0, msg=firsts[i])


def test_a_native_runs_network_follows_the_jobs_network() raises:
    for i in range(3):
        var made = native_records("reg/kbf-task")
        var job = made[0].copy()
        var run_level = NetworkLevel.Off
        var start_level = JobNetwork.None_
        if i == 0:
            job.spec.network = NetworkPolicy.Nothing
        elif i == 1:
            job.spec.network = NetworkPolicy.AllowList
            run_level = NetworkLevel.On
            start_level = JobNetwork.AllowList
        else:
            job.spec.network = NetworkPolicy.Open
            run_level = NetworkLevel.Open
            start_level = JobNetwork.Open
        var start = build_with(job, made[1], layered(open_ceiling(), True))
        assert_true(start.run.value().network == run_level)
        assert_true(start.network == start_level)


def test_a_native_start_leaves_out_a_system_or_architecture_it_cannot_parse() raises:
    var made = native_records("reg/kbf-task")
    var job = made[0].copy()
    job.spec.constraints.os = Optional[String]("plan9")
    job.spec.constraints.arch = Optional[String]("aarch64")
    var start = native_start(job, made[1])
    assert_false(Bool(start.os))
    assert_true(start.arch.value() == Arch.Arm64)
    job.spec.constraints.os = None
    job.spec.constraints.arch = Optional[String]("mips")
    var other = native_start(job, made[1])
    assert_false(Bool(other.os))
    assert_false(Bool(other.arch))


def test_a_job_that_is_not_native_has_no_run_and_its_command_then_args() raises:
    for i in range(3):
        var made = native_records("reg/kbf-task")
        var job = made[0].copy()
        job.spec.command = List[String]()
        job.spec.command.append("tool")
        if i == 0:
            job.spec.constraints.exec = Optional[ExecMode](ExecMode.Container)
            job.spec.constraints.os = Optional[String]("macos")
        elif i == 1:
            job.spec.constraints.exec = None
            job.spec.constraints.os = Optional[String]("linux")
        else:
            job.spec.constraints.exec = None
            job.spec.constraints.os = None
        var start = native_start(job, made[1])
        assert_false(Bool(start.run), msg=String(i))
        assert_equal(len(start.command), 3, msg=String(i))
        assert_equal(start.command[0], "tool", msg=String(i))
        assert_equal(start.command[1], "--task", msg=String(i))
        assert_equal(start.command[2], "build", msg=String(i))
    for i in range(2):
        var made = native_records("reg/kbf-task")
        var job = made[0].copy()
        job.spec.image = None
        job.spec.layers = List[Layer]()
        job.spec.layers.append(host_layer("/opt/rootfs"))
        job.spec.command = List[String]()
        job.spec.command.append("/bin/run")
        if i == 0:
            job.spec.constraints.exec = Optional[ExecMode](ExecMode.SandboxExec)
        else:
            job.spec.constraints.exec = None
        var start = native_start(job, made[1])
        assert_false(Bool(start.run), msg=String(i))
        assert_equal(len(start.command), 3, msg=String(i))
        assert_equal(start.command[0], "/bin/run", msg=String(i))
        assert_equal(start.command[1], "--task", msg=String(i))
        assert_equal(start.command[2], "build", msg=String(i))


def test_a_native_program_the_wire_refuses_is_unsendable() raises:
    var made = native_records("reg/kbf-task")
    var job = made[0].copy()
    job.spec.command = List[String]()
    job.spec.command.append("bad name")
    assert_equal(
        refused_with(job, made[1], layered(allow_list(), True)),
        Unsendable.invalid("invalid-program", "run.program"),
    )


def main() raises:
    test_a_native_job_without_a_command_runs_the_bundle_named_entrypoint_with_its_args()
    test_the_default_entrypoint_drops_the_registry_path_and_the_tag()
    test_a_native_command_names_an_entrypoint_a_bundle_path_or_an_absolute_program()
    test_a_native_runs_network_follows_the_jobs_network()
    test_a_native_start_leaves_out_a_system_or_architecture_it_cannot_parse()
    test_a_job_that_is_not_native_has_no_run_and_its_command_then_args()
    test_a_native_program_the_wire_refuses_is_unsendable()
    print("test_start_bundle: PASS")
