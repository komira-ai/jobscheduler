# The `create` call of the runtime, ported from crates/js-agent/tests/agent/cli_runtime/runtime/create.rs: the
# engine found by its version, the whole argv built for a job on Docker and on Podman, the refusals that reach
# the engine not at all, the name of a container, the failures of a create or a start, the mounts that cannot
# be made read-only all the way down, and the pinned seccomp profile file. Every answer comes from the scripted
# engine (js_agent_engine.fake.Scripted), which starts no process.
#
# Not ported: the job's environment (`env.rs`: the `RunSpec` of js_agent_core carries none), the native body
# refusal, `a_gpu_job_still_runs_on_the_fallback` (it parses the agent's command line, another package; the
# GPU argv is pinned here), and a scratch path that is not UTF-8.
#
# Catches: a flag of the documented argv that moves or goes missing, Podman's GPU devices sent to Docker, the
# recursive read-only option sent to an engine that rejects it, a job argument that reaches the engine as one of
# its options, two slots that share a user, a label of the job that names another agent, a host job or a
# refused value that still reaches the engine, a name the engine refuses after the pull, a container left behind
# by a failed start, an id taken from output that is not one, a read-only mount with a writable submount, a
# check that passes when it could not look, a profile named but never written, and a profile copy that is
# trusted because it exists.

from std.os.path import realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from crypto import hex_lower, sha256

from js_agent_core.runtime import RunSpec
from js_agent_engine.engine import Engine
from js_agent_engine.fake import (
    DOCKER_SCRATCH,
    DOCKER_VERSION,
    FakeHost,
    HOST,
    NAME_R1,
    PODMAN_VERSION,
    Scripted,
    created,
    create_error,
    docker,
    fake_settings,
    mount,
    open_bare,
    open_as_agent,
    open_docker,
    open_on,
    open_set,
    open_with,
    spec,
    start,
    subs,
)
from js_agent_engine.seccomp import PROFILE_FILE
from js_agent_engine.settings import Settings
from js_wire import Isolation

comptime TMPFS = "/tmp:rw,noexec,nosuid,nodev,size=64m"
comptime PROFILE_SHA256 = "e2bbdceda151ab5482a7ffeca6a8650ab5d111c8ed65ba7fb8f5ca2b95bcef67"
comptime HOLDS_MOUNT = "holds another mount"


def _same(got: List[String], want: List[String], label: String) raises:
    assert_equal(len(got), len(want), label + ": the argv has " + String(len(got)) + " entries")
    for i in range(len(want)):
        assert_equal(got[i], want[i], label + ": entry " + String(i))


def _has(args: List[String], word: String) -> Bool:
    for arg in args:
        if arg == word:
            return True
    return False


def _values(args: List[String], flag: String) -> List[String]:
    var out = List[String]()
    for i in range(len(args) - 1):
        if args[i] == flag:
            out.append(args[i + 1].copy())
    return out^


def _index(args: List[String], word: String) -> Int:
    for i in range(len(args)):
        if args[i] == word:
            return i
    return -1


def _info_beside_srv_in() -> String:
    return _mountinfo(["/", "/srv/in", "/srv/input", "/srv"])


def _mountinfo(points: List[String]) -> String:
    var out = String()
    for point in points:
        out += "36 25 0:30 / " + point + " rw,relatime shared:1 - ext4 /dev/sda1 rw\n"
    return out^


def _with_mountinfo(text: String) -> FakeHost:
    return FakeHost().with_file("/proc/self/mountinfo", text)


def _sha256_of(text: String) -> String:
    var bytes = List[UInt8]()
    for b in text.as_bytes():
        bytes.append(b)
    var sum = sha256(Span(bytes))
    return hex_lower(Span(sum))


# ---- the engine ------------------------------------------------------------


def _opened(version: String) raises -> String:
    """`docker` or `podman` for the engine found, else the text the open failed with."""
    var world = Scripted.new(version)
    try:
        var rt = open_on(world, "linux")
        if rt.engine() == Engine.DOCKER:
            return String("docker")
        return String("podman")
    except e:
        return e.message.copy()


def test_the_engine_is_found_by_its_version_whatever_the_file_is_called() raises:
    assert_equal(_opened("Docker version 27.3.1, build ce12230"), "docker")
    assert_equal(_opened("podman version 5.2.1"), "podman")
    assert_equal(_opened("Emulate Docker CLI using podman.\npodman version 5"), "podman")
    assert_equal(_opened("nerdctl version 2.0.0"), "--container-bin is neither docker nor podman")
    assert_equal(_opened(""), "--container-bin is neither docker nor podman")


