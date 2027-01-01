# =============================================================================
# test_adopt.mojo: the start-up pass over the ledger, with the host behind the
# fakes of `js_agent_crun.fake`: the leases of an earlier process that stand
# are adopted, the rest are removed with their reason, and what no sidecar
# records is removed too.
#
# Ports, from crates/js-agent/tests/crun_stand_in/ (the stand-in `crun` of the
# Rust tests is `FakeContainers`, its real supervisors are `FakeProcesses`):
#   adopt.rs: a_restart_adopts_a_live_job_and_lists_it,
#   a_job_that_exited_while_no_agent_ran_is_reported_with_its_code_and_tail,
#   a_job_with_no_record_is_removed_and_the_server_is_told_it_is_gone,
#   every_check_of_an_adoption_can_fail_and_the_lease_is_removed_with_its_reason,
#   a_lease_with_no_record_that_cannot_be_removed_is_reported_and_tried_again,
#   a_live_supervisor_with_no_container_named_is_adopted_and_a_dead_one_is_removed,
#   a_starting_lease_that_names_a_live_supervisor_is_removed_and_the_supervisor_ended,
#   a_runtime_with_an_egress_still_reports_a_job_that_ended_while_no_agent_ran
#   (the ended half: no egress here), a_supervisor_file_that_names_another_process_ends_nothing;
#   earlier_layout.rs: a_run_in_the_cgroup_of_an_earlier_layout_is_adopted_there and
#   a_refused_lease_of_an_earlier_layout_has_its_own_cgroup_removed;
#   network.rs: a_none_run_is_adopted_under_an_egress_without_asking_the_port (as:
#   adopted with no egress), a_wired_run_is_removed_by_a_runtime_with_no_egress,
#   a_run_with_no_network_label_is_removed_under_an_egress_and_adopted_without_one
#   (the no-egress half), a_run_with_a_network_label_the_agent_does_not_write_is_removed,
#   a_run_with_an_exit_record_is_adopted_without_adopting_its_wiring;
#   host_ports.rs: a_run_whose_host_ports_cannot_be_offered_again_is_adopted_and_marked_lost
#   (there is no forwarder: the ports of a run whose container names a pid are lost),
#   a_run_with_a_malformed_host_ports_label_is_removed_with_its_reason,
#   an_adopted_run_with_no_host_ports_asks_nothing;
#   sweep.rs: a_restart_sweeps_the_leases_of_a_dead_process,
#   a_lease_that_cannot_be_removed_is_kept_for_the_next_open,
#   a_lease_whose_sidecar_a_host_stop_left_torn_is_removed_with_its_pin (without the pin),
#   the_store_sweep_does_not_take_names_that_only_start_like_its_own,
#   an_orphan_is_removed_by_its_run_id_and_only_this_agents (`remove_leftover`),
#   a_malformed_sidecar_is_left_alone_and_reported.
#
# Differences from the Rust tests: the host is fake, so no process lives and no
# `crun` runs: the supervisor is alive when the test says so, and `crun state`
# answers what the test scripts; the lifecycle, the stops and removals of an
# adopted run through it, the egress, the image pins and the live logs are other
# steps. A lease's cgroup is a directory of the test's, which holds no file of
# the kernel. The refusals are read from `judge`, not from a pass that removes
# (a cgroup that lists a process cannot be removed on a scratch tree).
#
# Catches: see the line before each test.
# =============================================================================

from std.os import makedirs
from std.os.path import exists
from std.testing import assert_equal, assert_false, assert_true

from js_agent_crun.adopt import Adopter, report_lines
from js_agent_crun.fake import FakeContainers, FakeProcesses, Node
from js_agent_crun.hosts import PidAnswer
from js_agent_crun.labels import (
    LABEL_HOST_PORTS,
    LABEL_NETWORK,
    LABEL_NETWORK_PORTS,
    LABEL_SLOT,
)
from js_agent_crun.ledger_types import Entry, Phase, Reason, Supervisor
from js_agent_crun.paths import is_dir
from js_contain import LeaseCgroup
from js_supervise import ExitRecord, LogTail, RunEnd, StreamTail, SupervisorId, note_supervisor, write_record
from retry import RecordingSleeper

comptime TestAdopter = Adopter[FakeProcesses, FakeContainers, RecordingSleeper]


