# =============================================================================
# test_contract.mojo: the capability reports of the host contract
# (js_agent_host.contract): what the hello says of how the agent runs jobs.
#
# Ported from the unit tests of crates/js-agent/src/contract/container.rs
# (`the_hello_reports_start_fence_only_when_enforced`,
# `a_native_agents_job_half_reports_per_job_start_fence_held_beat_and_layered_rootfs`,
# `a_native_hello_reports_local_mounts_and_unix_sockets_when_it_runs_them`,
# `the_agent_reports_log_upload_on_the_crun_and_native_runtimes_only`,
# `egress_ports_is_advertised_only_when_forwarding_is_possible`,
# `egress_target_is_reported_under_a_wired_ceiling_only`,
# `host_jobs_is_reported_only_with_the_flag`,
# `fuse_keys_are_reported_only_where_the_flag_and_the_probe_agree`,
# `the_fuse_device_key_is_reported_only_where_the_flag_and_the_probe_agree` and
# `mount_providers_are_reported_only_where_layered_rootfs_is`) and of the cases
# of crates/js-agent/tests/agent/jobs/contract.rs that test the report
# functions alone (`a_container_agent_reports_its_runtime_and_mode`,
# `the_toolkit_is_reported_from_its_hook` and the absolute-path check of
# `the_toolkit_hook_flag_is_checked_at_start`).
#
# Differences from the Rust tests: the egress ceiling is built from its level
# and its ports, not from the egress flags (the egress configuration is not in
# this package); the fuse probe's answer is the reason it failed, or nothing
# when it passed (Rust passes a `FuseEnv`); the providers are their names (Rust
# passes the parsed `MountProviders`). The cases of `jobs/contract.rs` that run
# the whole agent (a refused `--capability`, the flag with `--no-jobs`) belong
# to the program that calls this package, and the refusal of a detected key to
# test_offer.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import JobNetwork, TextMap
from js_wire import GpuDevice, Hello, NetworkCeiling, Phase, PortRange, ProtocolRange, WireShape

from js_agent_host.contract import (
    ToolkitHook,
    report,
    report_fuse,
    report_fuse_device,
    report_host_jobs,
    report_layered,
    report_mount_providers,
    report_native_jobs,
    report_per_job,
    report_run_files,
)
from js_agent_host.fake import FakeCommands

comptime HOOK = "/usr/bin/gpu-check"
comptime FAILED_HOOK = "--gpu-toolkit-hook: /usr/bin/false: exit status 1; the host is not reported as having the GPU toolkit"


def _hello(gpus: UInt64) -> Hello:
    """A hello of a host with `gpus` GPUs and the capability `os=linux`."""
    var caps = TextMap()
    _ = caps.insert(String("os"), String("linux"))
    var class_ = Optional[String]()
    if gpus > 0:
        class_ = Optional[String]("nvidia-a10")
    return Hello(
        ProtocolRange.this(),
        "host-1",
        "builders",
        "0.1.0",
        None,
        WireShape(1000, UInt64(1) << 30, gpus, 0, class_^, None, None),
        caps^,
        List[GpuDevice](),
        TextMap(),
        Phase.Serving,
        [],
        None,
        None,
        None,
        None,
        None,
        None,
    )


def _list(*items: String) -> List[String]:
    """The items, as a list."""
    var out = List[String]()
    for k in range(len(items)):
        out.append(items[k])
    return out^


def _ports(texts: List[String]) -> List[PortRange]:
    var out = List[PortRange]()
    for text in texts:
        out.append(PortRange.parse(text).value())
    return out^


def _ceiling(level: JobNetwork, texts: List[String]) -> NetworkCeiling:
    return NetworkCeiling(level, _ports(texts))


def _reported(ceiling: NetworkCeiling) raises -> Hello:
    """The hello of a container agent with `ceiling` on a host with one GPU
    whose toolkit hook fails: the ceiling is reported whatever the hook says."""
    var hello = _hello(1)
    var hook = ToolkitHook.from_path(Optional[String]("/usr/bin/false"))
    var commands = FakeCommands().with_failure("/usr/bin/false ", "/usr/bin/false: exit status 1")
    var warnings = report(hello, hook, commands, False, None, False, ceiling, False)
    assert_equal(String("|").join(warnings), FAILED_HOOK)
    assert_false(hello.capabilities.contains("gpu-toolkit"))
    return hello^