def test_a_version_call_that_fails_is_a_call_error_naming_the_program() raises:
    var world = docker()
    world.fail("--version", 1)
    var said = String("opened")
    var kind_is_call = False
    try:
        _ = open_on(world, "linux")
    except e:
        said = e.message.copy()
        kind_is_call = e.is_call()
    assert_true(kind_is_call)
    assert_equal(said, "--version: " + world.failed_text())
    assert_true(world.failed_text().endswith(": exit status: 1"))


# ---- the argv --------------------------------------------------------------


def test_create_builds_the_documented_argv_in_the_documented_order() raises:
    var world = docker()
    var rt = open_docker(world)
    var job = spec("r1")
    job.gpu_indices = [UInt32(0), UInt32(1)]
    job.mounts = [mount("/srv/in", "/mnt/data/in", True)]
    _ = rt.create_and_start(job)
    var profile = "seccomp=" + rt.profile_dir().value() + "/" + String(PROFILE_FILE)
    var want: List[String] = [
        "create", "--name", String(NAME_R1),
        "--label", "jobscheduler.dev/agent=h-0123456789abcdef",
        "--label", "jobscheduler.dev/created-ms=1000000",
        "--label", "jobscheduler.dev/lease-id=lease-1",
        "--label", "jobscheduler.dev/run-id=r1",
        "--label", "team=ml",
        "--cpu-shares", "1536", "--memory", "1073741824", "--memory-swap", "1073741824", "--pids-limit", "100",
        "--gpus", "\"device=0,1\"",
        "--mount", String(DOCKER_SCRATCH),
        "--mount", "type=bind,src=/srv/in,dst=/mnt/data/in,readonly,bind-recursive=readonly,bind-propagation=rprivate",
        "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--security-opt", profile,
        "--network", "none", "--read-only", "--tmpfs", String(TMPFS),
        "--ulimit", "core=0", "--ipc", "private", "--cgroupns", "private",
        "--log-driver", "json-file", "--log-opt", "max-size=1048576", "--log-opt", "max-file=2",
        "--pull", "never", "--user", "1000:1000",
        "--", "registry.example/job:1", "--go", "x y",
    ]
    _same(created(world, "r1"), want, "docker argv")
    assert_equal(len(world.calls_of("create")), 1)
    _same(world.calls_of("create")[0], want, "the call")
    var order: List[String] = ["--version", "info", "create", "inspect", "volume", "start", "inspect"]
    _same(subs(world), order, "the calls, in order: the mounts are read back before the start")


def test_podman_gets_cdi_devices_and_the_rest_alike() raises:
    var world = Scripted.new(PODMAN_VERSION)
    var rt = open_with(world, "linux", fake_settings(), 1_000_000, _with_mountinfo(_info_beside_srv_in()))
    var job = spec("r1")
    job.gpu_indices = [UInt32(3)]
    job.mounts = [mount("/srv/in", "/mnt/data/in", True)]
    _ = rt.create_and_start(job)
    var args = created(world, "r1")
    assert_equal(_values(args, "--device")[0], "nvidia.com/gpu=3")
    assert_false(_has(args, "--gpus"))
    assert_true(_has(args, "--read-only"))
    var tmpfs: List[String] = [
        String(TMPFS), "/var/tmp:rw,noexec,nosuid,nodev,size=64m", "/run:rw,noexec,nosuid,nodev,size=64m",
    ]
    _same(_values(args, "--tmpfs"), tmpfs, "podman tmpfs")
    assert_equal(_values(args, "--pid")[0], "private")
    assert_equal(_values(args, "--log-driver")[0], "k8s-file")
    assert_true(_has(args, "max-size=1048576"))
    assert_false(_has(args, "max-file=2"), "Podman takes no max-file")
    assert_true(_has(args, "type=bind,src=/srv/in,dst=/mnt/data/in,readonly,nosuid,nodev"))
    var order: List[String] = ["--version", "create", "inspect", "start", "inspect"]
    _same(subs(world), order, "podman calls")
    assert_equal(len(world.volumes()), 0, "Podman's scratch stays a bind")
    assert_equal(len(world.calls_of("info")), 0, "Podman is asked nothing at open")


