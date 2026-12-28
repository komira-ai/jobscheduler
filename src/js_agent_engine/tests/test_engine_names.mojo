# The names and the readers of the engine's answers, ported from the helpers of
# crates/js-agent/src/cli_runtime/mod.rs and the tests that pin them in
# crates/js-agent/tests/agent/cli_runtime/runtime/{create,poll,list,cgroup,userns}.rs: the container's name
# (`js-<agent tag>-<run id>`, FNV-1a of the host id), the 64-digit container id, the major version of
# `--version`, the answers of `inspect` (state, exit, process), the unified line of a control group, the id
# `create` printed, the data root Docker names when it remaps, and the text of every `CliError`.
#
# Not ported: `CliError::NativeBody` and `CliError::Args(Env)` (the `RunSpec` of js_agent_core has no native
# body and no environment); `Look` and the rest of the private states of `launch`, which the runtime tests
# reach through the scripted engine.
#
# Catches: a name the engine would refuse after the pull, two agents that name a container alike, a run id
# that is cut or accepted past 128 bytes of name, a container id of 12 digits or in upper case taken for the
# engine's 64, a `dead` container reported as a success, an unknown state taken for running, a `removing`
# container looked at for a process, a control group read from a version 1 line or with a `..`, the first
# line of a pull taken for the id, and an error text that changes (the lifecycle records it).

from std.testing import assert_equal, assert_false, assert_true

from js_agent_core.runtime import RunHandle, Status
from js_agent_engine.engine import CliError, CliErrorKind
from js_agent_engine.fake import HOST, NAME_R1
from js_agent_engine.names import NAME_MAX, NAME_PREFIX, TAG_LEN, agent_tag, check_id, container_name, is_id
from js_agent_engine.parse import (
    created_id,
    major_of,
    parse_pid,
    parse_status,
    remap_of,
    unified_path,
)

comptime BAD_NAME = "the run id cannot be made a container name"
comptime ID64 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _cut(n: Int) -> String:
    return String(String(ID64)[byte=0:n])


def _name_said(host: String, run: String) -> String:
    try:
        return container_name(host, run)
    except e:
        return e.message.copy()


def test_the_agent_tag_is_the_fnv1a_hash_of_the_host_id() raises:
    assert_equal(agent_tag(""), "cbf29ce484222325", "the offset basis")
    assert_equal(agent_tag("a"), "af63dc4c8601ec8c")
    assert_equal(agent_tag(String(HOST)), "368fcd37c22ac926")
    assert_equal(agent_tag("any host id at all, with spaces and é").byte_length(), TAG_LEN)
    assert_true(agent_tag("h-fedcba9876543210") != agent_tag(String(HOST)))
    assert_equal(String(NAME_PREFIX), "js-")


def test_a_container_is_named_after_its_agent_and_run() raises:
    assert_equal(container_name(String(HOST), "r1"), String(NAME_R1))
    assert_equal(String(NAME_R1), "js-368fcd37c22ac926-r1")
    var tag = agent_tag(String(HOST))
    assert_equal(container_name(String(HOST), "a.b_c-d"), "js-" + tag + "-a.b_c-d")
    var longest = String("a") * 108
    assert_equal(container_name(String(HOST), longest), "js-" + tag + "-" + longest)
    assert_equal(container_name(String(HOST), longest).byte_length(), NAME_MAX, "the longest name is 128 bytes")
    var refused: List[String] = ["", "a b", "a/b", "a:b", "a=b", "é", String("a") * 109]
    for run in refused:
        assert_equal(_name_said(String(HOST), run), String(BAD_NAME), run)
    var other = container_name("h-fedcba9876543210", "r1")
    assert_true(other != String(NAME_R1), "another agent names the same run otherwise")
    assert_true(other.startswith("js-") and other.endswith("-r1"))


def test_only_the_64_lower_case_digits_are_a_container_id() raises:
    assert_true(is_id(String(ID64)))
    assert_false(is_id(_cut(63)))
    assert_false(is_id(String(ID64) + "0"))
    assert_false(is_id(_cut(12)))
    assert_false(is_id("0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef"))
    assert_false(is_id("g123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"))
    assert_false(is_id(""))
    check_id(RunHandle(String(ID64)))
    var said = String("accepted")
    var bad: List[String] = ["", "r1", "--all", "ABC123456789", "0123456789abcdefg", _cut(12)]
    for text in bad:
        try:
            check_id(RunHandle(text.copy()))
        except e:
            said = e.message.copy()
            assert_true(e.kind == CliErrorKind.BAD_ID)
        assert_equal(said, "not a container id", text)
        said = String("accepted")