def _adopter(node: Node) -> TestAdopter:
    """An adopter over this tree with a host that has nothing in it."""
    return TestAdopter(
        node.layout(),
        node.host_id.copy(),
        FakeProcesses(),
        FakeContainers(),
        RecordingSleeper(),
    )


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _text(entry: Entry) -> String:
    """The bytes of the sidecar of `entry` as text."""
    var bytes = entry.to_json()
    return String(unsafe_from_utf8=Span(bytes))


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _stand(node: Node, entry: Entry, ledger_too: Bool = True) raises:
    """Makes the directories `entry` names and, by default, its sidecar."""
    node.stand(entry)
    if ledger_too:
        node.ledger().record(entry)


def _fresh(node: Node, run: String) raises -> Entry:
    """The running sidecar of `run`, with the directories it names made."""
    var entry = node.entry(run)
    node.stand(entry)
    return entry^


def _place(entry: Entry, pid: UInt32) raises:
    """Puts the process `pid` into the container's cgroup of the lease."""
    makedirs(entry.cgroup.value() + "/ctr", exist_ok=True)
    _write(entry.cgroup.value() + "/ctr/cgroup.procs", String(pid) + "\n")


def _live(mut adopter: TestAdopter, entry: Entry):
    """Makes the supervisor `entry` names a live process."""
    if not entry.supervisor:
        return
    adopter.processes.live.append(SupervisorId(entry.supervisor.value().pid, entry.supervisor.value().start))


def _ended(entry: Entry, code: Int32) raises:
    """Writes the exit record the supervisor of `entry` leaves when the run
    ends with `code` having written `to-stdout` and `to-stderr`."""
    var tail = LogTail(
        StreamTail(_bytes("to-stdout\n"), 10, False), StreamTail(_bytes("to-stderr\n"), 10, False)
    )
    write_record(entry.lease_dir.value(), ExitRecord(RunEnd.Exited(code), tail^, 1234))


def _reason(mut adopter: TestAdopter, entry: Entry) -> String:
    """`adopted`, or the text of the reason `judge` gives for `entry`."""
    var why = adopter.judge(entry)
    if why:
        return String(why.value())
    return "adopted"


def _held(reason: String) -> String:
    """The text of an `Inconsistent` reason of `why`."""
    return String(Reason.inconsistent(reason))


# Catches: a restart that loses a job that still runs: a running sidecar whose supervisor lives, whose init `crun state`
# names and whose init is in the lease's cgroup is adopted with its recorded start, listed as running for the time since
# then, and left in place with its sidecar; the line of the pass says it was adopted.
def test_a_restart_adopts_a_live_job_and_keeps_its_lease() raises:
    var node = Node()
    var entry = node.entry("r1")
    _stand(node, entry)
    _place(entry, 4321)
    var adopter = _adopter(node)
    _live(adopter, entry)
    adopter.containers.say(node.name("r1"), PidAnswer.named(4321))
    var report = adopter.recover(node.ledger())
    assert_equal(len(report.adopted), 1)
    assert_equal(report.adopted[0], "r1")
    assert_equal(len(report.removed) + len(report.failed) + len(report.left), 0)
    assert_equal(len(adopter.adopted), 1)
    var run = adopter.adopted[0].copy()
    assert_equal(run.name, node.name("r1"))
    assert_true(Bool(run.running))
    assert_false(Bool(run.ended))
    assert_equal(run.since_ms, 1000)
    assert_equal(run.running_ms(61_000), 60_000)
    assert_equal(run.running_ms(500), 0, "a clock set back gives no negative time")
    assert_false(Bool(run.lost))
    assert_equal(run.spec.cgroup_parent, "/js.slice/actions/" + node.name("r1"))
    assert_true(is_dir(entry.lease_dir.value()) and is_dir(entry.cgroup.value()) and is_dir(entry.scratch.value()))
    assert_true(Bool(node.ledger().read(node.name("r1"))), "the sidecar stays")
    assert_equal(len(adopter.containers.removed), 0)
    assert_equal(len(adopter.processes.ended), 0)
    assert_equal(report_lines(report)[0], "crun: adopted job r1")
    node.remove()


