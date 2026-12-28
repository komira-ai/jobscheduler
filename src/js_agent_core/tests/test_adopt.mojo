# A restarted lifecycle over what an earlier process left, ported from the adoption tests of
# crates/js-agent/src/lifecycle/machine/adopt.rs, owed.rs and held.rs: the containers keyed by job are
# taken over, exited ones first; any other is stopped and removed (or kept, booked and quarantined
# when it cannot be removed); the owed post-job checks run or taint; the unacknowledged results are
# held again.
#
# Catches: an adopted run launched again, a container of an older release or with unreadable labels
# taken over, two containers claiming one GPU both held, more containers or held results kept than a
# heartbeat's listing holds, a container that could not be removed forgotten (its slot reused), a
# host-job container taken over without the taint, owed checks skipped at the start, and an
# unacknowledged result lost through a restart.

from std.os import listdir
from std.os.path import exists, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_types import TextMap
from js_wire import HeldState, Isolation, Outcome, RunResult
from js_agent_core.adopt import gpus_label, read_labels, run_labels
from js_agent_core.checks import CheckFinding
from js_agent_core.config import Capacity, Config, ScratchRoot
from js_agent_core.event import Event, EventKind, run_ids_of
from js_agent_core.restart import adopt
from js_agent_core.fake import FakeChecks, FakeLifecycle, FakeRuntime, fresh_config, job_start, reply_of
from js_agent_core.job import Booking
from js_agent_core.runtime import Found, LABEL_CPU_MILLIS, LABEL_DISK_BYTES, LABEL_GPUS, LABEL_KEYING, LABEL_RUN, LABEL_SLOT, RunHandle
from js_agent_core.state_root import HeldRecord, StateRoot


def _labels(run: String, slot: UInt32) -> TextMap:
    return run_labels(TextMap(), run, "lease-" + run, Booking(1000, UInt64(1) << 30, 0, List[UInt32]()), slot, 60_000, Isolation.Contained)


def _adopt(config: Config, fake: FakeRuntime, checks: FakeChecks, mut events: List[Event]) raises -> FakeLifecycle:
    return adopt(config.copy(), fake.copy(), checks.copy(), ManualClock(start_ns=UInt64(1) << 50), events)


def _codes(events: List[Event]) -> List[String]:
    var codes = List[String]()
    for event in events:
        if event.kind == EventKind.Finding:
            codes.append(event.code.copy())
    return codes^


def _has(list: List[String], value: String) -> Bool:
    for item in list:
        if item == value:
            return True
    return False


def test_the_containers_keyed_by_job_are_taken_over_exited_first() raises:
    var fake = FakeRuntime()
    fake.plant(_labels("running", 0), "running", False)
    fake.plant(_labels("ended", 1), "ended", True)
    var events = List[Event]()
    var life = _adopt(fresh_config(), fake, FakeChecks(), events)
    var held = life.held_jobs()
    assert_equal(len(held), 2)
    assert_equal(held[0].job_id, "ended", "an exited container is taken first")
    assert_equal(len(run_ids_of(events, EventKind.Adopted)), 2)
    assert_equal(len(life.busy_slots()), 2)
    assert_false(life.is_tainted())
    _ = life.step()
    held = life.held_jobs()
    assert_true(held[0].state == HeldState.ExitedUnacked)
    assert_true(held[0].result.value().outcome == Outcome.Succeeded)
    assert_equal(fake.launches("running"), 0, "an adopted run is not launched again")


def test_a_container_that_cannot_be_taken_over_is_stopped_and_removed() raises:
    var fake = FakeRuntime()
    fake.plant(_labels("unstarted", 0), "unstarted", False, True)
    var old = _labels("old", 1)
    _ = old.remove(String(LABEL_KEYING))
    fake.plant(old^, "old", False)
    var bad = _labels("bad", 2)
    _ = bad.insert(String(LABEL_CPU_MILLIS), "lots")
    fake.plant(bad^, "bad", False)
    fake.plant(_labels("first", 3), "first", True)
    fake.plant(_labels("slot", 3), "slot", False)
    var gpu = _labels("gpu", 5)
    _ = gpu.insert(String(LABEL_GPUS), "7")
    fake.plant(gpu^, "gpu", False)
    var events = List[Event]()
    var life = _adopt(fresh_config(), fake, FakeChecks(), events)
    assert_equal(len(life.held_jobs()), 1)
    assert_equal(life.held_jobs()[0].job_id, "first")
    var codes = _codes(events)
    var evicted = 0
    for code in codes:
        if code == "unadoptable-container":
            evicted += 1
    assert_equal(evicted, 5)
    assert_equal(fake.alive(), 1)
    assert_false(life.is_tainted(), "removing a contained run's container leaves the host untainted")