def test_only_a_docker_that_takes_it_gets_recursive_readonly_binds() raises:
    var readonly = String("type=bind,src=/srv/in,dst=/mnt/data/in,readonly")
    var recursive = readonly + ",bind-recursive=readonly,bind-propagation=rprivate"
    var versions: List[String] = [
        "Docker version 25.0.0, build 1", "Docker version 100.1.2, build 1", "Docker version 24.0.7, build afdd53b",
        "Docker version unknown", "Docker 27", "podman version 5.2.1",
    ]
    var wants: List[String] = [recursive, recursive, readonly, readonly, readonly, readonly + ",nosuid,nodev"]
    for i in range(len(versions)):
        var world = Scripted.new(versions[i])
        var rt = open_with(world, "linux", fake_settings(), 1_000_000, _with_mountinfo(_info_beside_srv_in()))
        var job = spec("r1")
        job.mounts = [mount("/srv/in", "/mnt/data/in", True)]
        _ = rt.create_and_start(job)
        assert_true(_has(created(world, "r1"), wants[i]), versions[i])


def test_the_job_cannot_reach_the_engines_options() raises:
    var hostile: List[String] = [
        "--privileged", "-v", "/:/host", "--network=host", "--rm", "--", "; rm -rf /", "$(id)", "",
    ]
    var world = docker()
    var rt = open_docker(world)
    var kinds: List[String] = ["plain", "gpu", "mounts", "no-pids", "hostile"]
    for n in range(len(kinds)):
        var job = spec("r" + String(n))
        if kinds[n] == "gpu":
            job.gpu_indices = [UInt32(0)]
        elif kinds[n] == "mounts":
            job.mounts = [mount("/srv/in", "/mnt/data/in", False)]
        elif kinds[n] == "no-pids":
            job.pids = None
        elif kinds[n] == "hostile":
            job.image = "-privileged"
            job.args = hostile.copy()
        _ = rt.create_and_start(job)
        var args = created(world, job.run_id)
        var dashes = _index(args, "--")
        assert_equal(args[dashes + 1], job.image)
        var after = List[String]()
        for i in range(dashes + 2, len(args)):
            after.append(args[i].copy())
        _same(after, job.args, kinds[n] + " command line")
        var before = List[String]()
        for i in range(dashes):
            before.append(args[i].copy())
        var flags: List[String] = ["--privileged", "--rm", "--network=host", "-v"]
        for flag in flags:
            assert_false(_has(before, flag), kinds[n] + ": " + flag)
        assert_equal(_values(before, "--cap-drop")[0], "ALL")
        assert_equal(_values(before, "--network")[0], "none")
        assert_equal(_values(before, "--tmpfs")[0], String(TMPFS))
        assert_equal(_values(before, "--ulimit")[0], "core=0")
        assert_equal(_values(before, "--ipc")[0], "private")
        assert_equal(_values(before, "--cgroupns")[0], "private")
        assert_equal(_values(before, "--pull")[0], "never")
        assert_equal(_values(before, "--user")[0], "1000:1000")
        var options = _values(before, "--security-opt")
        assert_equal(len(options), 2)
        assert_equal(options[0], "no-new-privileges")
        assert_true(options[1].startswith("seccomp="))
        assert_true(_has(before, "--read-only"))
        assert_true(_has(before, "--pids-limit"))


def test_each_slot_runs_as_its_own_user() raises:
    var world = docker()
    var rt = open_docker(world)
    var runs: List[String] = ["r1", "r2", "r3"]
    var slots: List[UInt32] = [0, 1, 7]
    var users: List[String] = ["1000:1000", "1001:1001", "1007:1007"]
    for i in range(3):
        var job = spec(runs[i])
        job.slot = slots[i]
        _ = rt.create_and_start(job)
    for i in range(3):
        var args = created(world, runs[i])
        var before = List[String]()
        for k in range(_index(args, "--")):
            before.append(args[k].copy())
        var found = _values(before, "--user")
        assert_equal(len(found), 1)
        assert_equal(found[0], users[i])


def test_the_agents_own_labels_win() raises:
    var world = docker()
    var rt = open_docker(world)
    var job = spec("r1")
    _ = job.labels.insert("jobscheduler.dev/agent", "h-other")
    _ = job.labels.insert("jobscheduler.dev/created-ms", "1")
    _ = rt.create_and_start(job)
    var labels = _values(created(world, "r1"), "--label")
    assert_true(_has(labels, "jobscheduler.dev/agent=" + String(HOST)))
    assert_true(_has(labels, "jobscheduler.dev/created-ms=1000000"))
    assert_true(_has(labels, "team=ml"))
    assert_equal(len(labels), 5)