# Catches: the result of a job that ended while no agent ran lost or misread: a record in the lease is adopted whatever
# its supervisor is (gone) and whatever the network its labels record, `crun state` is not asked, the run is not running
# for any time, its exit is the record's code and its tail the record's streams, and the counts of the record are kept.
def test_a_job_that_exited_while_no_agent_ran_is_reported_with_its_code_and_tail() raises:
    var node = Node()
    var entry = node.entry("r1")
    _stand(node, entry)
    _ended(entry, 5)
    var wired = node.entry("r2")
    _ = wired.labels.insert(String(LABEL_NETWORK), "open")
    _stand(node, wired)
    _ended(wired, 0)
    var adopter = _adopter(node)
    var report = adopter.recover(node.ledger())
    assert_equal(len(report.adopted), 2)
    assert_equal(len(report.removed), 0)
    var run = adopter.adopted[0].copy()
    assert_equal(run.running_ms(10_000), 0)
    assert_false(Bool(run.running))
    var ended = run.ended.value().copy()
    assert_equal(ended.exit.code, 5)
    assert_false(ended.exit.oom_killed)
    assert_equal(ended.tail.stdout, "to-stdout\n")
    assert_equal(ended.tail.stderr, "to-stderr\n")
    assert_false(ended.tail.truncated)
    assert_equal(run.log_totals.value().stdout, 10)
    assert_equal(run.log_totals.value().stderr, 10)
    assert_equal(adopter.adopted[1].ended.value().exit.code, 0, "a wired run that ended is adopted too")
    assert_equal(len(adopter.containers.asked), 0, "crun state is not asked of an ended run")
    node.remove()


# Catches: a check of an adoption that can be skipped, or that names the wrong cause: each change of a good running
# record gives its own reason (old form, never started, a missing supervisor, a label that disagrees, each path that is not
# the one this agent makes, each that is gone, an exit record that cannot be read, a supervisor that ended, an init not in
# the cgroup), and the good one is adopted.
def test_every_check_of_an_adoption_can_fail_and_has_its_own_reason() raises:
    var node = Node()
    var adopter = _adopter(node)
    var good = node.entry("r0")
    _stand(node, good, False)
    _live(adopter, good)
    assert_equal(_reason(adopter, good), "adopted")
    assert_equal(len(adopter.adopted), 1)
    adopter.containers.say(node.name("r0"), PidAnswer.named(4321))

    # Each case: the field it breaks, the text it is refused with.
    var texts = List[String]()
    var entries = List[Entry]()
    var old = _fresh(node, "r1")
    old.version = 1
    texts.append(String(Reason.old_form()))
    entries.append(old^)
    var never = _fresh(node, "r2")
    never.state = Optional[Phase](Phase.STARTING)
    texts.append(String(Reason.never_ran()))
    entries.append(never^)
    var unsupervised = _fresh(node, "r3")
    unsupervised.supervisor = None
    texts.append(_held("its supervisor is not recorded"))
    entries.append(unsupervised^)
    var relabelled = _fresh(node, "r4")
    _ = relabelled.labels.insert(String(LABEL_SLOT), "9")
    texts.append(_held("the label jobscheduler.dev/slot disagrees with the record"))
    entries.append(relabelled^)
    var lease = _fresh(node, "r5")
    lease.lease_dir = Optional[String]("/elsewhere")
    texts.append(_held("the lease directory is not the one this agent makes"))
    entries.append(lease^)
    var cgroup = _fresh(node, "r6")
    cgroup.cgroup = Optional[String]("/elsewhere")
    texts.append(_held("the cgroup is not the one this agent makes"))
    entries.append(cgroup^)
    var record = _fresh(node, "r7")
    record.exit_record = Optional[String]("/elsewhere/exit.json")
    texts.append(_held("the exit record is not the one this agent makes"))
    entries.append(record^)
    var scratch = _fresh(node, "r8")
    scratch.scratch = Optional[String]("/elsewhere/r8")
    texts.append(_held("the scratch directory is not the one this agent makes"))
    entries.append(scratch^)
    for i in range(len(entries)):
        _live(adopter, entries[i])
        assert_equal(_reason(adopter, entries[i]), texts[i], "case " + String(i))
    var no_cgroup = node.entry("r9")
    makedirs(no_cgroup.lease_dir.value(), exist_ok=True)
    makedirs(no_cgroup.scratch.value(), exist_ok=True)
    assert_equal(_reason(adopter, no_cgroup), _held("the cgroup is gone or is a link"))
    var no_scratch = node.entry("r10")
    makedirs(no_scratch.lease_dir.value(), exist_ok=True)
    makedirs(no_scratch.cgroup.value(), exist_ok=True)
    assert_equal(_reason(adopter, no_scratch), _held("the scratch directory is gone or is a link"))
    var directory = node.entry("r11")
    node.stand(directory)
    makedirs(directory.lease_dir.value() + "/exit.json", exist_ok=True)
    var refused = _reason(adopter, directory)
    assert_true(refused.startswith("its record does not hold: the exit record: "), refused)
    assert_true("exit.json" in refused, refused)
    var gone = node.entry("r12")
    gone.supervisor = Optional[Supervisor](Supervisor(8, 99))
    node.stand(gone)
    assert_equal(_reason(adopter, gone), _held("the supervisor has ended and left no exit record"))
    var elsewhere = node.entry("r13")
    node.stand(elsewhere)
    _live(adopter, elsewhere)
    _place(elsewhere, 999)
    adopter.containers.say(node.name("r13"), PidAnswer.named(4321))
    assert_equal(_reason(adopter, elsewhere), _held("the container's init is not in the lease's cgroup"))
    assert_equal(len(adopter.adopted), 1, "only the good one stands")
    node.remove()