def test_a_container_that_cannot_be_removed_stays_booked_and_its_slot_quarantined() raises:
    var fake = FakeRuntime()
    var old = _labels("old", 2)
    _ = old.remove(String(LABEL_KEYING))
    fake.plant(old^, "old", False)
    fake.stick("old")
    var events = List[Event]()
    var life = _adopt(fresh_config(), fake, FakeChecks(), events)
    assert_true(_has(_codes(events), "unadoptable-container-kept"))
    assert_equal(Int(life.quarantined_slots()[0]), 2)
    assert_equal(life.pending_taint().value().reason, "cleanup-failed")
    assert_equal(len(life.stuck), 1)
    var bare = TextMap()
    _ = bare.insert("other", "x")
    var unlabelled = FakeRuntime()
    unlabelled.plant(bare^, "bare", False)
    unlabelled.stick("bare")
    var again = List[Event]()
    var whole = _adopt(fresh_config(), unlabelled, FakeChecks(), again)
    assert_equal(whole.stuck[0].booking.cpu_millis, 4000, "a container whose labels do not read books the whole offer")


def test_a_host_job_container_is_taken_over_with_the_taint() raises:
    var fake = FakeRuntime()
    var host = run_labels(TextMap(), "host", "lease-host", Booking(1000, 1, 0, List[UInt32]()), 0, 60_000, Isolation.Host)
    fake.plant(host^, "host", False)
    var events = List[Event]()
    var life = _adopt(fresh_config(), fake, FakeChecks(), events)
    assert_equal(len(life.held_jobs()), 1)
    assert_equal(life.pending_taint().value().reason, "host-job")


def test_a_runtime_that_cannot_list_its_containers_ends_the_start() raises:
    var fake = FakeRuntime()
    fake.fail_on("list", "")
    var events = List[Event]()
    var raised = False
    try:
        _ = _adopt(fresh_config(), fake, FakeChecks(), events)
    except:
        raised = True
    assert_true(raised)


def test_the_labels_say_what_a_container_booked() raises:
    var labels = _labels("r1", 3)
    _ = labels.insert(String(LABEL_GPUS), "1,,2")
    var read = read_labels(Found(RunHandle("c-r1"), labels.copy(), 0, False)).value().copy()
    assert_equal(read.run_id, "r1")
    assert_equal(read.lease_id, "lease-r1")
    assert_equal(len(read.booking.gpus), 2)
    assert_equal(Int(read.slot.value()), 3)
    assert_equal(gpus_label([UInt32(1), UInt32(2)]), "1,2")
    var twice = labels.copy()
    _ = twice.insert(String(LABEL_GPUS), "1,1")
    assert_false(Bool(read_labels(Found(RunHandle("c"), twice^, 0, False))))
    var disk = labels.copy()
    _ = disk.insert(String(LABEL_DISK_BYTES), "-1")
    assert_false(Bool(read_labels(Found(RunHandle("c"), disk^, 0, False))))
    var badrun = labels.copy()
    _ = badrun.insert(String(LABEL_RUN), "has space")
    assert_false(Bool(read_labels(Found(RunHandle("c"), badrun^, 0, False))), "a run id the wire would refuse does not read")
    var slot = labels.copy()
    _ = slot.insert(String(LABEL_SLOT), "99999999")
    assert_false(Bool(read_labels(Found(RunHandle("c"), slot^, 0, False))))
    var nodisk = labels.copy()
    _ = nodisk.remove(String(LABEL_DISK_BYTES))
    _ = nodisk.remove(String(LABEL_SLOT))
    var bare = read_labels(Found(RunHandle("c"), nodisk^, 0, False)).value().copy()
    assert_equal(bare.booking.disk_bytes, 0)
    assert_false(Bool(bare.slot))
    var huge = labels.copy()
    _ = huge.insert(String(LABEL_CPU_MILLIS), "99999999999999999999")
    assert_false(Bool(read_labels(Found(RunHandle("c"), huge^, 0, False))))
    var long = labels.copy()
    _ = long.insert(String(LABEL_CPU_MILLIS), "123456789012345678901")
    assert_false(Bool(read_labels(Found(RunHandle("c"), long^, 0, False))))
    var bigpu = labels.copy()
    _ = bigpu.insert(String(LABEL_GPUS), "4294967296")
    assert_false(Bool(read_labels(Found(RunHandle("c"), bigpu^, 0, False))))
    var empty = labels.copy()
    _ = empty.insert(String(LABEL_CPU_MILLIS), "")
    assert_false(Bool(read_labels(Found(RunHandle("c"), empty^, 0, False))))


