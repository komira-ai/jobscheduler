# The lifecycle's parts, ported from the unit tests of crates/js-agent/src/lifecycle/machine/slots.rs,
# job.rs (`Retired`), silence.rs (`Contact`), taint.rs (`StateRoot`, `TaintState`) and events.rs: the
# slot table, the retired fences and their cap, the contact stamp, the state root's files, the taint's
# report and acknowledgement, the log line of each event, the state root's refusals (a marker past its
# size cap, a record that cannot be removed, too many owed records), and the suite harness's own
# reports (a failed scenario names every expectation, what is sent while disconnected is lost).
#
# Catches: a slot freed out of quarantine, a retired list past its cap or that forgets a fence it
# holds, a stamp that moves back, an unreadable marker taken for no taint, a held record read back
# under another job's name, an acknowledgement taken before the taint is on disk, and a log line that
# carries a line break.

from std.os import mkdir, remove
from std.os.path import exists, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_wire import Outcome, RunResult, StopReason, Taint
from js_agent_core.checks import CheckFinding, CheckHook, NoChecks
from js_agent_core.codes import cut_text, sort_strings
from js_agent_core.config import Capacity, MountError, MountRoots, ScratchRoot, remove_tree
from js_agent_core.contact import Contact, Watch
from js_agent_core.event import Event, EventKind, run_ids_of
from js_agent_core.exclusive import Quiet
from js_agent_core.job import Cause, Stage, outcome
from js_agent_core.retired import Fence, Retired, RETIRED_CAP
from js_agent_core.runtime import Exit
from js_agent_core.slots import Slots
from js_agent_core.state_root import HeldRecord, StateError, StateRoot
from js_agent_core.suite import Answer, Delivery, Flaw, Notes, SuiteAgent
from js_agent_core.taint import TaintState, taints_equal
from js_agent_core.worker import Handoff


def _root() raises -> StateRoot:
    return StateRoot.open(realpath(mkdtemp()))


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)



def _joined(words: List[String]) -> String:
    var out = String()
    for word in words:
        out += word
    return out

def test_slots_are_taken_lowest_first_and_a_quarantined_one_is_never_freed() raises:
    var slots = Slots(3)
    assert_equal(Int(slots.count()), 3)
    assert_equal(Int(slots.take().value()), 0)
    assert_true(slots.hold(2))
    assert_false(slots.hold(2))
    assert_false(slots.hold(9))
    assert_equal(Int(slots.take().value()), 1)
    assert_false(slots.has_room())
    assert_false(Bool(slots.take()))
    slots.quarantine(1)
    slots.release(1)
    assert_false(slots.is_free(1))
    slots.release(0)
    slots.release(9)
    slots.quarantine(9)
    assert_true(slots.is_free(0))
    assert_equal(len(slots.held()), 1)
    assert_equal(Int(slots.quarantined()[0]), 1)


def test_the_retired_fences_keep_the_newest_up_to_the_cap() raises:
    var retired = Retired()
    assert_true(retired.insert_with("job", "a1"))
    assert_false(retired.insert_with("job", "a1"))
    assert_true(retired.fenced("job", "a1"))
    assert_false(retired.fenced("job", "a2"))
    assert_true(retired.attempt_retired("job"))
    assert_false(retired.attempt_retired("other"))
    assert_true(retired.insert("other"))
    assert_true(retired.fenced("other", "any"))
    assert_false(retired.attempt_retired("other"))
    assert_true(Fence("x", None) != Fence("x", String("a")))
    assert_true(Fence("x", String("a")) != Fence("y", String("a")))
    assert_true(Fence("x", None) == Fence("x", None))
    for i in range(RETIRED_CAP):
        _ = retired.insert("j" + String(i))
    assert_equal(len(retired), RETIRED_CAP)
    assert_false(retired.fenced("job", "a1"), "the oldest fence went past the cap")
    var again = Retired(retired.fences())
    assert_equal(len(again), RETIRED_CAP)


