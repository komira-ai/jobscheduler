# The lifecycle's failure and boundary paths, ported from the unit tests of
# crates/js-agent/src/lifecycle/machine/per_job.rs, cleanup.rs, silence.rs, listing.rs, exclusive.rs and
# held.rs: a wall time that runs out, a runtime that fails each call, a container gone with no exit, a
# state root that cannot be written, the silence bound, the listing's budget, the stops of jobs not held,
# the agent's own end and the whole node's readiness.
#
# Catches: a job run past its wall time, a failure of the runtime that loses the job or reports it
# twice, a result made without its usage after an exit, a slot freed before the owed record is written,
# a start taken past the silence bound, a listing that outgrows a heartbeat, an answered stop forgotten
# before the server records it, and a host called ready while tainted or found unclean.

from std.os import mkdir
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_wire import Ack, Command, HeartbeatReply, HeldState, JobResultAck, Outcome, StopReason
from js_agent_core.checks import CheckFinding
from js_agent_core.config import Config, remove_tree
from js_agent_core.contact import Contact
from js_agent_core.event import Event, EventKind, run_ids_of
from js_agent_core.exclusive import Quiet
from js_agent_core.restart import adopt
from js_agent_core.fake import FakeChecks, FakeLifecycle, FakeRuntime, fresh_config, job_start, reply_of
from js_agent_core.lifecycle import run_spec_of


def _boot(config: Config, fake: FakeRuntime, checks: FakeChecks, clock: ManualClock) raises -> FakeLifecycle:
    var events = List[Event]()
    return adopt(config.copy(), fake.copy(), checks.copy(), clock.copy(), events)


def _clock() -> ManualClock:
    return ManualClock(start_ns=UInt64(1) << 50)


def _codes(events: List[Event]) -> List[String]:
    var codes = List[String]()
    for event in events:
        if event.kind == EventKind.Finding:
            codes.append(event.code.copy())
    return codes^


def _count(list: List[String], value: String) -> Int:
    var n = 0
    for item in list:
        if item == value:
            n += 1
    return n


def _steps(mut life: FakeLifecycle, n: Int) -> List[Event]:
    var events = List[Event]()
    for _ in range(n):
        events.extend(life.step())
    return events^


def test_a_job_past_its_wall_time_is_stopped_and_timed_out() raises:
    var fake = FakeRuntime()
    var clock = _clock()
    var life = _boot(fresh_config(), fake, FakeChecks(), clock)
    var start = job_start("r1", "a")
    start.wall_ms = 1000
    _ = life.apply(reply_of(start^))
    _ = life.step()
    assert_true(life.held_jobs()[0].state == HeldState.Running)
    clock.advance_ns(1_000_000_000)
    _ = life.step()
    var result = life.held_jobs()[0].result.value().copy()
    assert_true(result.outcome == Outcome.TimedOut)
    assert_true(Bool(result.usage), "a job stopped for its wall time still reports its usage")


def test_a_failing_runtime_is_a_finding_once_and_the_job_is_kept() raises:
    var fake = FakeRuntime()
    var life = _boot(fresh_config(), fake, FakeChecks(), _clock())
    _ = life.apply(reply_of(job_start("r1", "a")))
    fake.fail_on("poll", "r1")
    var events = _steps(life, 3)
    assert_equal(_count(_codes(events), "poll-failed"), 1, "a failure repeated is reported once")
    assert_true(life.held_jobs()[0].state == HeldState.Running)
    fake.heal()
    fake.fail_on("stop", "r1")
    var stop = List[Command]()
    stop.append(Command.job_stop("r1"))
    events = life.apply(HeartbeatReply(commands=stop^))
    events.extend(_steps(life, 2))
    assert_equal(_count(_codes(events), "stop-failed"), 1)
    assert_true(life.held_jobs()[0].state == HeldState.Running)
    fake.heal()
    fake.fail_on("logs", "r1")
    events = life.step()
    assert_equal(_count(_codes(events), "logs-failed"), 1)
    assert_true(life.held_jobs()[0].result.value().outcome == Outcome.Killed)