def test_the_owed_checks_of_an_earlier_process_run_at_the_start() raises:
    var config = fresh_config()
    config.state.owe("gone")
    var events = List[Event]()
    var life = _adopt(config, FakeRuntime(), FakeChecks(), events)
    assert_true(_has(_codes(events), "owed-checked"))
    assert_false(life.is_tainted())
    assert_equal(len(config.state.owed()), 0, "the records of checks that passed are removed")


def test_owed_checks_that_cannot_run_or_find_something_taint_the_host() raises:
    var refusing = FakeChecks()
    refusing.run_no_owed()
    var config = fresh_config()
    config.state.owe("gone")
    var events = List[Event]()
    var life = _adopt(config, FakeRuntime(), refusing, events)
    assert_equal(life.pending_taint().value().reason, "check-owed")
    var finding = FakeChecks()
    finding.find_restored(CheckFinding.found_residue("process-as-job-user", "pid 9"))
    var second = fresh_config()
    second.state.owe("gone")
    life = _adopt(second, FakeRuntime(), finding, events)
    assert_equal(life.pending_taint().value().check.value(), "process-as-job-user")
    var cut = fresh_config()
    cut.state.owe("gone")
    with open(cut.state.path + "/owed-gone", "w") as f:
        f.write("go")
    life = _adopt(cut, FakeRuntime(), FakeChecks(), events)
    assert_equal(life.pending_taint().value().check.value(), "owed-record-incomplete")


def test_an_owed_run_whose_scratch_is_still_there_taints_the_host() raises:
    var fake = FakeRuntime()
    var old = _labels("kept", 0)
    _ = old.remove(String(LABEL_KEYING))
    fake.plant(old^, "kept", False)
    fake.stick("kept")
    var config = fresh_config()
    config.state.owe("kept")
    _ = config.scratch.create("kept")
    var events = List[Event]()
    var life = _adopt(config, fake, FakeChecks(), events)
    assert_equal(life.pending_taint().value().reason, "cleanup-failed")
    assert_true(exists(config.scratch.of("kept")), "the scratch of a container still on the host is kept")


def test_a_state_root_that_is_gone_taints_the_host_in_memory() raises:
    var config = fresh_config()
    config.state = StateRoot(config.state.path + "/absent")
    var events = List[Event]()
    var life = _adopt(config, FakeRuntime(), FakeChecks(), events)
    assert_true(life.is_tainted())
    assert_false(Bool(life.pending_taint()), "a taint that is not on disk is not reported")
    assert_true(_has(_codes(events), "taint-write-failed"))


def test_the_unacknowledged_results_are_held_again() raises:
    var fake = FakeRuntime()
    fake.plant(_labels("running", 0), "running", False)
    var config = fresh_config()
    config.state.write_held(HeldRecord(RunResult("running", "lease-running", Outcome.Failed, Int32(1), None, None), None, False))
    config.state.write_held(HeldRecord(RunResult("done", "a1", Outcome.Succeeded, Int32(0), None, None), String("x"), True))
    with open(config.state.path + "/retired.json", "w") as f:
        f.write("not json")
    var events = List[Event]()
    var life = _adopt(config, fake, FakeChecks(), events)
    var held = life.held_jobs()
    assert_equal(len(held), 2)
    assert_true(held[0].state == HeldState.Running)
    assert_true(Bool(held[0].result), "a result for an adopted run is set on it")
    assert_equal(held[1].job_id, "done")
    assert_true(held[1].result.value().host_memory)
    assert_true(_has(_codes(events), "held-record-unreadable"), "an unreadable retired list is a finding")


def _refusal(events: List[Event]) -> String:
    for event in events:
        if event.kind == EventKind.Refused:
            return event.code.copy()
    return String()


