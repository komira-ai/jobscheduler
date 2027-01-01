# =============================================================================
# test_adopt_fixtures.mojo: the start-up pass of the Mojo agent over the
# sidecars of the Rust agent, from the fixture files the Rust crate `js-agent`
# holds under crates/js-agent/tests/fixtures/crun_ledger/ (BUCK `test_data`
# stages them in this test's directory as fixtures/crun_ledger).
#
# The other direction, a Rust agent over a lease the Mojo agent wrote
# (`mojo-running.json`), is the Rust test
# `the_rust_agent_adopts_a_lease_the_mojo_agent_wrote` of
# crates/js-agent/tests/crun_stand_in/mojo_ledger.rs; this file also adopts
# `mojo-running.json`, so the fixture the Rust test reads is one the Mojo
# agent adopts.
#
# Ports: none of the Rust tests; it is the cross-version test of step J17.
#
# Differences from the Rust tests: the host is fake (`FakeProcesses`,
# `FakeContainers`); the lease directory, cgroup directory, scratch directory
# and the exit record the sidecar names are made by the test in its own
# scratch root (the fixtures write `@ROOT@` for it); the run's supervisor is
# not alive, so a running run is adopted from its exit record.
#
# Catches: a Mojo agent that cannot take over what a Rust agent left (a member
# read wrongly, a path the check refuses, a label it does not agree with), one
# that keeps a lease a Rust agent wrote before the lease was made, one that
# does not remove an old-form or a torn sidecar with the reason the Rust one
# gives, and a fixture the adoption was never run over.
# =============================================================================

from std.os import makedirs
from std.os.path import exists
from std.testing import assert_equal, assert_false, assert_true

from js_agent_crun.adopt import Adopter, report_lines
from js_agent_crun.fake import FakeContainers, FakeProcesses, Node
from js_agent_crun.ledger_types import Reason, TORN
from js_supervise import ExitRecord, LogTail, RunEnd, StreamTail, write_record
from retry import RecordingSleeper

# Where the BUCK file puts the fixtures, from the test's current directory.
comptime DIR = "fixtures/crun_ledger/"
comptime ROOT = "@ROOT@"

comptime TestAdopter = Adopter[FakeProcesses, FakeContainers, RecordingSleeper]


def _file(name: String) raises -> String:
    """The text of the fixture file `name`."""
    with open(String(DIR) + name, "r") as f:
        return f.read()


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _stage(node: Node, fixture: String, name: String) raises:
    """Puts the fixture `fixture` in the node's ledger as the sidecar of the
    lease `name`, with the node's root for `@ROOT@`."""
    makedirs(node.root + "/oci/oci-labels", exist_ok=True)
    _write(node.root + "/oci/oci-labels/" + name + ".json", _file(fixture).replace(ROOT, node.root))


def _make(node: Node, run: String) raises:
    """Makes the lease directory, cgroup and scratch directory of `run`."""
    var name = node.name(run)
    makedirs(node.root + "/runs/.lease-" + name, exist_ok=True)
    makedirs(node.root + "/cgroup/js.slice/actions/" + name, exist_ok=True)
    makedirs(node.root + "/runs/" + run, exist_ok=True)


def _ended(node: Node, run: String, code: Int32) raises:
    """Writes the exit record of `run`: ended with `code`, having written
    `out` and `err`."""
    var out = List[UInt8]()
    out.extend(Span("out\n".as_bytes()))
    var err = List[UInt8]()
    err.extend(Span("err\n".as_bytes()))
    var tail = LogTail(StreamTail(out^, 4, False), StreamTail(err^, 4, False))
    write_record(node.root + "/runs/.lease-" + node.name(run), ExitRecord(RunEnd.Exited(code), tail^, 1234))


def _adopter(node: Node) -> TestAdopter:
    return TestAdopter(
        node.layout(),
        node.host_id.copy(),
        FakeProcesses(),
        FakeContainers(),
        RecordingSleeper(),
    )


