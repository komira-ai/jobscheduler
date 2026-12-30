# The job's network, ported from the container parts of crates/js-agent/tests/agent/cli_runtime/network.rs: a
# contained job has no network on either engine, whatever the settings, over a whole start, a poll, a stop, a
# log read and a removal, and adopting a container made by an earlier process changes nothing on the engine.
#
# Not ported: the egress ceiling and `check_egress` of network.rs (the post-job checks are js_agent_core's).
#
# Catches: a container started on the engine's default bridge, a network flag that follows a setting
# (--container-add-host, --container-host), a published port, a link or a host-network flag, and a restart
# that adopts containers by changing them (create, start, stop, rm, network, exec).

from std.testing import assert_equal, assert_false, assert_true

from js_agent_core.runtime import Runtime
from js_agent_engine.fake import (
    FakeHost,
    MADE_AT_MS,
    PODMAN_VERSION,
    Scripted,
    created,
    docker,
    fake_settings,
    open_docker,
    open_with,
    spec,
    start,
)
from js_agent_engine.settings import Settings



def _forbidden() -> List[String]:
    return ["--publish", "-p", "--publish-all", "-P", "--link", "--network=host", "--net"]


def _has(args: List[String], word: String) -> Bool:
    for arg in args:
        if arg == word:
            return True
    return False


def _network_of(args: List[String]) -> List[String]:
    var out = List[String]()
    for i in range(len(args) - 1):
        if args[i] == "--network":
            out.append(args[i + 1].copy())
    return out^


def _check(world: Scripted) raises:
    for call in world.calls_of("create"):
        var nets = _network_of(call)
        assert_equal(len(nets), 1)
        assert_equal(nets[0], "none")
        for word in _forbidden():
            assert_false(_has(call, word), word)
    for call in world.calls():
        assert_false(_has(call, "host"), "no call names the host network")
        assert_true(call[0] != "network", "no network call")


def test_a_docker_job_has_no_network_over_a_whole_run() raises:
    var world = docker()
    var rt = open_docker(world)
    var id = start(rt, world, "r1")
    _ = rt.poll(id)
    rt.stop(id, 1000)
    _ = rt.log_tail(id)
    rt.remove(id)
    _check(world)
    assert_equal(len(world.calls_without_env()), 0, "every call carries the engine's environment")


def test_a_podman_job_has_no_network_over_a_whole_run() raises:
    var world = Scripted.new(PODMAN_VERSION)
    var rt = open_with(world, "linux", fake_settings(), MADE_AT_MS, FakeHost())
    var id = start(rt, world, "r1")
    _ = rt.poll(id)
    rt.stop(id, 1000)
    _ = rt.log_tail(id)
    rt.remove(id)
    _check(world)


def test_the_settings_do_not_open_the_network() raises:
    var world = docker()
    var entries: List[String] = ["store.example:192.0.2.10"]
    var set = fake_settings().with_host(String("unix:///run/engine.sock")).with_add_hosts(entries)
    var rt = open_with(world, "linux", set^, MADE_AT_MS, FakeHost())
    _ = start(rt, world, "r1")
    var args = created(world, "r1")
    assert_equal(_network_of(args)[0], "none")
    assert_true(_has(args, "--add-host"), "a name for the job's resolver is not a network")
    assert_true(_has(args, "store.example:192.0.2.10"))
    for word in ["--publish", "-p", "--link", "--network=host"]:
        assert_false(_has(args, word))


def test_adopting_makes_no_changing_call() raises:
    var world = docker()
    var first = open_docker(world)
    _ = start(first, world, "r1")
    var before = len(world.calls())
    var second = open_docker(world)
    _ = second.list_labelled()
    var opened = world.calls()
    for i in range(before, len(opened)):
        var sub = opened[i][0]
        for changing in ["create", "start", "stop", "rm", "network", "exec", "kill", "restart", "pull", "run"]:
            assert_true(sub != changing, "a reading call only: " + sub)
    assert_equal(len(world.ids()), 1)


def main() raises:
    test_a_docker_job_has_no_network_over_a_whole_run()
    test_a_podman_job_has_no_network_over_a_whole_run()
    test_the_settings_do_not_open_the_network()
    test_adopting_makes_no_changing_call()
    print("test_engine_network: PASS")