def _none() raises -> Hello:
    return _reported(NetworkCeiling())


def _cap(hello: Hello, key: String) -> String:
    """The value of the capability `key`; `absent` when it is not there."""
    var value = hello.capabilities.get(key)
    if value:
        return value.value().copy()
    return String("absent")


def _keys(hello: Hello, prefix: String) -> String:
    """The capability keys that start with `prefix`, in order, joined with `,`."""
    var found = List[String]()
    for key in hello.capabilities.keys():
        if key.startswith(prefix):
            found.append(key.copy())
    return String(",").join(found)


def test_the_hello_reports_start_fence_only_when_enforced() raises:
    """`start-fence`, `silence-bound`, `held-beat`, `dispatch-poll` and
    `load-admission` are reported as `true`, beside `per-job`, by the hello of
    an agent that runs containers, and the hello still validates.

    Catches: a server never told that a container agent enforces fences, one never told it may
    end the jobs of a silent host because the agent stops them first, and one never told it may
    hold the agent's heartbeat."""
    var contained = _none()
    for key in _list(
        "per-job",
        "start-fence",
        "silence-bound",
        "held-beat",
        "dispatch-poll",
        "load-admission",
    ):
        assert_equal(_cap(contained, key), "true", key)
    contained.validate()


def test_a_container_agent_reports_its_runtime_and_mode() raises:
    """The hello of a container agent says `runtime=container` and
    `exec=container` beside `os`, reports `egress=none` and no `egress-ports`,
    leaves out `gpu-passthrough`, the scratch quota, `run-files`, `log-upload`
    and `gpu-toolkit` when nothing gave them, and keeps `os` as it was.

    Catches: an agent that does not say how it runs jobs (every pool with a mode would refuse
    it), and one that claims what it was not given."""
    var hello = _none()
    assert_equal(_cap(hello, "runtime"), "container")
    assert_equal(_cap(hello, "exec"), "container")
    assert_equal(_cap(hello, "os"), "linux")
    assert_equal(_cap(hello, "egress"), "none")
    for key in _list(
        "egress-ports",
        "egress-target",
        "gpu-passthrough",
        "scratch-quota",
        "scratch-default-gib",
        "run-files",
        "log-upload",
        "gpu-toolkit",
        "host-jobs",
        "layered-rootfs",
    ):
        assert_equal(_cap(hello, key), "absent", key)
    hello.validate()


def test_the_flags_of_the_runtime_are_reported_as_given() raises:
    """`gpu-passthrough` is `true` when the runtime gives the GPUs it books,
    `run-files` when there is a files root, `log-upload` when the runtime
    uploads live logs, and the scratch quota is the pair `scratch-quota` =
    `project` and `scratch-default-gib` = the default, each only when asked.

    Catches: a capability reported without its flag and a flag whose capability is lost."""
    var hello = _hello(0)
    var commands = FakeCommands()
    var warnings = report(hello, None, commands, True, Optional[UInt64](UInt64(20)), True, NetworkCeiling(), True)
    assert_equal(len(warnings), 0)
    assert_equal(_cap(hello, "gpu-passthrough"), "true")
    assert_equal(_cap(hello, "run-files"), "true")
    assert_equal(_cap(hello, "log-upload"), "true")
    assert_equal(_cap(hello, "scratch-quota"), "project")
    assert_equal(_cap(hello, "scratch-default-gib"), "20")
    assert_equal(_cap(hello, "gpu-toolkit"), "absent")
    hello.validate()
    assert_equal(len(commands.ran), 0)

    var plain = _hello(0)
    _ = report(plain, None, commands, False, None, False, NetworkCeiling(), False)
    for key in _list("gpu-passthrough", "run-files", "log-upload", "scratch-quota", "scratch-default-gib"):
        assert_equal(_cap(plain, key), "absent", key)


