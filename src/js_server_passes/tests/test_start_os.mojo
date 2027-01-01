# =============================================================================
# test_start_os.mojo: how a start follows from the job's operating system: a
# macOS job that names a bundle and no execution mode is native, a mode the job
# names is honoured over its system, and every start, native or container,
# carries the job's system and architecture.
#
# The port of crates/js-lease-server/src/job_start_os_tests.rs: the tests
# `a_macos_job_naming_a_bundle_and_no_exec_mode_starts_natively`,
# `a_job_naming_sandbox_exec_is_native_whatever_its_system`,
# `a_container_start_carries_the_jobs_system_and_architecture` and
# `a_container_start_names_its_platform_only_in_the_spellings_agents_decode`.
#
# Differences from the Rust tests: a start has no `==`, so two starts are
# compared by their JSON; the keys of the wire form are looked up in the
# start's JSON text; the cases of a loop are built in the body of a loop over
# indices.
# Catches: a macOS bundle sent to a Mac as a container command; an older
# client's native job turned into a container start because it names no macOS;
# a container start that drops what an agent of more than one platform would
# choose its runtime from; a constraint's text copied onto the wire.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import Arch, ExecMode, Os

from js_server_passes.testing_start import (
    allow_list,
    build,
    has_key,
    native_records,
    native_start,
    records,
)


def test_a_macos_job_naming_a_bundle_and_no_exec_mode_starts_natively() raises:
    var made = native_records("reg/kbf-task")
    var job = made[0].copy()
    var named = native_start(job, made[1])
    job.spec.constraints.exec = None
    var start = native_start(job, made[1])
    var run = start.run.value().copy()
    assert_equal(run.program, "@bundle/kbf-task")
    assert_equal(len(run.args), 2)
    assert_equal(run.args[0], "--task")
    assert_equal(run.args[1], "build")
    assert_equal(len(start.command), 0)
    assert_true(start.os.value() == Os.Macos)
    assert_true(start.arch.value() == Arch.Arm64)
    assert_equal(start.encode(), named.encode())


def test_a_job_naming_sandbox_exec_is_native_whatever_its_system() raises:
    for which in range(2):
        var made = native_records("reg/kbf-task")
        var job = made[0].copy()
        if which == 0:
            job.spec.constraints.os = None
        else:
            job.spec.constraints.os = Optional[String]("plan9")
        var start = native_start(job, made[1])
        assert_true(Bool(start.run), msg=String(which))
        assert_equal(len(start.command), 0, msg=String(which))
        assert_false(Bool(start.os), msg=String(which))


def test_a_container_start_carries_the_jobs_system_and_architecture() raises:
    for which in range(3):
        var made = records()
        var job = made[0].copy()
        if which == 0:
            job.spec.constraints.os = Optional[String]("linux")
            job.spec.constraints.arch = Optional[String]("x86_64")
        elif which == 1:
            job.spec.constraints.os = Optional[String]("macos")
            job.spec.constraints.arch = Optional[String]("arm64")
            job.spec.constraints.exec = Optional[ExecMode](ExecMode.Container)
        else:
            job.spec.constraints.os = None
            job.spec.constraints.arch = None
        var start = build(job, made[1], allow_list())
        assert_false(Bool(start.run), msg=String(which))
        assert_equal(len(start.command), 2, msg=String(which))
        assert_equal(start.command[0], "run", msg=String(which))
        assert_equal(start.command[1], "--fast", msg=String(which))
        if which == 0:
            assert_true(start.os.value() == Os.Linux)
            assert_true(start.arch.value() == Arch.X86_64)
        elif which == 1:
            assert_true(start.os.value() == Os.Macos)
            assert_true(start.arch.value() == Arch.Arm64)
        else:
            assert_false(Bool(start.os))
            assert_false(Bool(start.arch))


def test_a_container_start_names_its_platform_only_in_the_spellings_agents_decode() raises:
    var made = records()
    var job = made[0].copy()
    job.spec.constraints.os = Optional[String]("linux")
    job.spec.constraints.arch = Optional[String]("x86_64")
    var start = build(job, made[1], allow_list())
    assert_true(start.encode().find('"os":"linux"').or_else(-1) >= 0)
    assert_true(start.encode().find('"arch":"x86_64"').or_else(-1) >= 0)

    job.spec.constraints.os = Optional[String]("Linux")
    job.spec.constraints.arch = Optional[String]("amd64")
    var unknown = build(job, made[1], allow_list())
    assert_false(Bool(unknown.os), msg="Linux amd64")
    assert_false(Bool(unknown.arch), msg="Linux amd64")
    assert_false(has_key(unknown, "arch"), msg="Linux amd64")

    job.spec.constraints.os = Optional[String]("linux")
    job.spec.constraints.arch = Optional[String]("aarch64")
    var alias = build(job, made[1], allow_list())
    assert_true(alias.os.value() == Os.Linux, msg="linux aarch64")
    assert_true(alias.arch.value() == Arch.Arm64, msg="linux aarch64")
    assert_true(alias.encode().find('"arch":"arm64"').or_else(-1) >= 0, msg="linux aarch64")


def main() raises:
    test_a_macos_job_naming_a_bundle_and_no_exec_mode_starts_natively()
    test_a_job_naming_sandbox_exec_is_native_whatever_its_system()
    test_a_container_start_carries_the_jobs_system_and_architecture()
    test_a_container_start_names_its_platform_only_in_the_spellings_agents_decode()
    print("test_start_os: PASS")