def test_the_contact_stamp_never_moves_back_and_the_watch_counts_from_it() raises:
    var contact = Contact()
    assert_false(Bool(contact.last()))
    contact.heard(10)
    contact.heard(5)
    assert_equal(contact.last().value(), 10)
    contact.heard(UInt64.MAX)
    assert_equal(contact.last().value(), UInt64.MAX - 1)
    var fresh = Contact()
    var watch = Watch(100, fresh.copy(), 1000)
    assert_equal(watch.silent(500), 0)
    assert_false(Bool(watch.silenced(1099)))
    assert_equal(watch.silenced(1100).value(), 100)
    fresh.heard(1050)
    assert_false(Bool(watch.silenced(1100)), "a copy of the contact shares its stamp")


def test_the_taint_marker_reads_back_and_an_unreadable_one_is_a_taint() raises:
    var root = _root()
    assert_false(Bool(root.read_taint()))
    var taint = Taint("host-job", String("r1"), None)
    root.write_taint(taint)
    assert_true(taints_equal(root.read_taint().value(), taint))
    _write(root.path + "/taint.json", "{not json")
    assert_equal(root.read_taint().value().reason, "marker-unreadable")
    assert_false(taints_equal(Taint("a", None, None), Taint("b", None, None)))
    assert_false(taints_equal(Taint("a", String("r"), None), Taint("a", None, None)))
    assert_false(taints_equal(Taint("a", String("r"), None), Taint("a", String("s"), None)))
    assert_false(taints_equal(Taint("a", None, String("c")), Taint("a", None, String("d"))))


def test_a_taint_is_reported_once_on_disk_until_acknowledged() raises:
    var root = _root()
    var state = TaintState(root.copy())
    assert_false(state.is_tainted())
    state.ack(True)
    var events = List[Event]()
    state.seal(Taint("residue", String("r1"), String("process-as-job-user")), String("left"), events)
    state.seal(Taint("host-job", String("r2"), None), None, events)
    assert_equal(len(events), 1, "the first taint is kept")
    assert_equal(state.taint().value().reason, "residue")
    assert_equal(state.detail().value(), "left")
    assert_true(Bool(state.pending()))
    state.ack(False)
    assert_true(Bool(state.pending()))
    state.ack(True)
    assert_false(Bool(state.pending()))
    assert_true(state.is_tainted())
    var restarted = TaintState(root.copy())
    assert_true(Bool(restarted.pending()), "a restart reports the taint again")


def test_a_taint_that_cannot_be_written_is_held_in_memory_and_not_reported() raises:
    var root = _root()
    var state = TaintState(StateRoot(root.path + "/absent"))
    var events = List[Event]()
    var raised = False
    try:
        state.seal(Taint("host-job", None, None), None, events)
    except:
        raised = True
    assert_true(raised)
    assert_true(state.is_tainted())
    assert_false(Bool(state.pending()))
    assert_equal(len(events), 1)


def test_the_owed_records_are_listed_sorted_and_settled() raises:
    var root = _root()
    root.owe("b")
    root.owe("a")
    _write(root.path + "/.owed-c.1.tmp", "c")
    var owed = root.owed()
    assert_equal(len(owed), 2)
    assert_equal(owed[0], "a")
    assert_true(root.owed_complete("a"))
    _write(root.path + "/owed-b", "b-cut")
    assert_false(root.owed_complete("b"))
    assert_false(root.owed_complete("absent"))
    root.settle("a")
    root.settle("a")
    assert_equal(len(root.owed()), 1)
    var gone = StateRoot(root.path + "/absent")
    var raised = False
    try:
        _ = gone.owed()
    except:
        raised = True
    assert_true(raised)