def test_a_native_agents_job_half_reports_per_job_start_fence_held_beat_and_layered_rootfs() raises:
    """The job half of a native agent's hello (`report_native_jobs`) is
    `per-job`, `start-fence`, `silence-bound`, `held-beat`, `dispatch-poll`,
    `load-admission` and `layered-rootfs`, each `true`, and the hello still
    validates.

    Catches: a native agent that hides that it takes job starts and gives mounts, so no server
    sends it the kbf action jobs."""
    var native = _hello(1)
    report_native_jobs(native, False)
    for key in _list(
        "per-job",
        "start-fence",
        "silence-bound",
        "held-beat",
        "dispatch-poll",
        "load-admission",
        "layered-rootfs",
    ):
        assert_equal(_cap(native, key), "true", key)
    native.validate()


def test_a_native_hello_reports_local_mounts_and_unix_sockets_when_it_runs_them() raises:
    """A native agent's hello reports `local-mounts` always, and
    `unix-sockets` only when the agent runs the level `loopback_unix`, each as
    `true`, and the hello still validates.

    Catches: a Mac agent that hides what it gives a job, so a server never places the job, and
    one that reports Unix sockets it refuses."""
    var cases = List[Bool]()
    cases.append(False)
    cases.append(True)
    for unix_sockets in cases:
        var native = _hello(1)
        report_native_jobs(native, unix_sockets)
        assert_equal(_cap(native, "local-mounts"), "true", String(unix_sockets))
        var sockets = String("true") if unix_sockets else String("absent")
        assert_equal(_cap(native, "unix-sockets"), sockets, String(unix_sockets))
        native.validate()


def test_per_job_alone_reports_the_six_job_keys() raises:
    """`report_per_job` puts exactly the six job keys into a hello and nothing
    else of the host contract: no `layered-rootfs`, no `runtime`, no
    `local-mounts`.

    Catches: a `report_per_job` that also reports `layered-rootfs` or `local-mounts`, so a host
    claims what it cannot give, or one that leaves out a job key."""
    var hello = _hello(0)
    report_per_job(hello)
    assert_equal(len(hello.capabilities), 7)
    assert_equal(_cap(hello, "os"), "linux")
    for key in _list("layered-rootfs", "runtime", "exec", "local-mounts", "run-files"):
        assert_equal(_cap(hello, key), "absent", key)


def test_layered_rootfs_and_run_files_are_reported_only_when_given() raises:
    """`report_layered` and `report_run_files` set their key as `true` for
    `True` and leave the hello as it was for `False`.

    Catches: a key set by the call, and not by its answer."""
    var hello = _hello(0)
    report_layered(hello, False)
    report_run_files(hello, False)
    assert_equal(len(hello.capabilities), 1)
    report_layered(hello, True)
    assert_equal(_cap(hello, "layered-rootfs"), "true")
    assert_equal(_cap(hello, "run-files"), "absent")
    report_run_files(hello, True)
    assert_equal(_cap(hello, "run-files"), "true")


def test_the_agent_reports_log_upload_on_the_crun_and_native_runtimes_only() raises:
    """`log-upload` is in the hello of an agent whose runtime uploads live logs
    (the crun agent reports with `log_upload` set) and in no other: not an
    engine agent's.

    Catches: a server that sends a sink to an agent that cannot upload, and one never told that
    a crun agent can."""
    var crun = _hello(1)
    var commands = FakeCommands()
    var warnings = report(crun, None, commands, False, None, False, NetworkCeiling(), True)
    assert_equal(len(warnings), 0)
    assert_equal(_cap(crun, "log-upload"), "true")
    crun.validate()
    assert_equal(_cap(_none(), "log-upload"), "absent")


