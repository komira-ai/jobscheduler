# The lifecycle's rules, driven over `CliRuntime` and the scripted engine instead of the in-memory fake,
# ported from crates/js-agent/tests/agent/cli_runtime/lifecycle.rs: the same jobs, the same results, the same
# order of cleanup.
#
# Not ported: the job's files (`RunFile`) and `env`; the Rust `World` over `NoChecks` (here
# `js_agent_core.fake.FakeChecks`).
#
# Catches: a job that runs but is never removed, a container left after its result, a stop that does not reach
# the engine, a wall limit that is not enforced over the engine, a container removed from outside that is not a
# failed job, a create or start that fails and leaves a container or a booked slot, a GPU job started on macOS,
# a restart that gives every adopted job a fresh wall limit or adopts another agent's container, and a
# container a killed create left being adopted.

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_agent_core.event import Event, EventKind
from js_agent_core.fake import FakeChecks, fresh_config, job_start, reply_of
from js_agent_core.job import Stage
from js_agent_core.lifecycle import Lifecycle
from js_agent_core.restart import adopt
from js_wire import Command, HeldJob, HeartbeatReply, HeldState, Outcome
from js_agent_engine.fake import (
    EngineRuntime,
    FakeHost,
    HOST,
    Scripted,
    docker,
    open_clocked,
)

comptime Life = Lifecycle[EngineRuntime, FakeChecks, ManualClock]


struct World(Movable):
    var life: Life
    var docker: Scripted
    var clock: ManualClock

    def __init__(out self, os: String) raises:
        self.docker = docker()
        self.clock = ManualClock(start_ns=UInt64(1) << 50)
        var config = fresh_config()
        var events = List[Event]()
        var rt = open_clocked(self.docker, os, self.clock, FakeHost())
        self.life = adopt(config^, rt^, FakeChecks(), self.clock.copy(), events)


struct _Free:
    var cpu_millis: UInt32

    def __init__(out self, cpu_millis: UInt32):
        self.cpu_millis = cpu_millis


def _free(life: Life) -> _Free:
    """What is still free to book of the offered CPU: the offer less what the
    jobs whose slot is not freed and the stuck containers booked."""
    var used = UInt64(0)
    for job in life.jobs:
        if job.stage != Stage.Freed:
            used += job.booking.cpu_millis
    for stuck in life.stuck:
        used += stuck.booking.cpu_millis
    var offered = life.config.capacity.cpu_millis
    if used > offered:
        return _Free(0)
    return _Free(UInt32(offered - used))


def _results(life: Life) -> List[HeldJob]:
    """The jobs that hold a result: a job still running is listed by a heartbeat
    but has none."""
    var out = List[HeldJob]()
    for job in life.held_jobs():
        if job.result:
            out.append(job.copy())
    return out^


def _kinds(events: List[Event], kind: EventKind) -> Int:
    var n = 0
    for e in events:
        if e.kind == kind:
            n += 1
    return n


def _codes(events: List[Event]) -> List[String]:
    var codes = List[String]()
    for e in events:
        if e.kind == EventKind.Finding:
            codes.append(e.code.copy())
    return codes^


def _has(list: List[String], value: String) -> Bool:
    for item in list:
        if item == value:
            return True
    return False


def test_a_job_runs_to_its_result_and_is_cleaned_up() raises:
    var w = World("linux")
    var events = w.life.apply(reply_of(job_start("r1", "a")))
    assert_equal(_kinds(events, EventKind.Started), 1)
    assert_equal(_free(w.life).cpu_millis, UInt32(3000))
    var args = w.docker.calls_of("create")[0].copy()
    assert_true(_has(args, "jobscheduler.dev/run-id=r1"))
    assert_true(_has(args, "jobscheduler.dev/agent=" + String(HOST)))
    assert_equal(len(w.life.step()), 0, "it runs")
    assert_true(w.docker.exit_run("r1", 0))
    _ = w.life.step()
    var held = w.life.held_jobs()
    assert_equal(len(held), 1)
    assert_true(held[0].result.value().outcome == Outcome.Succeeded)
    assert_equal(len(w.docker.calls_of("logs")), 1)
    assert_equal(len(w.docker.ids()), 0, "the container was removed")
    assert_equal(_free(w.life).cpu_millis, UInt32(4000))


def test_a_stop_and_the_wall_limit_stop_the_container() raises:
    var w = World("linux")
    var short = job_start("r1", "a")
    short.wall_ms = 1000
    _ = w.life.apply(reply_of(short^))
    _ = w.life.apply(reply_of(job_start("r2", "b")))
    var stop = List[Command]()
    stop.append(Command.job_stop("r2"))
    _ = w.life.apply(HeartbeatReply(commands=stop^))
    w.clock.advance_ns(1_000_000_000)
    _ = w.life.step()
    _ = w.life.step()
    var outcomes = List[Outcome]()
    for h in w.life.held_jobs():
        outcomes.append(h.result.value().outcome)
    assert_equal(len(outcomes), 2)
    var killed = 0
    var timed_out = 0
    for o in outcomes:
        if o == Outcome.Killed:
            killed += 1
        if o == Outcome.TimedOut:
            timed_out += 1
    assert_equal(killed, 1)
    assert_equal(timed_out, 1)
    assert_equal(len(w.docker.calls_of("stop")), 2)
    for call in w.docker.calls_of("stop"):
        assert_equal(call[0], "stop")
        assert_equal(call[1], "--time")
        assert_equal(call[2], "1")
    assert_equal(len(w.docker.ids()), 0)
    assert_equal(_free(w.life).cpu_millis, UInt32(4000))