def test_a_held_record_reads_back_and_a_bad_one_is_removed() raises:
    var root = _root()
    var unreadable = List[String]()
    assert_equal(len(root.read_held(unreadable)), 0)
    var result = RunResult("j1", "a1", Outcome.Failed, Int32(3), String("why"), None)
    root.write_held(HeldRecord(result.copy(), String("input-x"), True))
    root.write_held(HeldRecord(RunResult("j2", "a1", Outcome.Succeeded, Int32(0), None, None), None, False))
    _write(root.path + "/held/j3.json", "{}")
    _write(root.path + "/held/j4.txt", "{}")
    _write(root.path + "/held/.j5.json.1.tmp", "{}")
    _write(
        root.path + "/held/j6.json",
        HeldRecord(RunResult("other", "a1", Outcome.Succeeded, Int32(0), None, None), None, False).encode(),
    )
    _write(root.path + "/held/j7.json", '{"keyed":"run","result":{}}')
    var records = root.read_held(unreadable)
    assert_equal(len(records), 2)
    assert_equal(records[0].result.run_id, "j1")
    assert_equal(records[0].input_failure.value(), "input-x")
    assert_true(records[0].host_memory)
    assert_false(records[1].host_memory)
    assert_equal(len(unreadable), 4)
    assert_false(exists(root.path + "/held/j3.json"))
    assert_false(exists(root.path + "/held/.j5.json.1.tmp"))
    root.remove_held("j1")
    root.remove_held("j1")
    assert_equal(len(root.read_held(unreadable)), 1)


def test_the_retired_list_reads_back_and_an_unreadable_one_raises() raises:
    var root = _root()
    assert_equal(len(root.read_retired()), 0)
    var fences = List[Fence]()
    fences.append(Fence("j1", String("a1")))
    fences.append(Fence("j2", None))
    root.write_retired(fences)
    var back = root.read_retired()
    assert_equal(len(back), 2)
    assert_true(back[0] == fences[0])
    assert_true(back[1] == fences[1])
    _write(root.path + "/retired.json", "[]")
    var raised = False
    try:
        _ = root.read_retired()
    except:
        raised = True
    assert_true(raised)


def test_a_state_root_and_a_scratch_root_must_be_directories() raises:
    var raised = 0
    try:
        _ = StateRoot.open("/nonexistent-root-of-the-test")
    except:
        raised += 1
    try:
        _ = ScratchRoot.open("/nonexistent-root-of-the-test")
    except:
        raised += 1
    var roots = MountRoots()
    try:
        roots.add("x", "/nonexistent-root-of-the-test")
    except:
        raised += 1
    var dir = realpath(mkdtemp())
    roots.add("x", dir)
    try:
        roots.add("x", dir)
    except:
        raised += 1
    assert_equal(raised, 4)


def test_the_scratch_root_makes_removes_and_sweeps_run_directories() raises:
    var scratch = ScratchRoot.open(realpath(mkdtemp()))
    var dir = scratch.create("r1")
    _ = scratch.create("r1")
    _write(dir + "/file", "x")
    mkdir(dir + "/sub")
    _ = scratch.create("r2")
    _ = scratch.create("r3")
    scratch.remove("r1")
    scratch.remove("r1")
    assert_false(exists(scratch.of("r1")))
    var failed = scratch.sweep([String("r2")])
    assert_equal(len(failed), 0)
    assert_true(exists(scratch.of("r2")))
    assert_false(exists(scratch.of("r3")))
    assert_equal(len(ScratchRoot("/nonexistent-root-of-the-test").sweep(List[String]())), 0)