# Catches: a run taken for lost because `crun state` failed, or a dead supervisor with no record taken for a run: a live
# supervisor whose container `crun state` does not name (an ask that fails, or one that names no pid) is adopted as
# running, and the same with the supervisor gone is removed for it.
def test_a_live_supervisor_with_no_container_named_is_adopted_and_a_dead_one_is_removed() raises:
    var node = Node()
    var adopter = _adopter(node)
    var live = node.entry("r1")
    node.stand(live)
    _live(adopter, live)
    adopter.containers.say(node.name("r1"), PidAnswer.failed("crun state: no pid in \"\""))
    assert_equal(_reason(adopter, live), "adopted")
    var deaf = node.entry("r2")
    node.stand(deaf)
    _live(adopter, deaf)
    assert_equal(_reason(adopter, deaf), "adopted", "an ask that fails is no refusal")
    var dead = node.entry("r3")
    dead.supervisor = Optional[Supervisor](Supervisor(8, 99))
    node.stand(dead)
    assert_equal(_reason(adopter, dead), _held("the supervisor has ended and left no exit record"))
    node.remove()


# Catches: a wired run taken over by an agent that cannot wire it, or one that ended refused for its network: without an
# egress a run of the level `none` and a run that records no network are adopted, a wired one is removed saying its
# ceiling is none, a label the agent does not write removes the run, and a malformed host ports label removes it before
# the network is looked at.
def test_a_network_a_runtime_cannot_take_over_removes_the_run_and_a_bad_label_too() raises:
    var node = Node()
    var adopter = _adopter(node)
    var bad_ports: List[String] = ["x", "0", "80:", "80:0", "1,,2"]
    var at = 0
    for i in range(len(bad_ports)):
        var entry = node.entry("p" + String(at))
        at += 1
        _ = entry.labels.insert(String(LABEL_HOST_PORTS), bad_ports[i].copy())
        _ = entry.labels.insert(String(LABEL_NETWORK), "bogus")
        node.stand(entry)
        _live(adopter, entry)
        assert_equal(
            _reason(adopter, entry),
            _held("the label jobscheduler.dev/host-ports is not a list of host ports"),
            bad_ports[i],
        )
    assert_equal(len(adopter.containers.asked), 0)
    var levels: List[String] = ["none", "allow-list", "open"]
    for i in range(len(levels)):
        var entry = node.entry("n" + String(i))
        _ = entry.labels.insert(String(LABEL_NETWORK), levels[i].copy())
        node.stand(entry)
        _live(adopter, entry)
        var want = "adopted"
        if i > 0:
            want = _held("its network: it was wired at " + levels[i] + " and this agent's ceiling is none")
        assert_equal(_reason(adopter, entry), want, levels[i])
    var silent = node.entry("s1")
    node.stand(silent)
    _live(adopter, silent)
    assert_equal(_reason(adopter, silent), "adopted", "no network label, no egress")
    var bad_ports_label = node.entry("b1")
    _ = bad_ports_label.labels.insert(String(LABEL_NETWORK), "open")
    _ = bad_ports_label.labels.insert(String(LABEL_NETWORK_PORTS), "80")
    node.stand(bad_ports_label)
    _live(adopter, bad_ports_label)
    assert_equal(
        _reason(adopter, bad_ports_label),
        _held("the label jobscheduler.dev/network-ports is not what the agent writes"),
    )
    node.remove()