# Catches: a ledger written by the Rust agent that the Mojo agent does not adopt as it is (the run r1 with its disk, its
# two GPUs, its slot and its image), and a lease that never started or was torn by a host stop that it does not remove with the reason the Rust agent gives; each lease, cgroup, sidecar and
# directory is gone once removed and the adopted one stays whole.
def test_a_ledger_written_by_the_rust_agent_is_adopted() raises:
    var node = Node()
    _stage(node, "rust-running.json", node.name("r1"))
    _stage(node, "rust-starting.json", node.name("r2"))
    _stage(node, "torn.json", node.name("t1"))
    _make(node, "r1")
    _make(node, "r2")
    _make(node, "t1")
    _ended(node, "r1", 7)
    var adopter = _adopter(node)
    var ledger = node.ledger()
    var report = adopter.recover(ledger)
    assert_equal(len(report.adopted), 1)
    assert_equal(report.adopted[0], "r1")
    assert_equal(len(adopter.adopted), 1)
    var run = adopter.adopted[0].copy()
    assert_equal(run.name, "js-9c3f6a8a5ba885b0-r1")
    assert_equal(run.entry.run_id, "r1")
    assert_equal(run.entry.allocation.value(), "lease-1")
    var booked = run.entry.booked.value().copy()
    assert_equal(booked.cpu_millis, 1500)
    assert_equal(booked.memory_bytes, UInt64(1) << 30)
    assert_equal(booked.disk_bytes.value(), 2048)
    assert_equal(len(booked.gpus), 2)
    assert_equal(booked.gpus[0], 0)
    assert_equal(booked.gpus[1], 1)
    assert_equal(booked.slot, 2)
    assert_equal(run.entry.started_wall_ms.value(), 1700000000000)
    assert_equal(run.entry.wall_ms.value(), 60000)
    assert_equal(run.entry.image_digest.value(), "sha256:" + String("ab") * 32)
    assert_equal(run.lease.dir, node.root + "/runs/.lease-js-9c3f6a8a5ba885b0-r1")
    assert_equal(run.cgroup.name(), "/js.slice/actions/js-9c3f6a8a5ba885b0-r1")
    assert_equal(run.since_ms, 1700000000000)
    assert_equal(run.running_ms(1700000060000), 0, "a run that ended is not running")
    var ended = run.ended.value().copy()
    assert_equal(ended.exit.code, 7)
    assert_false(ended.exit.oom_killed)
    assert_equal(ended.tail.stdout, "out\n")
    assert_equal(ended.tail.stderr, "err\n")
    assert_true(exists(node.root + "/runs/.lease-js-9c3f6a8a5ba885b0-r1"))
    assert_true(exists(node.root + "/cgroup/js.slice/actions/js-9c3f6a8a5ba885b0-r1"))
    assert_true(Bool(ledger.read("js-9c3f6a8a5ba885b0-r1")), "the sidecar stays")

    assert_equal(len(report.removed), 2)
    var reasons = Dict[String, String]()
    for i in range(len(report.removed)):
        reasons[report.removed[i].run_id.copy()] = String(report.removed[i].reason)
    assert_equal(reasons["r2"], String(Reason.never_ran()))
    assert_equal(reasons["t1"], String(Reason.inconsistent(String(TORN))))
    assert_equal(len(report.failed), 0)
    assert_equal(len(report.left), 0)
    assert_false(exists(node.root + "/runs/.lease-js-9c3f6a8a5ba885b0-r2"))
    assert_false(exists(node.root + "/cgroup/js.slice/actions/js-9c3f6a8a5ba885b0-r2"))
    assert_false(exists(node.root + "/runs/.lease-js-9c3f6a8a5ba885b0-t1"))
    assert_false(exists(node.root + "/oci/oci-labels/js-9c3f6a8a5ba885b0-r2.json"))
    assert_false(exists(node.root + "/oci/oci-labels/js-9c3f6a8a5ba885b0-t1.json"))
    var lines = report_lines(report)
    assert_equal(lines[0], "crun: adopted job r1")
    node.remove()


# Catches: the version 1 sidecar of an agent from before the form had its version 2 members kept and taken for a run, or
# removed with another reason than the old form; it is the only sidecar here, so the text is checked for the whole pass.
def test_a_version_1_sidecar_of_the_rust_agent_is_removed_as_the_old_form() raises:
    var node = Node()
    _stage(node, "v1.json", node.name("r1"))
    _make(node, "r1")
    var adopter = _adopter(node)
    var report = adopter.recover(node.ledger())
    assert_equal(len(report.adopted), 0)
    assert_equal(len(report.removed), 1)
    assert_equal(report.removed[0].run_id, "r1")
    assert_equal(String(report.removed[0].reason), String(Reason.old_form()))
    assert_false(exists(node.root + "/runs/.lease-" + node.name("r1")))
    assert_false(exists(node.root + "/oci/oci-labels/" + node.name("r1") + ".json"))
    node.remove()


# Catches: a lease the Mojo agent wrote that the Mojo agent does not adopt after a restart (the fixture the Rust test
# `the_rust_agent_adopts_a_lease_the_mojo_agent_wrote` reads): run m1 with no disk, no GPU, a 40-bit memory, a pid
# of 22 bits and a label whose value needs the escapes of JSON is adopted as ended with its exit record, its labels
# (the escaped one too) as written.
def test_a_ledger_written_by_the_mojo_agent_is_adopted() raises:
    var node = Node()
    _stage(node, "mojo-running.json", node.name("m1"))
    _make(node, "m1")
    _ended(node, "m1", 3)
    var adopter = _adopter(node)
    var report = adopter.recover(node.ledger())
    assert_equal(len(report.adopted), 1)
    assert_equal(report.adopted[0], "m1")
    assert_equal(len(report.removed), 0)
    var run = adopter.adopted[0].copy()
    var booked = run.entry.booked.value().copy()
    assert_equal(booked.cpu_millis, 2500)
    assert_equal(booked.memory_bytes, UInt64(1) << 40)
    assert_false(Bool(booked.disk_bytes))
    assert_equal(len(booked.gpus), 0)
    assert_equal(booked.slot, 3)
    assert_equal(run.entry.supervisor.value().pid, 4194304)
    assert_equal(run.entry.labels.get("com.example/note").value(), 'a "q" b\\s\té' + chr(1))
    assert_equal(run.ended.value().exit.code, 3)
    assert_equal(run.since_ms, 1700000100000)
    node.remove()


def main() raises:
    test_a_ledger_written_by_the_rust_agent_is_adopted()
    test_a_version_1_sidecar_of_the_rust_agent_is_removed_as_the_old_form()
    test_a_ledger_written_by_the_mojo_agent_is_adopted()
    print("test_adopt_fixtures: PASS")