def test_how_a_job_ended_follows_the_cause_then_the_exit() raises:
    assert_true(outcome(Cause.TimedOut, Exit(0, False)).outcome == Outcome.TimedOut)
    assert_true(outcome(Cause.Stopped, None).outcome == Outcome.Killed)
    assert_true(outcome(None, None).outcome == Outcome.Failed)
    assert_false(Bool(outcome(None, None).exit_code))
    assert_true(outcome(None, Exit(137, True)).outcome == Outcome.OutOfMemory)
    assert_true(outcome(None, Exit(0, False)).outcome == Outcome.Succeeded)
    assert_equal(outcome(None, Exit(2, False)).exit_code.value(), 2)
    var names = List[String]()
    for stage in [Stage.Running, Stage.Removing, Stage.Scratch, Stage.Checks, Stage.Blocked, Stage.Freed]:
        names.append(String(stage))
    assert_equal(_joined(names), "runningremovingscratchchecksblockedfreed")
    assert_true(Stage.Running != Stage.Freed)
    assert_true(Cause.Stopped != Cause.Withdrawn)


def test_each_event_is_one_log_line() raises:
    var taint = Event.tainted(Taint("residue", String("r1"), String("c1")), String("left\nover"))
    assert_equal(taint.describe(), "tainted: residue (check c1, run r1): left over")
    assert_equal(Event.tainted(Taint("host-job", String("r1"), None), None).describe(), "tainted: host-job (check -, run r1)")
    assert_equal(Event.tainted(Taint("marker-unreadable", None, None), None).describe(), "tainted: marker-unreadable")
    assert_equal(Event.invalid(3, "invalid-job").describe(), "job: Invalid index=3 code=invalid-job")
    assert_equal(Event.refused("r1", "no-capacity", "full").describe(), "job: Refused run=r1 code=no-capacity: full")
    assert_equal(String(Event.started("r1")), "job: Started run=r1")
    assert_equal(Event.finding(String(), "owed-checked", "ran").describe(), "job: Finding code=owed-checked: ran")
    var kinds: List[Event] = [
        Event.adopted("a"),
        Event.started("a"),
        Event.refused("a", "c", "w"),
        Event.skipped("a", "full"),
        Event.invalid(0, "c"),
        Event.result_ready("a", None),
        Event.container_removed("a"),
        Event.scratch_removed("a"),
        Event.checks_passed("a"),
        Event.tainted(Taint("r", None, None), None),
        Event.stop_reasoned("a", StopReason.Replaced),
        Event.slot_freed("a"),
        Event.cleaned("a"),
        Event.finding("a", "c", "m"),
    ]
    var names = String()
    for event in kinds:
        names += String(event.kind) + ","
    assert_equal(
        names,
        "Adopted,Started,Refused,Skipped,Invalid,ResultReady,ContainerRemoved,ScratchRemoved,ChecksPassed,Tainted,StopReasoned,SlotFreed,Cleaned,Finding,",
    )
    assert_equal(len(run_ids_of(kinds, EventKind.Started)), 1)
    assert_true(EventKind.Started != EventKind.Adopted)


def test_the_small_values_write_their_names() raises:
    assert_equal(String(Quiet.ready()) + String(Quiet.busy()) + String(Quiet.unsafe("x")), "readybusyunsafe: x")
    assert_true(Quiet.ready() != Quiet.busy())
    assert_true(Quiet.ready().is_ready() and Quiet.busy().is_busy())
    assert_equal(String(Handoff.Taken) + String(Handoff.Full) + String(Handoff.Gone), "takenfullgone")
    assert_true(Handoff.Taken != Handoff.Full)
    var residue = CheckFinding.found_residue("process-as-job-user", "pid 7")
    var unchecked = CheckFinding.found_unchecked("processes-unreadable", "no /proc")
    assert_equal(String(residue), "process-as-job-user: pid 7")
    assert_equal(unchecked.message(), "the check could not run: no /proc")
    var none = NoChecks()
    assert_false(Bool(none.run("r")))
    assert_false(Bool(none.run_restored("r")))
    assert_false(none.checks_owed_at_start())
    var long = String()
    for _ in range(200):
        long += "é"
    assert_equal(CheckFinding.found_residue("c", long).detail.byte_length(), 256)
    assert_equal(cut_text("aé", 2), "a")
    assert_equal(cut_text("ab", 5), "ab")
    var words: List[String] = [String("d"), String("b"), String("c"), String("a"), String("e")]
    sort_strings(words)
    assert_equal(_joined(words), "abcde")
    assert_true(Capacity(1, 1, 0, [UInt32(2)]).offers_gpu(2))