def test_the_major_version_is_read_from_the_version_text() raises:
    assert_equal(major_of("Docker version 27.3.1, build ce12230").value(), UInt32(27))
    assert_equal(major_of("Docker version 25.0.0, build 1").value(), UInt32(25))
    assert_equal(major_of("Docker version 100.1.2, build 1").value(), UInt32(100))
    assert_equal(major_of("Docker version 24.0.7, build afdd53b").value(), UInt32(24))
    assert_false(Bool(major_of("Docker version unknown")))
    assert_false(Bool(major_of("Docker 27")))
    assert_false(Bool(major_of("")))


def test_the_process_and_state_of_a_started_container_are_read() raises:
    var running = parse_pid("4000 running\n").value().copy()
    assert_equal(running.pid, UInt32(4000))
    assert_false(running.ended)
    var over: List[String] = ["0 exited\n", "0 stopped\n", "0 dead\n", "0 removing\n"]
    for text in over:
        assert_true(parse_pid(text).value().ended, text)
    var alive: List[String] = ["4000 initialized\n", "4000 stopping\n", "4000 paused\n", "0 created", "0 running"]
    for text in alive:
        assert_false(parse_pid(text).value().ended, text)
    assert_equal(parse_pid("0 running").value().pid, UInt32(0), "a zero pid is read; the look refuses it")
    var bad: List[String] = ["garbage", "4000", "x running", "4000 running extra", "", "-1 running"]
    for text in bad:
        assert_false(Bool(parse_pid(text)), text)


def _shown(status: Optional[Status]) -> String:
    if not status:
        return String("unreadable")
    var s = status.value()
    if s.is_running():
        return String("running")
    if s.is_gone():
        return String("gone")
    return "exited " + String(s.exit.code) + " " + String(s.exit.oom_killed)


def test_poll_maps_every_state_the_engine_prints() raises:
    var table: List[String] = [
        "running 0 false", "running", "paused 0 false", "running", "restarting 0 false", "running",
        "removing 0 false", "running", "created 0 false", "running", "configured 0 false", "running",
        "initialized 0 false", "running", "stopping 0 false", "running", "exited 3 false\n", "exited 3 False",
        "dead 1 false", "exited 1 False", "dead 0 false", "gone", "dead 0 true", "exited 0 True",
        "stopped 0 false", "exited 0 False", "exited 137 true", "exited 137 True", "exited -1 false",
        "exited -1 False", "dead x false", "unreadable", "exited x false", "unreadable", "exited 1",
        "unreadable", "exited 1 false extra", "unreadable", "unknown 0 false", "unreadable",
        "weird 0 false", "unreadable", "", "unreadable",
    ]
    for i in range(0, len(table), 2):
        assert_equal(_shown(parse_status(table[i])), table[i + 1], table[i])


def test_the_control_group_is_the_unified_line_of_the_process() raises:
    var mixed = "12:memory:/old\n0::/jobs.slice/docker-abc.scope\n1:name=x:/y\n"
    assert_equal(unified_path(mixed).value(), "jobs.slice/docker-abc.scope")
    assert_equal(unified_path("0::/jobs.slice/lease-1-2/ctr\n").value(), "jobs.slice/lease-1-2/ctr")
    var none: List[String] = [
        "12:memory:/old\n", "0::/jobs.slice/../x\n", "0::/\n", "0::/a//b\n", "0::/./a\n", "",
    ]
    for text in none:
        assert_false(Bool(unified_path(text)), text)


def _created_said(printed: String) -> String:
    try:
        var handle = created_id(printed)
        return handle.id.copy()
    except e:
        return e.message.copy()


def test_the_id_is_the_last_line_create_printed() raises:
    assert_equal(_created_said(String(ID64) + "\n"), String(ID64))
    assert_equal(_created_said("Unable to find image locally\nPulling fs layer\n" + String(ID64) + "\n"), String(ID64))
    assert_equal(_created_said("  " + String(ID64) + "  \n"), String(ID64), "the line is trimmed")
    var bad: List[String] = [
        "", "\n", "not-an-id\n", "abc123\n", "0123456789ab\n", String("a") * 65, "ABCDEF0123456789",
        String(ID64) + "\n\n",
    ]
    for printed in bad:
        assert_equal(_created_said(printed), "create: unreadable output", printed)