# Catches: host ports taken for offered when this agent has no forwarder, or a failure to find them refusing the run: a run
# whose container names a pid is adopted all the same and marked lost (this agent offers no host port); a run with no
# ports is not marked; a container that names no usable pid is a container that is ending and is not marked; an ask that
# fails is a reason to lose the ports.
def test_the_host_ports_of_an_adopted_run_are_lost_and_the_run_is_adopted() raises:
    var node = Node()
    var adopter = _adopter(node)
    var ported = node.entry("r1")
    _ = ported.labels.insert(String(LABEL_HOST_PORTS), "8081,7004:80")
    node.stand(ported)
    _live(adopter, ported)
    _place(ported, 4321)
    adopter.containers.say(node.name("r1"), PidAnswer.named(4321))
    assert_equal(_reason(adopter, ported), "adopted")
    assert_equal(adopter.adopted[0].lost.value(), "this agent offers no host port")
    assert_equal(len(adopter.adopted[0].host_ports), 2)
    var plain = node.entry("r2")
    node.stand(plain)
    _live(adopter, plain)
    _place(plain, 4322)
    adopter.containers.say(node.name("r2"), PidAnswer.named(4322))
    assert_equal(_reason(adopter, plain), "adopted")
    assert_false(Bool(adopter.adopted[1].lost), "a run with no host ports loses none")
    var ending = node.entry("r3")
    _ = ending.labels.insert(String(LABEL_HOST_PORTS), "9090")
    node.stand(ending)
    _live(adopter, ending)
    adopter.containers.say(node.name("r3"), PidAnswer.failed("crun state: no pid in \"\""))
    assert_equal(_reason(adopter, ending), "adopted")
    assert_false(Bool(adopter.adopted[2].lost), "an ending container loses nothing")
    var unknown = node.entry("r5")
    _ = unknown.labels.insert(String(LABEL_HOST_PORTS), "9090")
    node.stand(unknown)
    _live(adopter, unknown)
    assert_equal(_reason(adopter, unknown), "adopted")
    assert_equal(
        adopter.adopted[3].lost.value(),
        "find the container's pid: crun state: the container does not exist",
        "an ask that fails is a reason to lose the ports",
    )
    node.remove()


# Catches: a cgroup of an earlier layout of the unit refused (its run lost), or one left behind when its lease is
# removed: a run whose sidecar records a cgroup of an earlier layout is adopted in it, and a lease refused for another
# reason has that cgroup removed with its directory.
def test_a_run_in_the_cgroup_of_an_earlier_layout_is_adopted_there_and_removed_there() raises:
    var node = Node()
    var adopter = _adopter(node)
    var old = node.entry("r1")
    old.cgroup = Optional[String](node.root + "/cgroup/old.slice/actions/" + node.name("r1"))
    _stand(node, old)
    _live(adopter, old)
    adopter.containers.say(node.name("r1"), PidAnswer.named(4321))
    _place(old, 4321)
    var refused = node.entry("r2")
    refused.cgroup = Optional[String](node.root + "/cgroup/old.slice/actions/" + node.name("r2"))
    _ = refused.labels.insert(String(LABEL_SLOT), "9")
    _stand(node, refused)
    var report = adopter.recover(node.ledger())
    assert_equal(len(report.adopted), 1)
    assert_equal(report.adopted[0], "r1")
    assert_equal(adopter.adopted[0].cgroup.name(), "/old.slice/actions/" + node.name("r1"))
    assert_equal(len(report.removed), 1)
    assert_equal(report.removed[0].run_id, "r2")
    assert_false(exists(refused.cgroup.value()), "the earlier layout's cgroup is removed")
    assert_false(exists(refused.lease_dir.value()))
    assert_true(exists(old.cgroup.value()))
    node.remove()