def test_egress_ports_is_advertised_only_when_forwarding_is_possible() raises:
    """The hello says its ceiling and its forwarded ports as the wire reads them
    back: a ceiling of none carries `egress=none` and no `egress-ports`; `open`
    with ports `80` and `8000-8010` carries `egress=open` and
    `egress-ports=80,8000-8010`; `allow-list` with port `8080` carries
    `egress-ports=8080`; `open` with no port carries none. The wire's reader reads
    each back as the agent's ceiling, and every hello is valid.

    Catches: a container agent that does not say its ceiling, says it under another key, claims
    ports where nothing forwards them, or hides the ports it forwards."""
    var none = _none()
    assert_equal(_cap(none, "egress"), "none")
    assert_equal(_cap(none, "egress-ports"), "absent")
    assert_true(NetworkCeiling.from_capabilities(none.capabilities) == NetworkCeiling())
    none.validate()

    var levels = List[JobNetwork]()
    var names = List[String]()
    var ports = List[List[String]]()
    var advertised = List[String]()
    levels.append(JobNetwork.Open)
    names.append("open")
    ports.append(_list("80", "8000-8010"))
    advertised.append("80,8000-8010")
    levels.append(JobNetwork.AllowList)
    names.append("allow-list")
    ports.append(_list("8080"))
    advertised.append("8080")
    levels.append(JobNetwork.Open)
    names.append("open")
    ports.append(List[String]())
    advertised.append("absent")
    levels.append(JobNetwork.AllowList)
    names.append("allow-list")
    ports.append(List[String]())
    advertised.append("absent")
    for i in range(len(levels)):
        var ceiling = _ceiling(levels[i], ports[i])
        var hello = _reported(ceiling)
        assert_equal(_cap(hello, "egress"), names[i])
        assert_equal(_cap(hello, "egress-ports"), advertised[i], names[i])
        assert_true(NetworkCeiling.from_capabilities(hello.capabilities) == ceiling, names[i])
        hello.validate()


def test_egress_target_is_reported_under_a_wired_ceiling_only() raises:
    """The capability `egress-target` is `yes` in the hello of an agent whose
    ceiling is `allow-list` or `open`, and is not there for the ceiling
    `none`, and the hello still validates.

    Catches: a server that never learns an agent keeps the class's list apart (and so never
    sends it a target job), and one that is told so by an agent that would give such a job the
    host's list."""
    assert_equal(_cap(_none(), "egress-target"), "absent")
    for level in [JobNetwork.AllowList, JobNetwork.Open]:
        var hello = _reported(_ceiling(level, List[String]()))
        assert_equal(_cap(hello, "egress-target"), "yes", level.name())
        hello.validate()


def test_host_jobs_is_reported_only_with_the_flag() raises:
    """`host-jobs` is reported as `true` only by an agent started with
    `--allow-host-jobs`, that hello still validates, and without the flag the
    key is absent.

    Catches: a server sent to taint a host whose agent cannot launch the host job, and one never
    told that a crun agent can."""
    var allowed = _none()
    report_host_jobs(allowed, True)
    assert_equal(_cap(allowed, "host-jobs"), "true")
    allowed.validate()
    var refused = _none()
    report_host_jobs(refused, False)
    assert_equal(_cap(refused, "host-jobs"), "absent")


def test_fuse_keys_are_reported_only_where_the_flag_and_the_probe_agree() raises:
    """`fuse-jobs` and `fuse-uring` are reported as `true` only by an agent given
    `--allow-fuse-jobs` whose probe passed (the second only where io_uring is
    usable too), each failed condition is one exact warning, a hello that carries
    them still validates, and an agent without the flag reports neither and
    says nothing even over a probe that failed.

    Catches: a host that offers the device it cannot give, and one that is never told its
    operator's flag did nothing."""
    var both = _none()
    assert_equal(len(report_fuse(both, True, None, None)), 0)
    assert_equal(_keys(both, "fuse-"), "fuse-jobs,fuse-uring")
    assert_equal(_cap(both, "fuse-jobs"), "true")
    assert_equal(_cap(both, "fuse-uring"), "true")
    both.validate()

    var no_uring = _none()
    var why_uring = Optional[String]("the fuse module's enable_uring is off")
    var warnings = report_fuse(no_uring, True, None, why_uring)
    assert_equal(
        String("|").join(warnings),
        "--allow-fuse-jobs: fuse-uring is not reported: the fuse module's enable_uring is off",
    )
    assert_equal(_keys(no_uring, "fuse-"), "fuse-jobs")

    var old = _none()
    var why = Optional[String]("the kernel is 6.8, below 6.14")
    warnings = report_fuse(old, True, why, why)
    assert_equal(
        String("|").join(warnings),
        "--allow-fuse-jobs: fuse-jobs is not reported: the kernel is 6.8, below 6.14",
    )
    assert_equal(_keys(old, "fuse-"), "")

    var unasked = _none()
    assert_equal(len(report_fuse(unasked, False, None, None)), 0)
    assert_equal(len(report_fuse(unasked, False, why, why)), 0)
    assert_equal(_keys(unasked, "fuse-"), "")