def test_the_remap_range_is_the_ids_in_the_docker_data_root() raises:
    var found = remap_of("/var/lib/docker/231072.462144").value().copy()
    assert_equal(found.uid, UInt32(231_072))
    assert_equal(found.gid, UInt32(462_144))
    var bad: List[String] = ["/var/lib/docker/231072", "/var/lib/docker/a.b", "/var/lib/docker", "", "/x/1.2.3"]
    for root in bad:
        assert_false(Bool(remap_of(root)), root)


def test_every_error_has_the_text_the_lifecycle_records() raises:
    assert_equal(String(CliError.call("--version", "/bin/x: exit status: 1")), "--version: /bin/x: exit status: 1")
    assert_equal(String(CliError.unreadable("inspect")), "inspect: unreadable output")
    assert_equal(String(CliError.not_an_engine()), "--container-bin is neither docker nor podman")
    assert_equal(String(CliError.not_contained()), "only a contained job runs in a container")
    assert_equal(String(CliError.gpu_unsupported()), "containers on this host cannot use a GPU")
    assert_equal(String(CliError.bad_id()), "not a container id")
    assert_equal(String(CliError.name()), String(BAD_NAME))
    assert_equal(
        String(CliError.agent_not_root()),
        "--container-subuid: the agent must run as root: it gives each run's scratch directory to the job's"
        " mapped user",
    )
    assert_equal(
        String(CliError.no_userns("jobmap")),
        'the docker daemon does not remap user namespaces: set "userns-remap": "jobmap" in daemon.json (the user'
        " needs an entry in /etc/subuid and /etc/subgid) and restart the daemon; --container-subuid runs every job"
        " in a user namespace mapped onto that user's range, and Docker has no per-container map",
    )
    assert_equal(
        String(CliError.remap_differs("jobmap", "231072.462144", "/var/lib/docker/100000.462144")),
        "the docker daemon remaps to /var/lib/docker/100000.462144 (the ids its data root names), not to the range"
        ' 231072.462144 of --container-subuid jobmap: set "userns-remap": "jobmap" in daemon.json and restart the'
        " daemon",
    )
    assert_equal(String(CliError.scratch("permission denied")), "scratch: permission denied")
    assert_equal(
        String(CliError.mounts_differ()), "the mounts of the container are not the ones the agent resolved"
    )
    assert_equal(
        String(CliError.blind(4000)),
        "the process 4000 of the container is not in the agent's /proc: the agent does not see the host its jobs"
        " run on",
    )


def test_a_step_that_failed_after_the_engine_may_have_made_the_container_says_so() raises:
    var why = CliError.call("start", "docker: exit status: 1")
    var clean = CliError.abandoned(why, None)
    assert_equal(String(clean), "start: docker: exit status: 1")
    assert_false(clean.is_blind())
    var stuck = CliError.abandoned(why, Optional[CliError](CliError.call("rm", "docker: exit status: 1")))
    assert_equal(
        String(stuck),
        "start: docker: exit status: 1; the container could not be removed: rm: docker: exit status: 1",
    )
    var blind = CliError.abandoned(CliError.blind(7), Optional[CliError](CliError.call("rm", "x")))
    assert_true(blind.is_blind(), "a blind start stays blind when the removal fails too")
    assert_true(blind.kind == CliErrorKind.ABANDONED)
    assert_true(CliError.abandoned(CliError.blind(7), None).is_blind())
    assert_equal(clean.as_runtime_error().message, String(clean))


def main() raises:
    test_the_agent_tag_is_the_fnv1a_hash_of_the_host_id()
    test_a_container_is_named_after_its_agent_and_run()
    test_only_the_64_lower_case_digits_are_a_container_id()
    test_the_major_version_is_read_from_the_version_text()
    test_the_process_and_state_of_a_started_container_are_read()
    test_poll_maps_every_state_the_engine_prints()
    test_the_control_group_is_the_unified_line_of_the_process()
    test_the_id_is_the_last_line_create_printed()
    test_the_remap_range_is_the_ids_in_the_docker_data_root()
    test_every_error_has_the_text_the_lifecycle_records()
    test_a_step_that_failed_after_the_engine_may_have_made_the_container_says_so()
    print("test_engine_names: PASS")
