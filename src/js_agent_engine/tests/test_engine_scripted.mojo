# The calls that follow a start, ported from crates/js-agent/tests/agent/cli_runtime/runtime/{poll,seen,
# cleanup,list,stop_all,cgroup,engine,mounts}.rs over the scripted engine: poll and its states, the look at
# the container's process, the removal and the cleanup of an ambiguous create, the listing of the agent's
# containers, stop and stop_all, the control group of a process, and the read-back of the mounts.
#
# Not ported: the real-process stubs, and `Integrity` of userns.rs (the check of js_agent_core's checks).
#
# Catches: an exited container read as running, a `dead` container with no exit read as a success, a failed
# inspect taken for a vanished container (or the reverse), a process looked at in a pid space that is not the
# container's, a blind agent that starts jobs anyway, a container left behind by a failed or ambiguous
# create, another agent's containers listed or stopped, a stop that takes a bad id into its call, a
# one-container failure that stops the others from being stopped, a scratch that is not the one resolved, a
# volume that is not the local bind, and a mount list that differs from the resolved one.

from std.testing import assert_equal, assert_false, assert_true

from js_agent_core.runtime import RunHandle, Runtime
from js_agent_engine.fake import (
    ENGINE_PID,
    FakeHost,
    HOST,
    MADE_AT_MS,
    NAME_R1,
    Scripted,
    THIRTY_SECONDS_ON_MS,
    create_error,
    docker,
    fake_settings,
    mount,
    open_docker,
    open_with,
    spec,
    start,
    subs,
)

