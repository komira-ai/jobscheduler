# =============================================================================
# test_adopt_report.mojo: what the start-up pass says of the leases it went
# over: the text of each reason, the line for each lease, and the leases of
# this agent whose sidecars it could not read, given to the lifecycle.
#
# Ports: the tests of crates/js-agent/src/crun/adopt_tests.rs
#   each_reason_for_a_removal_reads_differently,
#   the_pass_over_the_ledger_is_told_in_one_line_for_each_lease and
#   the_unread_leases_are_this_agents_sidecars_that_cannot_be_read.
#
# Differences from the Rust tests: the sidecar files of the last are written in
# the test's own directory; the file whose name is not text (`js-\xff.json`) is
# not ported, a Mojo `String` holds UTF-8.
#
# Catches: see the line before each test.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_agent_crun.adopt import UnreadLease, report_lines, unread_leases
from js_agent_crun.fake import Node
from js_agent_crun.ledger_types import Failed, Left, Reason, Removed, SweepReport
from js_agent_crun.names import container_name
from js_types import TextMap


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


# Catches: reasons that read alike or say nothing: each reason of a removal has its own text, and the one that holds a
# cause carries it.
def test_each_reason_for_a_removal_reads_differently() raises:
    var texts = List[String]()
    texts.append(String(Reason.old_form()))
    texts.append(String(Reason.never_ran()))
    texts.append(String(Reason.inconsistent("the cgroup is gone")))
    texts.append(String(Reason.no_record()))
    assert_true("the cgroup is gone" in texts[2])
    for at in range(len(texts)):
        for other in range(len(texts)):
            assert_true(at == other or texts[at] != texts[other], texts[at])
    assert_equal(texts[0], "its record is of an old form")
    assert_equal(texts[1], "its container never started")
    assert_equal(texts[3], "nothing records it")


# Catches: a start that says nothing of what it did to the leases it found: one line for each run adopted, each lease
# removed with its reason, each lease that could not be removed and each lease whose sidecar this agent cannot read, none
# for another agent's lease, and no line for a pass that did nothing.
def test_the_pass_over_the_ledger_is_told_in_one_line_for_each_lease() raises:
    assert_equal(len(report_lines(SweepReport())), 0)
    var report = SweepReport()
    report.adopted.append("r1")
    report.removed.append(Removed("r2", "js-x-r2", TextMap(), Reason.never_ran()))
    report.failed.append(Failed("r3", "js-x-r3", "busy"))
    report.left.append(Left.malformed("/store/oci-labels/js-x-r4.json", "its form is version 3"))
    report.left.append(Left.foreign("/store/oci-labels/js-y-r5.json", "y"))
    var lines = report_lines(report)
    assert_equal(len(lines), 4)
    assert_equal(lines[0], "crun: adopted job r1")
    assert_equal(lines[1], "crun: removed the lease of job r2: its container never started")
    assert_equal(lines[2], "crun: could not remove the lease of job r3: busy")
    assert_equal(
        lines[3],
        "crun: left the lease js-x-r4 alone: its sidecar cannot be read (its form is version 3), so its job, if it still"
        " runs, is neither taken over nor stopped",
    )


# Catches: a lease of this agent's left out of the leases given to the lifecycle (its job's provider sources would be
# released) and a file of another agent's taken for one of this agent's (its run's sources would be kept for ever): a
# sidecar named for a lease of this agent, with the version its file says (none when it says none); not another agent's
# lease, another agent's sidecar, a file with no name, one that is not a sidecar's `.json`, or one that names no run this
# agent could have made a lease for.
def test_the_unread_leases_are_this_agents_sidecars_that_cannot_be_read() raises:
    var node = Node()
    var at = node.root + "/"
    var mine = container_name("agent-a", "r1")
    var blank = container_name("agent-a", "r2")
    var theirs = container_name("agent-b", "r3")
    _write(at + mine + ".json", '{"version":3,"new":1}')
    _write(at + blank + ".json", "not json")
    var why = "its form is version 3"
    var prefix = String(mine[byte=0 : mine.byte_length() - 2])
    var left = List[Left]()
    left.append(Left.malformed(at + mine + ".json", why))
    left.append(Left.malformed(at + blank + ".json", why))
    left.append(Left.malformed(at + theirs + ".json", why))
    left.append(Left.malformed(at + mine + ".txt", why))
    left.append(Left.malformed(at + prefix + "a b.json", why))
    left.append(Left.malformed("/", why))
    left.append(Left.foreign(at + mine + ".json", "agent-b"))
    var found = unread_leases(left, "agent-a")
    assert_equal(len(found), 2)
    assert_true(found[0] == UnreadLease("r1", mine.copy(), Optional[UInt64](3), why.copy()))
    assert_true(found[1] == UnreadLease("r2", blank.copy(), None, why.copy()))
    assert_equal(len(unread_leases(left, "agent-c")), 0)
    node.remove()


def main() raises:
    test_each_reason_for_a_removal_reads_differently()
    test_the_pass_over_the_ledger_is_told_in_one_line_for_each_lease()
    test_the_unread_leases_are_this_agents_sidecars_that_cannot_be_read()
    print("test_adopt_report: PASS")