def test_a_failed_create_holds_a_failed_to_start_result_and_frees_its_slot() raises:
    var fake = FakeRuntime()
    fake.fail_on("create", "r1")
    var life = _boot(fresh_config(), fake, FakeChecks(), _clock())
    var events = life.apply(reply_of(job_start("r1", "a")))
    assert_equal(_count(_codes(events), "start-failed"), 1)
    var result = life.held_jobs()[0].result.value().copy()
    assert_true(result.outcome == Outcome.FailedToStart)
    assert_equal(result.detail.value(), "runtime-failed")
    _ = life.step()
    assert_equal(len(life.busy_slots()), 0)


def test_a_scratch_that_cannot_be_made_fails_the_start() raises:
    var config = fresh_config()
    var scratch = config.scratch.path.copy()
    remove_tree(scratch)
    var life = _boot(config, FakeRuntime(), FakeChecks(), _clock())
    var events = life.apply(reply_of(job_start("r1", "a")))
    assert_equal(_count(_codes(events), "scratch-failed"), 1)
    assert_equal(life.held_jobs()[0].result.value().detail.value(), "scratch-failed")


def test_a_container_gone_with_no_exit_fails_without_a_status() raises:
    var fake = FakeRuntime()
    var life = _boot(fresh_config(), fake, FakeChecks(), _clock())
    _ = life.apply(reply_of(job_start("r1", "a")))
    assert_true(fake.vanish("r1"))
    _ = life.step()
    var result = life.held_jobs()[0].result.value().copy()
    assert_true(result.outcome == Outcome.Failed)
    assert_false(Bool(result.exit_code))
    assert_false(Bool(result.usage))


def test_a_state_root_that_cannot_be_written_holds_the_cleanup_and_says_so_once() raises:
    var config = fresh_config()
    var fake = FakeRuntime()
    var life = _boot(config, fake, FakeChecks(), _clock())
    _ = life.apply(reply_of(job_start("r1", "a")))
    remove_tree(config.state.path)
    _ = fake.exit("r1", 0)
    var events = _steps(life, 2)
    var codes = _codes(events)
    assert_equal(_count(codes, "owed-record-failed"), 1)
    assert_equal(_count(codes, "held-record-failed"), 1)
    assert_equal(fake.alive(), 1, "no cleanup step runs before the owed record is written")
    mkdir(config.state.path)
    events = _steps(life, 1)
    assert_equal(fake.alive(), 0)
    assert_equal(len(life.busy_slots()), 0)


def test_a_start_past_the_silence_bound_is_refused_and_a_running_job_kept() raises:
    var fake = FakeRuntime()
    var clock = _clock()
    var life = _boot(fresh_config(), fake, FakeChecks(), clock)
    var contact = Contact()
    life.stop_on_silence(1000, contact.copy())
    _ = life.apply(reply_of(job_start("r1", "a")))
    clock.advance_ns(2_000_000_000)
    var events = life.apply(reply_of(job_start("r2", "a")))
    assert_equal(events[0].code, "silence-stop")
    assert_true(life.held_jobs()[0].state == HeldState.Running)
    contact.heard(life.now_ms())
    events = life.apply(reply_of(job_start("r3", "a")))
    assert_equal(len(run_ids_of(events, EventKind.Started)), 1, "a server heard again ends the silence")


def test_a_start_the_listing_has_no_room_for_is_skipped() raises:
    var life = _boot(fresh_config(), FakeRuntime(), FakeChecks(), _clock())
    var commands = List[Command]()
    var id = String()
    for _ in range(120):
        id += "j"
    for i in range(400):
        commands.append(Command.job_start(job_start(String(i) + id, "a")))
    var events = life.apply(HeartbeatReply(commands=commands^))
    var skipped = run_ids_of(events, EventKind.Skipped)
    assert_true(len(skipped) > 0, "a start past the budget is skipped")
    assert_equal(len(life.held_jobs()) + len(skipped), 400)
    assert_equal(events[len(events) - 1].code, "full")