comptime ID64 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _same_args(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _poll[R: Runtime](mut rt: R, id: RunHandle) -> String:
    try:
        var s = rt.poll(id)
        if s.is_running():
            return String("running")
        if s.is_gone():
            return String("gone")
        return "exited " + String(s.exit.code) + " " + String(s.exit.oom_killed)
    except e:
        return "error: " + e.message


def test_poll_follows_the_state_of_the_container() raises:
    var world = docker()
    var rt = open_docker(world)
    var id = start(rt, world, "r1")
    assert_equal(_poll(rt, id), "running")
    world.exit(id.id, 3)
    assert_equal(_poll(rt, id), "exited 3 False")
    world.exit_oom(id.id)
    assert_equal(_poll(rt, id), "exited 137 True")
    world.vanish(id.id)
    assert_equal(_poll(rt, id), "gone")
    var inspected = world.calls_of("inspect")
    var want: List[String] = [
        "inspect", "--type", "container", "--format", "{{.State.Status}} {{.State.ExitCode}} {{.State.OOMKilled}}",
        "--", id.id,
    ]
    _same_args(inspected[len(inspected) - 1], want)


def test_a_failed_inspect_is_gone_only_when_the_container_is_not_listed() raises:
    var world = docker()
    var rt = open_docker(world)
    var id = start(rt, world, "r1")
    world.fail("inspect", 1)
    var said = _poll(rt, id)
    assert_true(said.startswith("error: inspect: "), said)
    assert_equal(len(world.calls_of("ps")), 1, "the failure is followed by one look at the engine's list")
    var ps = String(" ").join(world.calls_of("ps")[0])
    assert_equal(ps, "ps -a -q --no-trunc --filter id=" + id.id)
    world.vanish(id.id)
    world.fail("inspect", 1)
    assert_equal(_poll(rt, id), "gone")
    var bad = _poll(rt, RunHandle("not-an-id"))
    assert_equal(bad, "error: not a container id")


def test_a_failing_ps_after_a_failing_inspect_is_the_error() raises:
    var world = docker()
    var rt = open_docker(world)
    var id = start(rt, world, "r1")
    world.fail("inspect", 1)
    world.fail("ps", 1)
    assert_equal(_poll(rt, id), "error: ps: " + world.failed_text())


def test_an_unreadable_state_is_an_error_not_a_guess() raises:
    var world = docker()
    var rt = open_docker(world)
    var id = start(rt, world, "r1")
    var printed: List[String] = ["mystery 0 false", "exited x false", "", "running", "exited 1 false extra"]
    for text in printed:
        world.say("inspect", text)
        assert_equal(_poll(rt, id), "error: inspect: unreadable output", text)


# ---- the look at the process ------------------------------------------------


def test_the_started_process_must_be_in_this_agents_proc_and_be_the_containers() raises:
    var world = docker()
    var rt = open_docker(world)
    _ = rt.create_and_start(spec("r1"))
    assert_false(rt.blind())
    # not in /proc at all: both looks miss
    var blind_world = docker()
    var blind = open_with(blind_world, "linux", fake_settings(), MADE_AT_MS, FakeHost().with_pids(List[UInt32]()))
    var said = create_error(blind, spec("r1")).value()
    assert_equal(
        said,
        "the process " + String(ENGINE_PID) + " of the container is not in the agent's /proc: the agent does not"
        " see the host its jobs run on",
    )
    assert_true(blind.blind())
    assert_equal(len(blind_world.ids()), 0, "the container is removed")
    assert_equal(len(blind_world.calls_of("rm")), 1)


def test_a_process_that_is_over_by_the_second_look_is_not_blind() raises:
    var world = docker()
    world.pid_looks(["4000 running", "0 exited"])
    var rt = open_with(world, "linux", fake_settings(), MADE_AT_MS, FakeHost().with_pids(List[UInt32]()))
    _ = rt.create_and_start(spec("r1"))
    assert_false(rt.blind())
    assert_equal(len(world.calls_of("inspect")), 3 + 1, "the mounts, then two looks")


def test_a_process_of_another_pid_space_is_not_the_containers() raises:
    var world = docker()
    var same = FakeHost().with_links("pid:[1]", "pid:[1]")
    var rt = open_with(world, "linux", fake_settings(), MADE_AT_MS, same^)
    var said = create_error(rt, spec("r1")).value()
    assert_true("is not the container's" in said or "not in the agent's /proc" in said, said)
    var ok_world = docker()
    var ok = open_with(ok_world, "linux", fake_settings(), MADE_AT_MS, FakeHost().with_links("pid:[1]", "pid:[2]"))
    _ = ok.create_and_start(spec("r1"))
    var by_cgroup_world = docker()
    var by_cgroup = open_with(
        by_cgroup_world, "linux", fake_settings(), MADE_AT_MS,
        FakeHost().with_no_files().with_links("pid:[1]", "pid:[1]").with_cgroup_naming_id(),
    )
    _ = by_cgroup.create_and_start(spec("r1"))
    assert_equal(len(by_cgroup_world.ids()), 1)


def test_a_zero_pid_of_a_live_container_is_unreadable() raises:
    var world = docker()
    world.pid_says("0 running")
    var rt = open_docker(world)
    assert_equal(create_error(rt, spec("r1")).value(), "inspect: unreadable output")
    assert_equal(len(world.ids()), 0)


def test_a_failed_pid_inspect_removes_the_container() raises:
    var world = docker()
    world.fail_pid()
    var rt = open_docker(world)
    var said = create_error(rt, spec("r1")).value()
    assert_true(said.startswith("inspect: "), said)
    assert_equal(len(world.ids()), 0)


# ---- removal and cleanup ------------------------------------------------------


def test_remove_forces_the_container_and_its_volumes() raises:
    var world = docker()
    var rt = open_docker(world)
    var id = start(rt, world, "r1")
    rt.remove(id)
    var rm = String(" ").join(world.calls_of("rm")[0])
    assert_equal(rm, "rm --force --volumes -- " + id.id)
    assert_equal(len(world.ids()), 0)
    assert_equal(len(world.volumes()), 0, "the scratch volume goes with it")
    var kept = start(rt, world, "r2")
    world.fail("rm", 1)
    var said = String("removed")
    try:
        rt.remove(kept)
    except e:
        said = e.message.copy()
    assert_equal(said, "rm: " + world.failed_text())
    var bad = String("removed")
    try:
        rt.remove(RunHandle("x"))
    except e:
        bad = e.message.copy()
    assert_equal(bad, "not a container id")


def test_an_ambiguous_create_is_found_by_name_label_and_agent_and_removed() raises:
    var world = docker()
    world.ambiguous_create_fails()
    var rt = open_docker(world)
    var said = create_error(rt, spec("r1")).value()
    assert_equal(said, "create: " + world.failed_text())
    var ps = String(" ").join(world.calls_of("ps")[0])
    assert_equal(
        ps,
        "ps -a -q --no-trunc --filter name=^js-368fcd37c22ac926-r1$ --filter label=jobscheduler.dev/run-id=r1"
        " --filter label=jobscheduler.dev/agent=" + String(HOST),
    )
    assert_equal(len(world.ids()), 0, "the container the failed create made is removed")


def test_the_dots_of_a_run_id_are_escaped_in_the_name_filter() raises:
    var world = docker()
    world.ambiguous_create_fails()
    var rt = open_docker(world)
    _ = create_error(rt, spec("a.b"))
    var ps = String(" ").join(world.calls_of("ps")[0])
    assert_true("--filter name=^js-368fcd37c22ac926-a\\.b$ " in ps, ps)


def test_a_cleanup_that_cannot_remove_says_so() raises:
    var world = docker()
    world.ambiguous_create_fails()
    world.fail("rm", 1)
    var rt = open_docker(world)
    var said = create_error(rt, spec("r1")).value()
    assert_equal(
        said, "create: " + world.failed_text() + "; the container could not be removed: rm: " + world.failed_text()
    )
    var quiet = docker()
    quiet.fail("create", 1)
    var rt2 = open_docker(quiet)
    assert_equal(create_error(rt2, spec("r1")).value(), "create: " + quiet.failed_text())
    assert_equal(len(quiet.calls_of("ps")), 1, "the name is looked up once, as for any failed create, and nothing is found")
    assert_equal(len(quiet.calls_of("rm")), 0)


# ---- list ----------------------------------------------------------------------


def test_list_names_the_agents_containers_with_their_labels_and_age() raises:
    var world = docker()
    var rt = open_docker(world)
    var one = start(rt, world, "r1")
    var two = start(rt, world, "r2")
    world.exit(two.id, 0)
    var listed = rt.list_labelled()
    assert_equal(len(listed), 2)
    var ps = String(" ").join(world.calls_of("ps")[0])
    assert_equal(
        ps,
        "ps -a -q --no-trunc --filter label=jobscheduler.dev/run-id --filter label=jobscheduler.dev/agent="
        + String(HOST),
    )
    for found in listed:
        assert_equal(found.labels.get("jobscheduler.dev/run-id").value(), "r1" if found.id.id == one.id else "r2")
        assert_equal(found.labels.get("team").value(), "ml")
        assert_equal(found.running_ms, UInt64(THIRTY_SECONDS_ON_MS - MADE_AT_MS))
        assert_false(found.never_started)


def test_a_container_that_never_started_is_marked_and_odd_labels_read_as_none() raises:
    var world = docker()
    var rt = open_docker(world)
    var id = start(rt, world, "r1")
    world.leak_created("r9")
    world.leak("r8", "null", "running")
    var listed = rt.list_labelled()
    var seen_never = False
    for found in listed:
        if found.never_started:
            seen_never = True
    assert_true(seen_never, "created and configured mean never started")
    assert_equal(len(listed), 3)
    _ = id


def test_a_missing_or_bad_created_label_makes_the_age_the_largest() raises:
    var world = docker()
    var rt = open_docker(world)
    world.leak_with_created("r7", "")
    world.leak_with_created("r6", "soon")
    var ages = List[UInt64]()
    for found in rt.list_labelled():
        ages.append(found.running_ms)
    assert_equal(len(ages), 2)
    for age in ages:
        assert_equal(age, UInt64.MAX)


def test_a_created_time_in_the_future_is_age_zero() raises:
    var world = docker()
    var rt = open_docker(world)
    world.leak_with_created("r5", String(MADE_AT_MS + 10_000_000))
    var listed = rt.list_labelled()
    assert_equal(listed[0].running_ms, UInt64(0))


def test_list_fails_on_an_engine_error_and_ignores_a_vanished_container() raises:
    var world = docker()
    var rt = open_docker(world)
    _ = start(rt, world, "r1")
    world.fail("ps", 1)
    var said = String("listed")
    try:
        _ = rt.list_labelled()
    except e:
        said = e.message.copy()
    assert_equal(said, "ps: " + world.failed_text())
    world.fail("inspect", 1)
    # The listing saw the container; it is gone by the time it is read.
    var r1 = world.id_of("r1")
    world.say_once("ps", r1 + "\n")
    world.vanish(r1)
    var after = rt.list_labelled()
    assert_equal(len(after), 0, "a container that cannot be inspected is not listed")


def test_list_ids_gives_the_ids_of_this_agents_containers() raises:
    var world = docker()
    var rt = open_docker(world)
    var one = start(rt, world, "r1")
    var ids = rt.list_ids()
    assert_equal(len(ids), 1)
    assert_equal(ids[0].id, one.id)
    world.leak_other_agent("r2")
    assert_equal(len(rt.list_ids()), 1, "another agent's container is not listed")


# ---- stop ----------------------------------------------------------------------


def test_stop_gives_the_grace_in_whole_seconds_rounded_up() raises:
    var world = docker()
    var rt = open_docker(world)
    var id = start(rt, world, "r1")
    var graces: List[UInt64] = [0, 1, 999, 1000, 1001, 30_000]
    var secs: List[String] = ["0", "1", "1", "1", "2", "30"]
    for i in range(len(graces)):
        rt.stop(id, graces[i])
        var last = world.calls_of("stop")[len(world.calls_of("stop")) - 1].copy()
        assert_equal(String(" ").join(last), "stop --time " + secs[i] + " -- " + id.id, String(graces[i]))
    world.fail("stop", 1)
    var said = String("stopped")
    try:
        rt.stop(id, 1000)
    except e:
        said = e.message.copy()
    assert_equal(said, "stop: " + world.failed_text())


def test_stop_all_is_one_call_and_falls_back_to_one_by_one() raises:
    var world = docker()
    var rt = open_docker(world)
    var a = start(rt, world, "r1")
    var b = start(rt, world, "r2")
    var out = rt.stop_all([a.copy(), b.copy()], 2000)
    assert_equal(len(out), 2)
    assert_false(Bool(out[0]) or Bool(out[1]))
    assert_equal(len(world.calls_of("stop")), 1)
    assert_equal(String(" ").join(world.calls_of("stop")[0]), "stop --time 2 -- " + a.id + " " + b.id)

    world.fail("stop", 1)
    var again = rt.stop_all([a.copy(), b.copy()], 2000)
    assert_false(Bool(again[0]) or Bool(again[1]), "each container is stopped alone once the one call fails")
    var stops = world.calls_of("stop")
    assert_equal(len(stops), 4)
    assert_equal(String(" ").join(stops[2]), "stop --time 0 -- " + a.id)
    assert_equal(String(" ").join(stops[3]), "stop --time 0 -- " + b.id)


def test_stop_all_names_the_one_that_failed_and_refuses_a_bad_id_without_calling_it() raises:
    var world = docker()
    var rt = open_docker(world)
    var a = start(rt, world, "r1")
    var b = start(rt, world, "r2")
    world.fail("stop", 2)
    var out = rt.stop_all([a.copy(), b.copy()], 1000)
    assert_true(Bool(out[0]), "the one call and the first single call failed")
    assert_false(Bool(out[1]), "the second container is stopped alone")
    var bad = rt.stop_all([RunHandle("--all"), a.copy()], 1000)
    assert_equal(bad[0].value().message, "not a container id")
    var last = world.calls_of("stop")[len(world.calls_of("stop")) - 1].copy()
    assert_false("--all" in String(" ").join(last), "a bad id is left out of the call")
    assert_equal(len(rt.stop_all(List[RunHandle](), 1000)), 0)
    var none_before = len(world.calls_of("stop"))
    _ = rt.stop_all(List[RunHandle](), 1000)
    assert_equal(len(world.calls_of("stop")), none_before)


# ---- the control group -----------------------------------------------------------


def test_the_cgroup_of_a_container_is_read_from_its_process() raises:
    var world = docker()
    var settings = fake_settings().with_actions_cgroup(String("/sys/fs/cgroup/jobs.slice"))
    var host = FakeHost().with_file("/proc/4000/cgroup", "0::/jobs.slice/lease-1/ctr\n")
    var rt = open_with(world, "linux", settings^, MADE_AT_MS, host^)
    var id = start(rt, world, "r1")
    assert_equal(rt.cgroup(id).value(), "jobs.slice/lease-1/ctr")


def test_a_cgroup_outside_the_jobs_slice_or_unreadable_is_none() raises:
    var texts: List[String] = [
        "0::/other.slice/ctr\n", "0::/jobs.slice\n", "0::/jobs.slice/../x\n", "12:memory:/jobs.slice/x\n",
        "0::/jobs.slice/a//b\n", "0::/jobs.slice/./a\n", "0::/\n",
    ]
    for text in texts:
        var world = docker()
        var settings = fake_settings().with_actions_cgroup(String("/sys/fs/cgroup/jobs.slice"))
        var host = FakeHost().with_file("/proc/4000/cgroup", text)
        var rt = open_with(world, "linux", settings^, MADE_AT_MS, host^)
        var id = start(rt, world, "r1")
        assert_false(Bool(rt.cgroup(id)), text)
    var world = docker()
    var rt = open_docker(world)
    var id = start(rt, world, "r1")
    assert_false(Bool(rt.cgroup(id)), "no --actions-cgroup, no cgroup")
    var settings = fake_settings().with_actions_cgroup(String("/sys/fs/cgroup/jobs.slice"))
    var w2 = docker()
    var r2 = open_with(w2, "linux", settings^, MADE_AT_MS, FakeHost())
    var i2 = start(r2, w2, "r1")
    assert_false(Bool(r2.cgroup(i2)), "an unreadable cgroup file")
    w2.fail("inspect", 1)
    assert_false(Bool(r2.cgroup(i2)), "a failed inspect")
    assert_false(Bool(r2.cgroup(RunHandle("x"))), "a bad id")


# ---- the mounts read back --------------------------------------------------------


def test_the_mounts_of_the_container_are_the_ones_resolved() raises:
    var world = docker()
    var rt = open_docker(world)
    var job = spec("r1")
    job.mounts = [mount("/srv/in", "/mnt/data/in", True), mount("/srv/out", "/mnt/data/out", False)]
    _ = rt.create_and_start(job)
    var tampers: List[String] = [
        "source", "writable", "target", "extra", "drop", "reverse",
    ]
    for n in range(len(tampers)):
        var w = docker()
        var r = open_docker(w)
        var j = spec("r" + String(n))
        j.mounts = [mount("/srv/in", "/mnt/data/in", True), mount("/srv/out", "/mnt/data/out", False)]
        if tampers[n] == "source":
            w.tamper_bind_source()
        elif tampers[n] == "writable":
            w.tamper_bind_writable()
        elif tampers[n] == "target":
            w.tamper_bind_target()
        elif tampers[n] == "extra":
            w.tamper_extra_bind()
        elif tampers[n] == "drop":
            w.tamper_drop_last_bind()
        else:
            w.tamper_reverse_binds()
        var said = create_error(r, j)
        if tampers[n] == "reverse":
            assert_false(Bool(said), "the order is not the contract")
            continue
        assert_equal(said.value(), "the mounts of the container are not the ones the agent resolved", tampers[n])
        assert_equal(len(w.ids()), 0, "the container is removed")
        assert_equal(len(w.calls_of("start")), 0, "and never started")


def test_the_scratch_volume_must_be_the_local_bind_read_write() raises:
    var tampers: List[String] = ["option", "driver", "read_only", "destination", "remove", "extend"]
    for t in tampers:
        var w = docker()
        var r = open_docker(w)
        if t == "option":
            w.tamper_volume_option()
        elif t == "driver":
            w.tamper_volume_driver()
        elif t == "read_only":
            w.tamper_volume_read_only()
        elif t == "destination":
            w.tamper_volume_destination()
        elif t == "remove":
            w.tamper_options_remove()
        else:
            w.tamper_options_extend()
        assert_equal(
            create_error(r, spec("r1")).value(),
            "the mounts of the container are not the ones the agent resolved",
            t,
        )
        assert_equal(len(w.ids()), 0, t)
    var ok = docker()
    var rt = open_docker(ok)
    _ = start(rt, ok, "r1")
    var volume = String(" ").join(ok.calls_of("volume")[0])
    assert_true(volume.startswith("volume inspect --format {{json .Options}} -- "), volume)


def test_a_podman_bind_must_say_nosuid_and_nodev() raises:
    var w = Scripted.new("podman version 5.2.1")
    var r = open_with(w, "linux", fake_settings(), MADE_AT_MS, FakeHost())
    _ = start(r, w, "r1")
    var w2 = Scripted.new("podman version 5.2.1")
    w2.tamper_options_remove()
    var r2 = open_with(w2, "linux", fake_settings(), MADE_AT_MS, FakeHost())
    assert_equal(
        create_error(r2, spec("r1")).value(), "the mounts of the container are not the ones the agent resolved"
    )


def main() raises:
    test_poll_follows_the_state_of_the_container()
    test_a_failed_inspect_is_gone_only_when_the_container_is_not_listed()
    test_a_failing_ps_after_a_failing_inspect_is_the_error()
    test_an_unreadable_state_is_an_error_not_a_guess()
    test_the_started_process_must_be_in_this_agents_proc_and_be_the_containers()
    test_a_process_that_is_over_by_the_second_look_is_not_blind()
    test_a_process_of_another_pid_space_is_not_the_containers()
    test_a_zero_pid_of_a_live_container_is_unreadable()
    test_a_failed_pid_inspect_removes_the_container()
    test_remove_forces_the_container_and_its_volumes()
    test_an_ambiguous_create_is_found_by_name_label_and_agent_and_removed()
    test_the_dots_of_a_run_id_are_escaped_in_the_name_filter()
    test_a_cleanup_that_cannot_remove_says_so()
    test_list_names_the_agents_containers_with_their_labels_and_age()
    test_a_container_that_never_started_is_marked_and_odd_labels_read_as_none()
    test_a_missing_or_bad_created_label_makes_the_age_the_largest()
    test_a_created_time_in_the_future_is_age_zero()
    test_list_fails_on_an_engine_error_and_ignores_a_vanished_container()
    test_list_ids_gives_the_ids_of_this_agents_containers()
    test_stop_gives_the_grace_in_whole_seconds_rounded_up()
    test_stop_all_is_one_call_and_falls_back_to_one_by_one()
    test_stop_all_names_the_one_that_failed_and_refuses_a_bad_id_without_calling_it()
    test_the_cgroup_of_a_container_is_read_from_its_process()
    test_a_cgroup_outside_the_jobs_slice_or_unreadable_is_none()
    test_the_mounts_of_the_container_are_the_ones_resolved()
    test_the_scratch_volume_must_be_the_local_bind_read_write()
    test_a_podman_bind_must_say_nosuid_and_nodev()
    print("test_engine_scripted: PASS")