def test_the_fuse_device_key_is_reported_only_where_the_flag_and_the_probe_agree() raises:
    """`fuse-device` is reported as `true` only by an agent given
    `--allow-fuse-device` whose probe passed, and then alone (no `fuse-jobs` or
    `fuse-uring`), a failed probe is one exact warning and no key, a hello that
    carries it validates, and an agent without the flag reports nothing and says
    nothing even over a probe that failed.

    Catches: a host that offers the device it cannot give, the device-only flag reporting the
    capability mode's key, and an operator never told the flag did nothing."""
    var fit = _none()
    assert_equal(len(report_fuse_device(fit, True, None)), 0)
    assert_equal(_keys(fit, "fuse-"), "fuse-device")
    assert_equal(_cap(fit, "fuse-device"), "true")
    fit.validate()

    var missing = Optional[String]("/dev/fuse: entity not found")
    var unfit = _none()
    assert_equal(
        String("|").join(report_fuse_device(unfit, True, missing)),
        "--allow-fuse-device: fuse-device is not reported: /dev/fuse: entity not found",
    )
    assert_equal(_keys(unfit, "fuse-"), "")

    var unasked = _none()
    assert_equal(len(report_fuse_device(unasked, False, None)), 0)
    assert_equal(len(report_fuse_device(unasked, False, missing)), 0)
    assert_equal(_keys(unasked, "fuse-"), "")


def test_mount_providers_are_reported_only_where_layered_rootfs_is() raises:
    """`mount-provider.<name>` is reported as `true` for each provider the agent
    was given where it reports layered rootfs (or VM mounts), and for none
    where it does not or where it was given none, and such a hello validates.

    Catches: a server told to place a job that names a provider on a host that cannot give the
    layer or mount, and a provider the agent was given that its hello never names."""
    var names = List[String]()
    names.append("tierstore")
    names.append("scratch-cache")
    var layered = _none()
    report_mount_providers(layered, names, True)
    assert_equal(_keys(layered, "mount-provider."), "mount-provider.scratch-cache,mount-provider.tierstore")
    assert_equal(_cap(layered, "mount-provider.tierstore"), "true")
    layered.validate()
    var bare = _none()
    report_mount_providers(bare, names, False)
    assert_equal(_keys(bare, "mount-provider."), "")
    var none = _none()
    report_mount_providers(none, List[String](), True)
    assert_equal(_keys(none, "mount-provider."), "")