def _block(path: String) raises:
    mkdir(path)
    _write(path + "/x", "x")


def test_the_state_root_refuses_what_it_cannot_read_or_remove() raises:
    var root = _root()
    var big = String()
    for _ in range(5000):
        big += "x"
    _write(root.path + "/taint.json", big)
    assert_equal(root.read_taint().value().reason, "marker-unreadable", "a marker past its size cap is a taint")
    _block(root.path + "/owed-r1")
    var raised = String()
    try:
        root.settle("r1")
    except e:
        raised = String(e)
    assert_true(raised.startswith("owed-r1: "), raised)
    mkdir(root.path + "/held")
    _block(root.path + "/held/j1.json")
    raised = String()
    try:
        root.remove_held("j1")
    except e:
        raised = String(e)
    assert_true(raised.startswith("held/j1.json: "), raised)
    var many = _root()
    for i in range(1025):
        _write(many.path + "/owed-r" + String(i), "r" + String(i))
    raised = String()
    try:
        _ = many.owed()
    except e:
        raised = String(e)
    assert_equal(raised, "more than 1024 records of owed checks")
    assert_equal(String(StateError("why")), "why")
    assert_equal(String(MountError("why")), "why")


def test_a_scenario_names_every_expectation_that_failed() raises:
    var notes = Notes()
    notes.expect(True, "kept")
    notes.expect(False, "first")
    notes.expect(False, "second")
    var text = String()
    try:
        notes.verdict()
    except e:
        text = String(e)
    assert_equal(text, "the scenario failed:\n  first\n  second")
    assert_equal(String(Answer.Unrecognised.name()), "Unrecognised")


def test_the_harness_loses_what_it_sends_while_disconnected() raises:
    var harness = SuiteAgent()
    assert_false(harness.whole_ready(), "a host held whole for no lease is not ready")
    _ = harness.start("a")
    harness.disconnect()
    assert_true(harness.start("b") == Delivery.Lost)
    assert_true(harness.start_flawed("c", Flaw.ReservedLabel) == Delivery.Lost)
    harness.reconnect()
    _ = harness.cancel("has space")
    var seen = harness.observed()
    assert_true(seen.is_running("a"))
    assert_equal(seen.launches_of("b"), 0)
    assert_false(seen.has_usage("a"), "a running job has no usage yet")
    assert_false(seen.has_finding("a"))
    assert_true(seen.is_refused("has space"), "a stop the reply's check refuses is reported refused")


def main() raises:
    test_slots_are_taken_lowest_first_and_a_quarantined_one_is_never_freed()
    test_the_retired_fences_keep_the_newest_up_to_the_cap()
    test_the_contact_stamp_never_moves_back_and_the_watch_counts_from_it()
    test_the_taint_marker_reads_back_and_an_unreadable_one_is_a_taint()
    test_a_taint_is_reported_once_on_disk_until_acknowledged()
    test_a_taint_that_cannot_be_written_is_held_in_memory_and_not_reported()
    test_the_owed_records_are_listed_sorted_and_settled()
    test_a_held_record_reads_back_and_a_bad_one_is_removed()
    test_the_retired_list_reads_back_and_an_unreadable_one_raises()
    test_a_state_root_and_a_scratch_root_must_be_directories()
    test_the_scratch_root_makes_removes_and_sweeps_run_directories()
    test_how_a_job_ended_follows_the_cause_then_the_exit()
    test_each_event_is_one_log_line()
    test_the_small_values_write_their_names()
    test_the_state_root_refuses_what_it_cannot_read_or_remove()
    test_a_scenario_names_every_expectation_that_failed()
    test_the_harness_loses_what_it_sends_while_disconnected()
    print("test_parts: PASS")