# Catches: a lease a dead process left that stays, or leaves something behind, or is removed unsaid: the sidecar of a
# lease that never started, a version 1 sidecar, a torn sidecar and a lease with no sidecar at all are each removed with
# their reason (the container, the cgroup, the directory and the sidecar), the supervisor of a starting lease that
# is alive is ended, another agent's sidecar and a file that is no sidecar are left alone and reported, and the one that
# stands stays.
def test_a_restart_sweeps_the_leases_of_a_dead_process() raises:
    var node = Node()
    var ledger = node.ledger()
    var adopter = _adopter(node)
    var standing = node.entry("r0")
    _stand(node, standing)
    _live(adopter, standing)
    _place(standing, 4321)
    adopter.containers.say(node.name("r0"), PidAnswer.named(4321))
    var starting = node.entry("r1")
    starting.state = Optional[Phase](Phase.STARTING)
    starting.supervisor = Optional[Supervisor](Supervisor(8, 99))
    _stand(node, starting)
    _live(adopter, starting)
    var old = node.entry("r2")
    old.version = 1
    old.state = None
    old.supervisor = None  # A version 1 sidecar names no supervisor.
    _stand(node, old)
    var torn = node.entry("r3")
    node.stand(torn)
    _write(node.root + "/oci/oci-labels/" + node.name("r3") + ".json", "")
    var bare = node.name("r4")
    makedirs(node.root + "/runs/.lease-" + bare, exist_ok=True)
    makedirs(node.root + "/cgroup/js.slice/actions/" + bare, exist_ok=True)
    var other = Node("agent-b")
    var foreign = other.entry("r5")
    _write(node.root + "/oci/oci-labels/" + foreign.name + ".json", _text(foreign))
    _write(node.root + "/oci/oci-labels/stray.json", "not a sidecar")
    var report = adopter.recover(ledger)
    assert_equal(len(report.adopted), 1)
    assert_equal(report.adopted[0], "r0")
    assert_equal(len(report.removed), 4)
    var reasons = Dict[String, String]()
    for i in range(len(report.removed)):
        reasons[report.removed[i].run_id.copy()] = String(report.removed[i].reason)
    assert_equal(reasons["r1"], String(Reason.never_ran()))
    assert_equal(reasons["r2"], String(Reason.old_form()))
    assert_equal(reasons["r3"], _held("its sidecar is empty or cut short: the host stopped before it was written out"))
    assert_equal(reasons["r4"], String(Reason.no_record()))
    assert_equal(len(report.failed), 0)
    assert_equal(len(report.left), 2)
    var gone_runs: List[String] = ["r1", "r2", "r3"]
    for i in range(len(gone_runs)):
        var name = node.name(gone_runs[i])
        assert_false(exists(node.root + "/runs/.lease-" + name), name + " directory")
        assert_false(exists(node.root + "/cgroup/js.slice/actions/" + name), name + " cgroup")
        assert_false(Bool(ledger.read(name)), name + " sidecar")
    assert_false(exists(node.root + "/runs/.lease-" + bare))
    assert_false(exists(node.root + "/cgroup/js.slice/actions/" + bare))
    assert_true(exists(node.root + "/oci/oci-labels/" + foreign.name + ".json"), "another agent's sidecar")
    assert_true(exists(node.root + "/oci/oci-labels/stray.json"))
    assert_true(Bool(ledger.read(node.name("r0"))))
    assert_equal(len(adopter.processes.ended), 1)
    assert_equal(adopter.processes.ended[0], "8@99 " + starting.lease_dir.value())
    assert_true(node.name("r1") in adopter.containers.removed)
    assert_true(node.name("r4") in adopter.containers.removed)
    var lines = report_lines(report)
    assert_equal(lines[0], "crun: adopted job r0")
    assert_equal(len(lines), 1 + 4 + 1)
    other.remove()
    node.remove()