def test_a_configured_user_pull_and_tmp_size_reach_the_container() raises:
    var world = docker()
    var set = Settings.new(fake_settings().bin(), String("2000:3000")).with_pull(String("missing")).with_tmp_size(
        String("1g")
    )
    var rt = open_set(world, set^)
    _ = rt.create_and_start(spec("r1"))
    var args = created(world, "r1")
    assert_equal(_values(args, "--network")[0], "none")
    assert_equal(_values(args, "--user")[0], "2000:3000")
    assert_equal(_values(args, "--pull")[0], "missing")
    assert_equal(_values(args, "--tmpfs")[0], "/tmp:rw,noexec,nosuid,nodev,size=1g")


def test_refused_jobs_reach_the_engine_not_at_all() raises:
    var world = docker()
    var rt = open_docker(world)
    var before = len(world.calls())
    var host = spec("r1")
    host.isolation = Isolation.Host
    var bad_mount = spec("r2")
    bad_mount.mounts = [mount("/srv/a,src=/etc", "/mnt/a", False)]
    var bad_label = spec("r3")
    _ = bad_label.labels.insert("a=b", "v")
    var bad_name = spec("r 4")
    assert_equal(create_error(rt, host).value(), "only a contained job runs in a container")
    assert_true("mount path" in create_error(rt, bad_mount).value())
    assert_true("label key" in create_error(rt, bad_label).value())
    assert_equal(create_error(rt, bad_name).value(), "the run id cannot be made a container name")
    assert_equal(len(world.calls()), before, "only the opening calls were run")


def test_a_container_is_named_after_its_agent_and_run() raises:
    var world = docker()
    var rt = open_docker(world)
    _ = rt.create_and_start(spec("r1"))
    var args = created(world, "r1")
    assert_equal(args[0], "create")
    assert_equal(args[1], "--name")
    assert_equal(args[2], String(NAME_R1))
    var tag = String(NAME_R1)[byte=3:19]
    var other_world = docker()
    var other = open_as_agent(other_world, "h-another-agent")
    _ = other.create_and_start(spec("r1"))
    var other_name = other_world.names()[0]
    assert_true(other_name != String(NAME_R1))
    assert_true(other_name.startswith("js-") and other_name.endswith("-r1"))
    var longest = String("a") * 108
    var runs: List[String] = ["a.b_c-d", longest]
    for run in runs:
        _ = rt.create_and_start(spec(run))
        var found = False
        for name in world.names():
            if name == "js-" + String(tag) + "-" + run:
                found = True
        assert_true(found, run)
    var creates = len(world.calls_of("create"))
    var refused: List[String] = ["", "a b", "a/b", "a:b", "a=b", "é", String("a") * 109]
    for run in refused:
        assert_equal(create_error(rt, spec(run)).value(), "the run id cannot be made a container name", run)
    assert_equal(len(world.calls_of("create")), creates)


def test_a_gpu_job_on_macos_is_refused_whether_asked_first_or_not() raises:
    var world = docker()
    var mac = open_on(world, "macos")
    var linux = open_on(world, "linux")
    assert_false(mac.supports_gpus())
    assert_true(linux.supports_gpus())
    var job = spec("r1")
    job.gpu_indices = [UInt32(0)]
    assert_equal(create_error(mac, job).value(), "containers on this host cannot use a GPU")
    assert_equal(len(world.ids()), 0)
    assert_equal(len(world.calls_of("create")), 0)
    _ = mac.create_and_start(spec("r2"))
    _ = linux.create_and_start(job)
    assert_equal(len(world.ids()), 2)


def test_a_failed_start_removes_the_container_and_says_when_it_cannot() raises:
    var world = docker()
    var rt = open_docker(world)
    world.fail("start", 1)
    assert_equal(create_error(rt, spec("r1")).value(), "start: " + world.failed_text())
    assert_equal(len(world.ids()), 0)
    assert_equal(len(world.calls_of("rm")), 1)

    world.fail("start", 1)
    world.fail("rm", 1)
    var said = create_error(rt, spec("r2")).value()
    assert_true("; the container could not be removed: rm: " in said, said)
    assert_equal(len(world.ids()), 1, "the leak is reported, not hidden")