def test_the_toolkit_is_reported_from_its_hook() raises:
    """`gpu-toolkit` is reported when the host offers GPUs and the hook exits 0
    (and the hook ran, with the `PATH` of the system directories and nothing
    else), is left out with a warning that carries the runner's reason when the
    hook fails, and the hook is not run at all when the host offers no GPU.

    Catches: a toolkit reported without a check, one reported after a failed check, a check run
    for a host that has nothing to use it on, and a hook that inherits the agent's environment."""
    var hook = ToolkitHook.from_path(Optional[String](HOOK))
    var ok = FakeCommands().with_output(String(HOOK) + " ", "")
    var hello = _hello(1)
    var warnings = report(hello, hook, ok, False, None, False, NetworkCeiling(), False)
    assert_equal(len(warnings), 0)
    assert_equal(_cap(hello, "gpu-toolkit"), "true")
    assert_equal(_cap(hello, "runtime"), "container")
    assert_equal(len(ok.ran), 1)
    assert_equal(ok.ran[0], String(HOOK) + " ")
    assert_equal(len(ok.envs), 1)
    assert_equal(String("|").join(ok.envs[0]), "PATH=/usr/bin:/bin:/usr/sbin:/sbin")

    var bad = FakeCommands().with_failure(String(HOOK) + " ", "exit status 1")
    hello = _hello(1)
    warnings = report(hello, hook, bad, False, None, False, NetworkCeiling(), False)
    assert_equal(
        String("|").join(warnings),
        "--gpu-toolkit-hook: exit status 1; the host is not reported as having the GPU toolkit",
    )
    assert_equal(_cap(hello, "gpu-toolkit"), "absent")
    assert_equal(_cap(hello, "runtime"), "container")

    var idle = FakeCommands().with_output(String(HOOK) + " ", "")
    hello = _hello(0)
    warnings = report(hello, hook, idle, False, None, False, NetworkCeiling(), False)
    assert_equal(len(warnings), 0)
    assert_equal(_cap(hello, "gpu-toolkit"), "absent")
    assert_equal(len(idle.ran), 0)

    var no_hook = FakeCommands()
    hello = _hello(1)
    warnings = report(hello, None, no_hook, False, None, False, NetworkCeiling(), False)
    assert_equal(len(warnings), 0)
    assert_equal(_cap(hello, "gpu-toolkit"), "absent")
    assert_equal(len(no_hook.ran), 0)


def test_the_toolkit_hook_must_be_an_absolute_path() raises:
    """`ToolkitHook.from_path` gives no hook for no flag, a hook for an absolute
    path, and refuses a path that is not absolute naming the flag and the path:
    it would be looked up in whatever directory the agent is in.

    Catches: a relative hook path accepted, so the check runs whatever of that name is in the
    agent's directory."""
    assert_false(Bool(ToolkitHook.from_path(None)))
    assert_true(Bool(ToolkitHook.from_path(Optional[String]("/usr/bin/check"))))
    var said = String("accepted")
    try:
        _ = ToolkitHook.from_path(Optional[String]("check"))
    except e:
        said = String(e)
    assert_equal(said, "--gpu-toolkit-hook: check is not an absolute path")
    said = String("accepted")
    try:
        _ = ToolkitHook.from_path(Optional[String]("bin/check"))
    except e:
        said = String(e)
    assert_equal(said, "--gpu-toolkit-hook: bin/check is not an absolute path")
    said = String("accepted")
    try:
        _ = ToolkitHook.from_path(Optional[String](""))
    except e:
        said = String(e)
    assert_equal(said, "--gpu-toolkit-hook:  is not an absolute path")


def main() raises:
    test_the_hello_reports_start_fence_only_when_enforced()
    test_a_container_agent_reports_its_runtime_and_mode()
    test_the_flags_of_the_runtime_are_reported_as_given()
    test_a_native_agents_job_half_reports_per_job_start_fence_held_beat_and_layered_rootfs()
    test_a_native_hello_reports_local_mounts_and_unix_sockets_when_it_runs_them()
    test_per_job_alone_reports_the_six_job_keys()
    test_layered_rootfs_and_run_files_are_reported_only_when_given()
    test_the_agent_reports_log_upload_on_the_crun_and_native_runtimes_only()
    test_egress_ports_is_advertised_only_when_forwarding_is_possible()
    test_egress_target_is_reported_under_a_wired_ceiling_only()
    test_host_jobs_is_reported_only_with_the_flag()
    test_fuse_keys_are_reported_only_where_the_flag_and_the_probe_agree()
    test_the_fuse_device_key_is_reported_only_where_the_flag_and_the_probe_agree()
    test_mount_providers_are_reported_only_where_layered_rootfs_is()
    test_the_toolkit_is_reported_from_its_hook()
    test_the_toolkit_hook_must_be_an_absolute_path()
    print("test_contract: PASS")
