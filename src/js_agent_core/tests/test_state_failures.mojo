# The lifecycle over a state root it cannot write, ported from the state-root failure tests of
# crates/js-agent/src/lifecycle/machine/mod.rs, cleanup.rs and held.rs: a host start whose taint marker
# cannot be written is refused; a job's cleanup waits at its checks for the marker and for the removal
# of its owed record; a held result's record waits for the retired list that names its fence, and a
# record that cannot be removed is removed at a later step. A path is made unwritable by putting a
# directory where the file goes, which holds for any user.
#
# Catches: a host job run on a host whose taint is not on disk, a slot freed before the taint marker or
# the owed record is settled, a held record removed before the fence that replaces it is on disk, and
# a record that could not be removed forgotten.

from std.os import mkdir, remove
from std.os.path import exists
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_wire import Ack, HeartbeatReply, Isolation, JobResultAck
from js_agent_core.config import Config, remove_tree
from js_agent_core.event import Event, EventKind
from js_agent_core.exclusive import Quiet
from js_agent_core.restart import adopt
from js_agent_core.fake import FakeChecks, FakeLifecycle, FakeRuntime, fresh_config, job_start, reply_of


def _boot(config: Config, fake: FakeRuntime) raises -> FakeLifecycle:
    var events = List[Event]()
    return adopt(config.copy(), fake.copy(), FakeChecks(), ManualClock(start_ns=UInt64(1) << 50), events)


def _block(path: String) raises:
    """Puts a directory that is not empty at `path`, so that no file can be
    written over it or removed from it."""
    mkdir(path)
    with open(path + "/x", "w") as f:
        f.write("x")


def _count(events: List[Event], code: String) -> Int:
    var n = 0
    for event in events:
        if event.kind == EventKind.Finding and event.code == code:
            n += 1
    return n


def _refusal(events: List[Event]) -> String:
    for event in events:
        if event.kind == EventKind.Refused:
            return event.code.copy()
    return String()


def test_a_host_start_whose_taint_cannot_be_written_is_refused() raises:
    var config = fresh_config()
    config.allow_host_jobs = True
    var fake = FakeRuntime()
    var life = _boot(config, fake)
    _block(config.state.path + "/taint.json")
    var start = job_start("host", "a")
    start.isolation = Isolation.Host
    var events = life.apply(reply_of(start^))
    assert_equal(_refusal(events), "taint-failed")
    assert_equal(fake.launches("host"), 0, "a host job never runs on a host whose taint is not on disk")
    assert_true(life.is_tainted(), "the taint is kept in memory")


def test_the_checks_wait_for_the_taint_marker_and_the_owed_record() raises:
    var config = fresh_config()
    var fake = FakeRuntime()
    var life = _boot(config, fake)
    _ = life.apply(reply_of(job_start("r1", "a")))
    fake.stick("r1")
    fake.stick("other")
    _block(config.state.path + "/taint.json")
    _ = fake.exit("r1", 0)
    var events = life.step()
    assert_equal(_count(events, "taint-write-failed"), 1, "the failed removal's taint cannot be written")
    fake.unstick("r1")
    events = life.step()
    assert_equal(fake.alive(), 0)
    assert_equal(_count(events, "taint-write-failed"), 1, "the checks wait for the marker")
    assert_equal(len(life.busy_slots()), 1)
    remove_tree(config.state.path + "/taint.json")
    remove(config.state.path + "/owed-r1")
    _block(config.state.path + "/owed-r1")
    events = life.step()
    assert_equal(_count(events, "owed-record-failed"), 1, "the checks wait for the owed record's removal")
    assert_equal(len(life.busy_slots()), 1)
    assert_equal(life.pending_taint().value().reason, "cleanup-failed")
    remove_tree(config.state.path + "/owed-r1")
    _ = life.step()
    assert_equal(len(life.busy_slots()), 0)


def test_a_held_record_waits_for_the_retired_list_and_is_removed_later() raises:
    var config = fresh_config()
    var fake = FakeRuntime()
    var life = _boot(config, fake)
    _ = life.apply(reply_of(job_start("r1", "a")))
    _ = fake.exit("r1", 0)
    _ = life.step()
    var record = config.state.path + "/held/r1.json"
    assert_true(exists(record))
    _block(config.state.path + "/retired.json")
    var acks = List[JobResultAck]()
    acks.append(JobResultAck("r1", Ack.Accepted))
    var events = life.apply(HeartbeatReply(job_acks=acks^))
    assert_equal(_count(events, "held-record-failed"), 1)
    assert_true(exists(record), "the record stays until the retired list naming its fence is on disk")
    remove_tree(config.state.path + "/retired.json")
    remove(record)
    _block(record)
    events = life.step()
    assert_equal(_count(events, "held-record-failed"), 0, "a failure already reported is not reported again")
    assert_true(exists(config.state.path + "/retired.json"))
    remove_tree(record)
    with open(record, "w") as f:
        f.write("{}")
    _ = life.step()
    assert_false(exists(record), "a record that could not be removed is removed at a later step")


def test_a_ready_whole_node_stays_ready() raises:
    var life = _boot(fresh_config(), FakeRuntime())
    var events = List[Event]()
    _ = life.apply(HeartbeatReply(exclusive=String("whole")))
    _ = life.apply(HeartbeatReply(exclusive=String("whole")))
    assert_true(life.prepare("whole", events) == Quiet.ready())
    assert_true(life.prepare("whole", events) == Quiet.ready(), "a host found ready is not checked again")


def main() raises:
    test_a_host_start_whose_taint_cannot_be_written_is_refused()
    test_the_checks_wait_for_the_taint_marker_and_the_owed_record()
    test_a_held_record_waits_for_the_retired_list_and_is_removed_later()
    test_a_ready_whole_node_stays_ready()
    print("test_state_failures: PASS")