def test_a_second_claim_on_a_gpu_is_evicted_and_kept_booked_when_it_cannot_be_removed() raises:
    var config = fresh_config()
    config.capacity = Capacity(4000, UInt64(8) << 30, UInt64(4) << 30, [UInt32(0)])
    var booking = Booking(1000, UInt64(1) << 30, UInt64(1) << 30, [UInt32(0)])
    var fake = FakeRuntime()
    fake.plant(run_labels(TextMap(), "first", "lease-first", booking.copy(), 0, 60_000, Isolation.Contained), "first", True)
    fake.plant(run_labels(TextMap(), "second", "lease-second", booking.copy(), 1, 60_000, Isolation.Contained), "second", False)
    fake.stick("second")
    var events = List[Event]()
    var life = _adopt(config, fake, FakeChecks(), events)
    var held = life.held_jobs()
    assert_equal(len(held), 1)
    assert_equal(held[0].job_id, "first", "the exited container is taken over first and keeps its GPU")
    assert_equal(len(life.stuck), 1, "the second claim on GPU 0 is evicted, and kept when it cannot be removed")
    assert_equal(len(life.stuck[0].booking.gpus), 1)
    assert_equal(life.stuck[0].booking.disk_bytes, UInt64(1) << 30, "the stuck container stays booked as its labels say")
    var events_of_start = life.apply(reply_of(job_start("next", "a")))
    assert_equal(_refusal(events_of_start), "host-tainted", "a container that cannot be removed taints the host")
    assert_equal(fake.launches("next"), 0)


def test_an_owed_record_of_a_run_taken_over_is_not_judged_at_the_start() raises:
    var config = fresh_config()
    config.state.owe("running")
    config.state.owe("gone")
    var fake = FakeRuntime()
    fake.plant(_labels("running", 0), "running", False)
    var events = List[Event]()
    var life = _adopt(config, fake, FakeChecks(), events)
    assert_true(_has(_codes(events), "owed-checked"))
    assert_false(life.is_tainted(), "the scratch of a run still held is not taken for one left behind")
    assert_true(life.held_jobs()[0].state == HeldState.Running)


def test_held_records_past_what_the_listing_holds_are_dropped_at_the_start() raises:
    var config = fresh_config()
    var id = String()
    for _ in range(120):
        id += "j"
    for i in range(400):
        config.state.write_held(HeldRecord(RunResult(id + String(i), "a1", Outcome.Succeeded, Int32(0), None, None), None, False))
    with open(config.state.path + "/held/bad.json", "w") as f:
        f.write("{}")
    var events = List[Event]()
    var life = _adopt(config, FakeRuntime(), FakeChecks(), events)
    var unreadable = 0
    for code in _codes(events):
        if code == "held-record-unreadable":
            unreadable += 1
    var held = len(life.held_jobs())
    assert_true(held > 0 and held < 400, "the listing holds some of the records, not all")
    assert_equal(unreadable, 400 - held + 1, "each record dropped, and the unreadable one, is a finding")
    assert_equal(len(listdir(config.state.path + "/held")), held, "a record dropped is removed")


def test_containers_past_what_the_listing_holds_are_removed_at_the_start() raises:
    var fake = FakeRuntime()
    var id = String()
    for _ in range(120):
        id += "j"
    for i in range(400):
        var labels = run_labels(TextMap(), id + String(i), "lease", Booking(1, 1, 0, List[UInt32]()), 0, 60_000, Isolation.Contained)
        _ = labels.remove(String(LABEL_SLOT))
        fake.plant(labels^, id + String(i), False)
    var events = List[Event]()
    var life = _adopt(fresh_config(), fake, FakeChecks(), events)
    var held = len(life.held_jobs())
    assert_true(held > 0 and held < 400, "the listing holds some of the containers, not all")
    assert_equal(fake.alive(), held, "a container the listing has no room for is stopped and removed")


def main() raises:
    test_containers_past_what_the_listing_holds_are_removed_at_the_start()
    test_a_second_claim_on_a_gpu_is_evicted_and_kept_booked_when_it_cannot_be_removed()
    test_an_owed_record_of_a_run_taken_over_is_not_judged_at_the_start()
    test_held_records_past_what_the_listing_holds_are_dropped_at_the_start()
    test_the_containers_keyed_by_job_are_taken_over_exited_first()
    test_a_container_that_cannot_be_taken_over_is_stopped_and_removed()
    test_a_container_that_cannot_be_removed_stays_booked_and_its_slot_quarantined()
    test_a_host_job_container_is_taken_over_with_the_taint()
    test_a_runtime_that_cannot_list_its_containers_ends_the_start()
    test_the_labels_say_what_a_container_booked()
    test_the_owed_checks_of_an_earlier_process_run_at_the_start()
    test_owed_checks_that_cannot_run_or_find_something_taint_the_host()
    test_an_owed_run_whose_scratch_is_still_there_taints_the_host()
    test_a_state_root_that_is_gone_taints_the_host_in_memory()
    test_the_unacknowledged_results_are_held_again()
    print("test_adopt: PASS")