def test_a_container_removed_from_outside_ends_its_job() raises:
    var w = World("linux")
    _ = w.life.apply(reply_of(job_start("r1", "a")))
    assert_true(w.docker.vanish_run("r1"))
    _ = w.life.step()
    var result = w.life.held_jobs()[0].result.value().copy()
    assert_true(result.outcome == Outcome.Failed)
    assert_false(Bool(result.exit_code))
    assert_equal(_free(w.life).cpu_millis, UInt32(4000))


def test_a_failed_create_or_start_leaves_nothing() raises:
    var w = World("linux")
    w.docker.fail("create", 1)
    w.docker.fail("start", 1)
    var first = w.life.apply(reply_of(job_start("c1", "a")))
    assert_equal(_kinds(first, EventKind.Started), 0)
    _ = w.life.apply(reply_of(job_start("s1", "b")))
    var details = List[String]()
    for h in w.life.held_jobs():
        var result = h.result.value().copy()
        assert_true(result.outcome == Outcome.FailedToStart)
        details.append(result.detail.value())
    assert_equal(len(details), 2)
    for d in details:
        assert_equal(d, "runtime-failed")
    assert_equal(len(w.docker.ids()), 0)
    _ = w.life.step()
    assert_equal(_free(w.life).cpu_millis, UInt32(4000), "freed by the cleanup")


def test_a_gpu_limit_on_macos_is_failed_to_start_with_a_code() raises:
    var mac = World("macos")
    var gpu = job_start("g1", "a")
    gpu.booked.gpu_indices = [UInt32(0)]
    var spec_events = mac.life.apply(reply_of(gpu.copy()))
    assert_equal(_kinds(spec_events, EventKind.Started), 0)
    var result = mac.life.held_jobs()[0].result.value().copy()
    assert_true(result.outcome == Outcome.FailedToStart)
    assert_equal(result.detail.value(), "gpu-unsupported")
    assert_equal(len(mac.docker.calls_of("create")), 0)
    assert_equal(len(mac.docker.calls_of("start")), 0)
    assert_equal(_free(mac.life).cpu_millis, UInt32(4000))
    assert_equal(_kinds(mac.life.apply(reply_of(job_start("c1", "b"))), EventKind.Started), 1)


def test_a_restart_adopts_its_own_containers_with_their_age() raises:
    var w = World("linux")
    var short = job_start("r1", "a")
    short.wall_ms = 60_000
    _ = w.life.apply(reply_of(short^))
    w.docker.leak_other_agent("theirs")
    w.clock.advance_ns(30_000_000_000)
    var events = List[Event]()
    var rt = open_clocked(w.docker, "linux", w.clock, FakeHost())
    var life = adopt(fresh_config(), rt^, FakeChecks(), w.clock.copy(), events)
    assert_equal(_kinds(events, EventKind.Adopted), 1)
    assert_equal(_free(life).cpu_millis, UInt32(3000))
    assert_equal(len(life.step()), 0)
    w.clock.advance_ns(29_000_000_000)
    _ = life.step()
    assert_equal(len(_results(life)), 0, "29 seconds on, 59 of the minute are used: still running")
    w.clock.advance_ns(2_000_000_000)
    _ = life.step()
    var held = _results(life)
    assert_equal(len(held), 1)
    assert_true(held[0].result.value().outcome == Outcome.TimedOut)
    assert_equal(held[0].job_id, "r1")
    assert_equal(len(w.docker.ids()), 1, "another agent's container is left alone")


def test_a_restart_does_not_adopt_what_a_killed_create_left() raises:
    var w = World("linux")
    w.docker.ambiguous_create_fails()
    w.docker.fail("rm", 1)
    _ = w.life.apply(reply_of(job_start("r1", "a")))
    assert_true(w.life.held_jobs()[0].result.value().outcome == Outcome.FailedToStart)
    assert_equal(len(w.docker.ids()), 1, "the cleanup failed too")
    var events = List[Event]()
    var rt = open_clocked(w.docker, "linux", w.clock, FakeHost())
    var life = adopt(fresh_config(), rt^, FakeChecks(), w.clock.copy(), events)
    assert_true(_has(_codes(events), "unadoptable-container"))
    assert_equal(len(w.docker.ids()), 0, "the orphan was removed")
    assert_equal(_free(life).cpu_millis, UInt32(4000), "nothing is booked for it")


def main() raises:
    test_a_job_runs_to_its_result_and_is_cleaned_up()
    test_a_stop_and_the_wall_limit_stop_the_container()
    test_a_container_removed_from_outside_ends_its_job()
    test_a_failed_create_or_start_leaves_nothing()
    test_a_gpu_limit_on_macos_is_failed_to_start_with_a_code()
    test_a_restart_adopts_its_own_containers_with_their_age()
    test_a_restart_does_not_adopt_what_a_killed_create_left()
    print("test_engine_lifecycle: PASS")