# Catches: a lease that cannot be removed dropped from the next start's sight: its failure names the step, its sidecar and
# directory stay, and the next start removes it with the same reason; a lease with no sidecar is the same, and the next
# start removes it as unrecorded.
def test_a_lease_that_cannot_be_removed_is_reported_and_tried_again() raises:
    var node = Node()
    var starting = node.entry("r1")
    starting.state = Optional[Phase](Phase.STARTING)
    _stand(node, starting)
    var bare = node.name("r2")
    makedirs(node.root + "/runs/.lease-" + bare, exist_ok=True)
    var first = _adopter(node)
    first.containers.failing.append(node.name("r1"))
    first.containers.failing.append(bare.copy())
    var report = first.recover(node.ledger())
    assert_equal(len(report.removed), 0)
    assert_equal(len(report.failed), 2)
    assert_equal(report.failed[0].run_id, "r1")
    assert_equal(report.failed[0].why, "delete the container: crun delete: refused")
    assert_equal(report.failed[1].run_id, "r2")
    assert_equal(report.failed[1].why, "delete the container: crun delete: refused")
    assert_true(exists(starting.lease_dir.value()) and exists(node.root + "/runs/.lease-" + bare))
    assert_true(Bool(node.ledger().read(node.name("r1"))), "the sidecar stays")
    var lines = report_lines(report)
    assert_equal(lines[0], "crun: could not remove the lease of job r1: delete the container: crun delete: refused")
    var second = _adopter(node)
    var again = second.recover(node.ledger())
    assert_equal(len(again.failed), 0)
    assert_equal(len(again.removed), 2)
    assert_equal(String(again.removed[0].reason), String(Reason.never_ran()))
    assert_equal(String(again.removed[1].reason), String(Reason.no_record()))
    assert_false(exists(starting.lease_dir.value()) or exists(node.root + "/runs/.lease-" + bare))
    assert_false(Bool(node.ledger().read(node.name("r1"))))
    node.remove()


# Catches: a supervisor killed on the word of a file in a lease the job user can write: the supervisor file of a lease with
# no sidecar ends its process only when the process runs as the user of the lease and supervises that lease by its command
# line; one that names another lease's supervisor, or runs as another user, is left alone, and the leases are removed all
# the same.
def test_a_supervisor_file_that_names_another_process_ends_nothing() raises:
    var node = Node()
    var own = node.name("a1")
    var stolen = node.name("a2")
    var foreign_user = node.name("a3")
    var leases = List[String]()
    leases.append(own.copy())
    leases.append(stolen.copy())
    leases.append(foreign_user.copy())
    for i in range(len(leases)):
        makedirs(node.root + "/runs/.lease-" + leases[i], exist_ok=True)
    note_supervisor(node.root + "/runs/.lease-" + own, SupervisorId(7, 99))
    note_supervisor(node.root + "/runs/.lease-" + stolen, SupervisorId(8, 99))
    var adopter = _adopter(node)
    adopter.processes.live.append(SupervisorId(7, 99))
    adopter.processes.live.append(SupervisorId(8, 99))
    adopter.processes.supervising.append(SupervisorId(7, 99))
    adopter.processes.leases.append(node.root + "/runs/.lease-" + own)
    adopter.processes.supervising.append(SupervisorId(8, 99))
    adopter.processes.leases.append(node.root + "/runs/.lease-" + own)
    var report = adopter.recover(node.ledger())
    assert_equal(len(report.removed), 3)
    assert_equal(len(adopter.processes.ended), 1)
    assert_equal(adopter.processes.ended[0], "7@99 " + node.root + "/runs/.lease-" + own)
    var other = Node("agent-a")
    makedirs(other.root + "/runs/.lease-" + own, exist_ok=True)
    note_supervisor(other.root + "/runs/.lease-" + own, SupervisorId(9, 99))
    var strangers = TestAdopter(
        other.layout(),
        other.host_id.copy(),
        FakeProcesses(1000),
        FakeContainers(2000),
        RecordingSleeper(),
    )
    strangers.processes.live.append(SupervisorId(9, 99))
    strangers.processes.supervising.append(SupervisorId(9, 99))
    strangers.processes.leases.append(other.root + "/runs/.lease-" + own)
    var lone = strangers.recover(other.ledger())
    assert_equal(len(lone.removed), 1)
    assert_equal(len(strangers.processes.ended), 0, "a process that runs as another user is not the lease's")
    other.remove()
    node.remove()