def test_a_create_that_fails_or_prints_no_id_starts_nothing() raises:
    var world = docker()
    var rt = open_docker(world)
    world.fail("create", 1)
    assert_equal(create_error(rt, spec("r1")).value(), "create: " + world.failed_text())
    assert_equal(len(world.calls_of("start")), 0)
    var printed: List[String] = [
        "", "\n", "not-an-id\n", "abc123\n", "0123456789ab\n", String("a") * 65, "ABCDEF0123456789",
    ]
    for text in printed:
        world.say("create", text)
        assert_equal(create_error(rt, spec("r1")).value(), "create: unreadable output", text)
    assert_equal(len(world.calls_of("start")), 0)
    assert_equal(len(world.ids()), 0)


def test_the_id_is_the_last_line_of_create() raises:
    var world = docker()
    var rt = open_docker(world)
    world.preface("create", "Unable to find image locally\nPulling fs layer\n")
    var id = start(rt, world, "r1")
    assert_equal(id.id.byte_length(), 64)


# ---- the submount check through the runtime ---------------------------------


def _try_create(version: String, host: String, ro: Bool, info: Optional[String]) raises -> Optional[String]:
    """The text a create of a read-only (or not) mount fails with, none when it starts; the creates made are
    counted in `_try_creates`."""
    var world = Scripted.new(version)
    var machine = FakeHost()
    if info:
        machine = machine^.with_file("/proc/self/mountinfo", info.value())
    var rt = open_with(world, "linux", fake_settings(), 1_000_000, machine^)
    var job = spec("r1")
    job.mounts = [mount(host, "/mnt/data/in", ro)]
    return create_error(rt, job)


def test_a_readonly_mount_with_a_submount_is_refused_where_it_cannot_be_recursive() raises:
    var below = _mountinfo(["/", "/srv/in/sub", "/srv/input"])
    var space = _mountinfo(["/", "/srv/my\\040data/sub"])
    var old_engines: List[String] = ["podman version 5.2.1", "Docker version 24.0.7, build 1"]
    for version in old_engines:
        var refused = _try_create(version, "/srv/in", True, below)
        assert_true(HOLDS_MOUNT in refused.value(), version)
        assert_false(Bool(_try_create(version, "/srv/in", False, below)), version + ": read-write is not refused")
        assert_false(Bool(_try_create(version, "/srv/in", True, _info_beside_srv_in())), version + ": none below")
        var spaced = _try_create(version, "/srv/my data", True, space)
        assert_true(HOLDS_MOUNT in spaced.value(), version)
    assert_false(Bool(_try_create("Docker version 27.3.1, build 1", "/srv/in", True, below)), "Docker 25+ is recursive")


def test_no_create_is_made_for_a_refused_submount() raises:
    var world = Scripted.new("podman version 5.2.1")
    var rt = open_with(world, "linux", fake_settings(), 1_000_000, _with_mountinfo(_mountinfo(["/", "/srv/in/sub"])))
    var job = spec("r1")
    job.mounts = [mount("/srv/in", "/mnt/data/in", True)]
    assert_true(HOLDS_MOUNT in create_error(rt, job).value())
    assert_equal(len(world.calls_of("create")), 0)


def test_a_submount_is_found_under_any_escaped_name_through_the_runtime() raises:
    var info = _mountinfo(["/", "/srv/in\\0431/sub", "/srv/a\\011b/sub", "/srv/odd/\\777"])
    var hosts: List[String] = ["/srv/in#1", "/srv/a\tb", "/srv/odd"]
    for host in hosts:
        assert_true(HOLDS_MOUNT in _try_create("podman version 5.2.1", host, True, info).value(), host)
    var stray = _mountinfo(["/", "/srv/odd/x\\"])
    assert_true(HOLDS_MOUNT in _try_create("podman version 5.2.1", "/srv/odd", True, stray).value())


def test_an_unreadable_mountinfo_refuses_a_readonly_mount_and_macos_is_not_asked() raises:
    var old_engines: List[String] = ["podman version 5.2.1", "Docker version 24.0.7, build 1"]
    for version in old_engines:
        var world = Scripted.new(version)
        var rt = open_with(world, "linux", fake_settings(), 1_000_000, FakeHost())
        var job = spec("r1")
        job.mounts = [mount("/srv/in", "/mnt/data/in", True)]
        assert_true("mountinfo" in create_error(rt, job).value(), version)
        assert_equal(len(world.calls_of("create")), 0, version)
        job.mounts = [mount("/srv/in", "/mnt/data/in", False)]
        _ = rt.create_and_start(job)
        var mac_world = Scripted.new(version)
        var mac = open_with(mac_world, "macos", fake_settings(), 1_000_000, FakeHost())
        job.mounts = [mount("/srv/in", "/mnt/data/in", True)]
        _ = mac.create_and_start(job)