def test_the_stops_of_jobs_not_held_are_answered_until_recorded() raises:
    var life = _boot(fresh_config(), FakeRuntime(), FakeChecks(), _clock())
    var stops = List[Command]()
    for i in range(100):
        stops.append(Command.job_stop("gone" + String(i), StopReason.Replaced))
    var events = life.apply(HeartbeatReply(commands=stops^))
    assert_equal(len(run_ids_of(events, EventKind.StopReasoned)), 100)
    var answered = life.retired_jobs()
    assert_equal(len(answered), 96, "the answered list keeps the newest")
    assert_equal(answered[0], "gone4")
    var again = List[Command]()
    again.append(Command.job_stop("gone99"))
    _ = life.apply(HeartbeatReply(commands=again^))
    assert_equal(len(life.retired_jobs()), 96)
    var acks = List[String]()
    acks.append("gone99")
    _ = life.apply(HeartbeatReply(retired_acks=acks^))
    assert_equal(len(life.retired_jobs()), 95)
    _ = life.apply(reply_of(job_start("gone99", "a")))
    assert_equal(len(life.held_jobs()), 0, "a job stopped unheld is retired for every allocation")


def test_a_replaced_stop_of_a_job_with_a_retired_attempt_keeps_its_other_allocations() raises:
    var fake = FakeRuntime()
    var life = _boot(fresh_config(), fake, FakeChecks(), _clock())
    _ = life.apply(reply_of(job_start("j", "a1")))
    var stop = List[Command]()
    stop.append(Command.job_stop("j", StopReason.Replaced))
    var events = life.apply(HeartbeatReply(commands=stop^))
    assert_equal(len(run_ids_of(events, EventKind.StopReasoned)), 1)
    _ = _steps(life, 2)
    var acks = List[JobResultAck]()
    acks.append(JobResultAck("j", Ack.Accepted))
    _ = life.apply(HeartbeatReply(job_acks=acks^))
    var replaced = List[Command]()
    replaced.append(Command.job_stop("j", StopReason.Replaced))
    _ = life.apply(HeartbeatReply(commands=replaced^))
    _ = life.apply(reply_of(job_start("j", "a2")))
    assert_equal(fake.launches("j"), 2, "a replaced stop leaves the new allocation free to run")


def test_the_agents_own_end_stops_every_job_with_host_stop() raises:
    var fake = FakeRuntime()
    var life = _boot(fresh_config(), fake, FakeChecks(), _clock())
    _ = life.apply(reply_of(job_start("r1", "a")))
    var events = life.stop_for_host()
    events.extend(life.stop_for_host())
    assert_equal(_count(_codes(events), "host-stop"), 1)
    _ = life.step()
    assert_equal(life.held_jobs()[0].result.value().detail.value(), "host-stop")


def test_the_whole_node_is_ready_only_when_quiet_and_clean() raises:
    var checks = FakeChecks()
    var life = _boot(fresh_config(), FakeRuntime(), checks, _clock())
    var events = List[Event]()
    assert_true(life.prepare("whole", events) == Quiet.busy(), "a host held for no lease is busy")
    _ = life.apply_commands(HeartbeatReply(exclusive=String("whole")))
    assert_false(Bool(life.exclusive()), "a dispatch poll does not hold the host")
    _ = life.apply(HeartbeatReply(exclusive=String("whole")))
    _ = life.apply(HeartbeatReply(exclusive=String("whole")))
    assert_equal(life.exclusive().value(), "whole")
    checks.find("whole", CheckFinding.found_residue("process-as-job-user", "pid 3"))
    var quiet = life.prepare("whole", events)
    assert_equal(String(quiet), "unsafe: pid 3")
    assert_true(life.is_tainted())
    assert_equal(life.taint_detail().value(), "pid 3")
    assert_equal(String(life.prepare("whole", events)), "unsafe: this host is tainted (residue)")
    _ = life.apply(HeartbeatReply())
    assert_false(Bool(life.exclusive()))
    assert_false(life.adopted())