# Catches: the store sweep taking names that only start like this agent's, or leaving an older agent's lease: a directory
# of the store named `js-<tag>-...` is removed with everything in it, one that lacks the dash or another tag, and the
# ledger's own directory, are not touched.
def test_the_store_sweep_does_not_take_names_that_only_start_like_its_own() raises:
    var node = Node()
    var adopter = _adopter(node)
    var sample = node.name("x")
    var prefix = String(sample[byte=0 : sample.byte_length() - 1])
    makedirs(node.root + "/oci/" + prefix + "old/a", exist_ok=True)
    _write(node.root + "/oci/" + prefix + "old/a/file", "x")
    makedirs(node.root + "/oci/" + String(prefix[byte=0 : prefix.byte_length() - 1]) + "x-r1", exist_ok=True)
    makedirs(node.root + "/oci/js-0000000000000000-r1", exist_ok=True)
    _ = adopter.recover(node.ledger())
    assert_false(exists(node.root + "/oci/" + prefix + "old"))
    assert_true(exists(node.root + "/oci/" + String(prefix[byte=0 : prefix.byte_length() - 1]) + "x-r1"))
    assert_true(exists(node.root + "/oci/js-0000000000000000-r1"), "another agent's")
    assert_true(exists(node.root + "/oci/oci-labels"))
    node.remove()


# Catches: a leftover removed that is not this agent's, or one whose removal is said to have happened when it did not: no
# sidecar is no lease (false), this agent's sidecar is removed with its lease (true), another agent's is refused naming
# the agent, a file that is not a sidecar is refused with why, and a removal that fails says so and keeps the sidecar.
def test_a_leftover_is_removed_only_when_the_ledger_holds_it_as_this_agents() raises:
    var node = Node()
    var adopter = _adopter(node)
    var ledger = node.ledger()
    assert_false(adopter.remove_leftover(ledger, node.name("none")))
    var mine = node.entry("r1")
    _stand(node, mine)
    assert_true(adopter.remove_leftover(ledger, node.name("r1")))
    assert_false(exists(mine.lease_dir.value()))
    assert_false(Bool(ledger.read(node.name("r1"))))
    var other = Node("agent-b")
    var foreign = other.entry("r2")
    _write(node.root + "/oci/oci-labels/" + foreign.name + ".json", _text(foreign))
    var refused = String()
    try:
        _ = adopter.remove_leftover(ledger, foreign.name)
    except e:
        refused = String(e)
    assert_equal(refused, 'it belongs to agent "agent-b"')
    _write(node.root + "/oci/oci-labels/" + node.name("r3") + ".json", "not json")
    try:
        _ = adopter.remove_leftover(ledger, node.name("r3"))
    except e:
        refused = String(e)
    assert_true(refused.startswith("its sidecar is not well formed: "), refused)
    var stuck = node.entry("r4")
    _stand(node, stuck)
    adopter.containers.failing.append(node.name("r4"))
    try:
        _ = adopter.remove_leftover(ledger, node.name("r4"))
        refused = String()
    except e:
        refused = String(e)
    assert_equal(refused, "delete the container: crun delete: refused")
    assert_true(Bool(ledger.read(node.name("r4"))), "the sidecar stays")
    other.remove()
    node.remove()


def main() raises:
    test_a_restart_adopts_a_live_job_and_keeps_its_lease()
    test_a_job_that_exited_while_no_agent_ran_is_reported_with_its_code_and_tail()
    test_every_check_of_an_adoption_can_fail_and_has_its_own_reason()
    test_a_live_supervisor_with_no_container_named_is_adopted_and_a_dead_one_is_removed()
    test_a_network_a_runtime_cannot_take_over_removes_the_run_and_a_bad_label_too()
    test_the_host_ports_of_an_adopted_run_are_lost_and_the_run_is_adopted()
    test_a_run_in_the_cgroup_of_an_earlier_layout_is_adopted_there_and_removed_there()
    test_a_restart_sweeps_the_leases_of_a_dead_process()
    test_a_lease_that_cannot_be_removed_is_reported_and_tried_again()
    test_a_supervisor_file_that_names_another_process_ends_nothing()
    test_the_store_sweep_does_not_take_names_that_only_start_like_its_own()
    test_a_leftover_is_removed_only_when_the_ledger_holds_it_as_this_agents()
    print("test_adopt: PASS")