# ---- the seccomp profile file ----------------------------------------------


def _security_options(args: List[String]) -> List[String]:
    return _values(args, "--security-opt")


def test_create_passes_the_pinned_profile_file_in_the_scratch_root() raises:
    var versions: List[String] = [String(DOCKER_VERSION), String(PODMAN_VERSION)]
    for n in range(2):
        var root = realpath(mkdtemp())
        var world = Scripted.new(versions[n])
        var rt = open_bare(world)
        var run = "r" + String(n)
        var job = spec(run)
        job.scratch = root + "/" + run
        _ = rt.create_and_start(job)
        var profile = root + "/" + String(PROFILE_FILE)
        var options = _security_options(created(world, run))
        assert_equal(len(options), 2)
        assert_equal(options[0], "no-new-privileges")
        assert_equal(options[1], "seccomp=" + profile)
        with open(profile, "r") as f:
            assert_equal(_sha256_of(f.read()), String(PROFILE_SHA256))


def test_a_changed_profile_file_is_written_again_before_the_next_create() raises:
    var root = realpath(mkdtemp())
    var world = docker()
    var rt = open_bare(world)
    var profile = root + "/" + String(PROFILE_FILE)
    with open(profile, "w") as f:
        f.write('{"defaultAction":"SCMP_ACT_ALLOW"}')
    var runs: List[String] = ["a1", "a2"]
    for run in runs:
        var job = spec(run)
        job.scratch = root + "/" + run
        _ = rt.create_and_start(job)
        with open(profile, "r") as f:
            assert_equal(_sha256_of(f.read()), String(PROFILE_SHA256), run)


def test_no_profile_no_container() raises:
    var world = docker()
    var rt = open_bare(world)
    var scratches: List[String] = ["/", "/no/such/root/r1"]
    for scratch in scratches:
        var job = spec("r1")
        job.scratch = scratch.copy()
        var said = create_error(rt, job).value()
        assert_true(said.startswith("scratch: seccomp profile"), scratch + ": " + said)
    assert_equal(len(world.calls_of("create")), 0)
    var job = spec("r1")
    job.scratch = String("/")
    assert_equal(create_error(rt, job).value(), "scratch: seccomp profile: the scratch directory has no parent")


def test_a_profile_directory_with_a_comma_is_refused_before_the_engine_is_called() raises:
    var root = realpath(mkdtemp())
    var dir = root + "/a,b"
    from std.os import mkdir

    mkdir(dir)
    var world = docker()
    var rt = open_docker(world).with_profile_dir(dir)
    assert_equal(
        create_error(rt, spec("r1")).value(),
        "scratch: seccomp profile: the directory must be UTF-8 without a comma",
    )
    assert_equal(len(world.calls_of("create")), 0)


def main() raises:
    test_the_engine_is_found_by_its_version_whatever_the_file_is_called()
    test_a_version_call_that_fails_is_a_call_error_naming_the_program()
    test_create_builds_the_documented_argv_in_the_documented_order()
    test_podman_gets_cdi_devices_and_the_rest_alike()
    test_only_a_docker_that_takes_it_gets_recursive_readonly_binds()
    test_the_job_cannot_reach_the_engines_options()
    test_each_slot_runs_as_its_own_user()
    test_the_agents_own_labels_win()
    test_a_configured_user_pull_and_tmp_size_reach_the_container()
    test_refused_jobs_reach_the_engine_not_at_all()
    test_a_container_is_named_after_its_agent_and_run()
    test_a_gpu_job_on_macos_is_refused_whether_asked_first_or_not()
    test_a_failed_start_removes_the_container_and_says_when_it_cannot()
    test_a_create_that_fails_or_prints_no_id_starts_nothing()
    test_the_id_is_the_last_line_of_create()
    test_a_readonly_mount_with_a_submount_is_refused_where_it_cannot_be_recursive()
    test_no_create_is_made_for_a_refused_submount()
    test_a_submount_is_found_under_any_escaped_name_through_the_runtime()
    test_an_unreadable_mountinfo_refuses_a_readonly_mount_and_macos_is_not_asked()
    test_create_passes_the_pinned_profile_file_in_the_scratch_root()
    test_a_changed_profile_file_is_written_again_before_the_next_create()
    test_no_profile_no_container()
    test_a_profile_directory_with_a_comma_is_refused_before_the_engine_is_called()
    print("test_engine_create: PASS")