def test_a_run_taken_over_at_a_restart_keeps_its_whole_node_lease_adopted() raises:
    var config = fresh_config()
    var fake = FakeRuntime()
    var checks = FakeChecks()
    var first = _boot(config, fake, checks, _clock())
    _ = first.apply(reply_of(job_start("r1", "whole")))
    var life = _boot(config, fake, checks, _clock())
    assert_equal(len(life.held_jobs()), 1, "the run is taken over")
    assert_false(life.adopted(), "no reply named the lease yet")
    checks.find("whole", CheckFinding.found_residue("process-as-job-user", "pid 3"))
    _ = life.apply(HeartbeatReply(exclusive=String("whole")))
    assert_equal(life.exclusive().value(), "whole")
    assert_true(life.adopted(), "the reply that names the lease of a run taken over keeps it adopted")
    var events = List[Event]()
    assert_true(life.prepare("whole", events) == Quiet.ready(), "a lease taken over is ready while its run is held")
    assert_false(life.is_tainted(), "the checks did not run")
    _ = life.apply(HeartbeatReply(exclusive=String("whole")))
    assert_true(life.adopted(), "a later reply naming the same lease keeps it adopted")
    _ = life.apply(HeartbeatReply())
    assert_false(life.adopted(), "a reply with no lease ends the hold")
    _ = life.apply(HeartbeatReply(exclusive=String("whole")))
    assert_false(life.adopted(), "the restart's leases are taken by the first reply that names a lease")


def test_a_check_finding_blocks_the_run_and_quarantines_its_slot() raises:
    var fake = FakeRuntime()
    var checks = FakeChecks()
    var life = _boot(fresh_config(), fake, checks, _clock())
    _ = life.apply(reply_of(job_start("r1", "a")))
    checks.find("r1", CheckFinding.found_unchecked("processes-unreadable", "no proc"))
    _ = fake.exit("r1", 0)
    _ = life.step()
    assert_equal(life.blocked()[0], "r1")
    assert_equal(len(life.quarantined_slots()), 1)
    assert_equal(life.pending_taint().value().reason, "unchecked")


def test_an_unknown_verdict_keeps_the_result_and_a_known_one_frees_the_job() raises:
    var fake = FakeRuntime()
    var life = _boot(fresh_config(), fake, FakeChecks(), _clock())
    _ = life.apply(reply_of(job_start("r1", "a")))
    _ = fake.exit("r1", 0)
    _ = life.step()
    var unknown = List[JobResultAck]()
    unknown.append(JobResultAck("r1", Ack.Unknown))
    _ = life.apply(HeartbeatReply(job_acks=unknown^))
    assert_equal(len(life.held_jobs()), 1)
    var stale = List[JobResultAck]()
    stale.append(JobResultAck("r1", Ack.Stale))
    _ = life.apply(HeartbeatReply(job_acks=stale^))
    assert_equal(len(life.held_jobs()), 0)
    _ = life.apply(reply_of(job_start("r1", "a")))
    assert_equal(fake.launches("r1"), 1, "a job that left the listing is retired with its allocation")


def test_a_run_spec_started_directly_follows_the_same_rules() raises:
    var fake = FakeRuntime()
    var life = _boot(fresh_config(), fake, FakeChecks(), _clock())
    var spec = job_start("r1", "a")
    var events = life.start_spec(run_spec_of(spec))
    assert_equal(len(run_ids_of(events, EventKind.Started)), 1)
    events = life.start_spec(run_spec_of(spec))
    assert_equal(len(events), 0, "a held run is not started twice")


def main() raises:
    test_a_job_past_its_wall_time_is_stopped_and_timed_out()
    test_a_failing_runtime_is_a_finding_once_and_the_job_is_kept()
    test_a_failed_create_holds_a_failed_to_start_result_and_frees_its_slot()
    test_a_scratch_that_cannot_be_made_fails_the_start()
    test_a_container_gone_with_no_exit_fails_without_a_status()
    test_a_state_root_that_cannot_be_written_holds_the_cleanup_and_says_so_once()
    test_a_start_past_the_silence_bound_is_refused_and_a_running_job_kept()
    test_a_start_the_listing_has_no_room_for_is_skipped()
    test_the_stops_of_jobs_not_held_are_answered_until_recorded()
    test_a_replaced_stop_of_a_job_with_a_retired_attempt_keeps_its_other_allocations()
    test_the_agents_own_end_stops_every_job_with_host_stop()
    test_the_whole_node_is_ready_only_when_quiet_and_clean()
    test_a_run_taken_over_at_a_restart_keeps_its_whole_node_lease_adopted()
    test_a_check_finding_blocks_the_run_and_quarantines_its_slot()
    test_an_unknown_verdict_keeps_the_result_and_a_known_one_frees_the_job()
    test_a_run_spec_started_directly_follows_the_same_rules()
    print("test_lifecycle_paths: PASS")
