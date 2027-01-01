# =============================================================================
# test_adopted_spec.mojo: the container of an adopted run and what a
# container's end becomes: how the log and the init's report read an exit, the
# text of a tail, and the exit with the kernel's account of an OOM kill.
#
# Ports: the tests of crates/js-agent/src/crun/tests.rs that pin `exit_of`,
# `end_of`, `log_tail_of`, `concluded` and `adopted_spec`, and from
# crates/js-agent/tests/crun_stand_in/adopt.rs the end half of
# a_job_that_exited_while_no_agent_ran_is_reported_with_its_code_and_tail
# (the code 5, the tails `to-stdout` and `to-stderr`).
#
# Differences from the Rust tests: the cgroup is a directory of the test's
# with a `memory.events` the test writes; `lossy_text` replaces each invalid
# byte by its own character (see adopted_spec.mojo), so the test of a tail with
# an invalid byte counts one. The warning `end_of` logs is the `Conclusion`'s.
#
# Catches: see the line before each test.
# =============================================================================

from std.os import makedirs
from std.testing import assert_equal, assert_false, assert_true

from js_agent_crun.adopted_spec import (
    EXEC_ROOT,
    KILLED,
    NOT_RUN,
    adopted_spec,
    conclude,
    ended_as,
    log_tail_of,
    text_of,
)
from js_agent_crun.lease_dirs import lease_dirs
from js_agent_crun.fake import Node
from js_contain import CrunDriver, Isolation, LeaseCgroup, report_path
from js_supervise import LogTail, RunEnd, StreamTail
from js_wire.limits import MAX_LOG_STREAM_LEN


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _tail(written: String, err: String) -> LogTail:
    """A capture of `written` and `err`, each written in full."""
    return LogTail(
        StreamTail(_bytes(written), UInt64(written.byte_length()), False),
        StreamTail(_bytes(err), UInt64(err.byte_length()), False),
    )


# Catches: a rebuilt container that is not the lease's (a stop, an end or a pid ask would go to another name or
# directory): the name, image, directory, cgroup, input root, upper and work are the lease's; the isolation is contained;
# nothing else is set.
def test_the_spec_of_an_adopted_run_names_its_lease() raises:
    var lease = lease_dirs("/scratch", Optional[String]("/runs"), "js-x-r1")
    var spec = adopted_spec("js-x-r1", "sha256:abc", lease, "/js.slice/actions/js-x-r1")
    assert_equal(spec.name, "js-x-r1")
    assert_equal(spec.image, "sha256:abc")
    assert_equal(spec.image_digest, "sha256:abc")
    assert_equal(spec.dir, "/runs/.lease-js-x-r1")
    assert_equal(spec.cgroup_parent, "/js.slice/actions/js-x-r1")
    assert_equal(spec.input_root, "/runs/.lease-js-x-r1/root")
    assert_equal(spec.upper, "/runs/.lease-js-x-r1/upper")
    assert_equal(spec.overlay_work, "/runs/.lease-js-x-r1/work")
    assert_equal(spec.exec_root, String(EXEC_ROOT))
    assert_true(spec.isolation == Isolation.CONTAINED)
    assert_equal(len(spec.argv) + len(spec.env) + len(spec.mounts) + len(spec.devices) + len(spec.shared), 0)
    assert_false(spec.fuse or spec.fuse_device or Bool(spec.mounted_root))
    assert_equal(lease.home, "/runs/.lease-js-x-r1/rw/home")


# Catches: a container that exited 0 read as not run, or one `crun` could not run read as an exit, or an error in the log
# ignored: exit 0 is 0 whatever the log says; another code is the code unless the log or the init's report hold an error
# (then it did not run: `exited <code>`); a failure of `crun` is a container that did not run, with its words.
def test_an_exit_is_read_with_the_log_and_the_init_report() raises:
    var node = Node()
    var lease = node.root + "/runs/lease"
    makedirs(lease, exist_ok=True)
    var plain = ended_as(lease, RunEnd.Exited(5))
    assert_equal(plain.code, 5)
    assert_false(Bool(plain.words))
    _write(CrunDriver.log_path(lease), '{"level":"error","msg":"no such file"}\n')
    assert_equal(ended_as(lease, RunEnd.Exited(0)).code, 0, "exit 0 is 0")
    assert_false(Bool(ended_as(lease, RunEnd.Exited(0)).words))
    var logged = ended_as(lease, RunEnd.Exited(5))
    assert_equal(logged.code, NOT_RUN)
    assert_equal(logged.words.value(), "exited 5")
    _write(CrunDriver.log_path(lease), '{"level":"warning","msg":"slow"}\n')
    assert_false(Bool(ended_as(lease, RunEnd.Exited(5)).words), "a warning is no error")
    _write(report_path(lease), "cannot exec /bin/x\n")
    assert_equal(ended_as(lease, RunEnd.Exited(5)).words.value(), "exited 5", "the init's report")
    var failed = ended_as(lease, RunEnd.Failed("the supervisor ended without an exit record"))
    assert_equal(failed.code, NOT_RUN)
    assert_equal(failed.words.value(), "the supervisor ended without an exit record")
    node.remove()


# Catches: a tail that is not the run's (lost bytes, a wrong flag, a cut in a character, words of a container that did not
# run that run into the last line): each stream is its text; the words of a container that did not run end the standard
# error on a line of their own; a tail over the limit keeps its end, cut at a character, and says so; a ring that dropped
# bytes skips the rest of a character it began in, and says so.
def test_the_tail_of_a_run_is_its_text_with_the_words_of_a_container_that_did_not_run() raises:
    var plain = log_tail_of(_tail("to-stdout\n", "to-stderr\n"), None)
    assert_equal(plain.stdout, "to-stdout\n")
    assert_equal(plain.stderr, "to-stderr\n")
    assert_false(plain.truncated)
    var said = log_tail_of(_tail("", "partial"), Optional[String]("exited 5  \n"))
    assert_equal(said.stderr, "partial\ncrun: exited 5\n")
    var alone = log_tail_of(_tail("", ""), Optional[String]("exited 5"))
    assert_equal(alone.stderr, "crun: exited 5\n")
    var long = String("é") * MAX_LOG_STREAM_LEN
    var cut = text_of(_bytes(long), False)
    assert_true(cut.cut)
    assert_true(cut.text.byte_length() <= MAX_LOG_STREAM_LEN)
    assert_true(cut.text.byte_length() >= MAX_LOG_STREAM_LEN - 1)
    assert_equal(text_of(_bytes("abc"), False).text, "abc")
    var ring = List[UInt8]()
    ring.append(0xA9)
    ring.extend(Span(String("ok").as_bytes()))
    var started = text_of(ring, True)
    assert_equal(started.text, "ok")
    var dropped = LogTail(StreamTail(ring.copy(), 9, False), StreamTail())
    var ended = log_tail_of(dropped, None)
    assert_equal(ended.stdout, "ok")
    assert_true(ended.truncated, "a tail that dropped bytes is cut")
    var invalid = List[UInt8]()
    invalid.append(0xFF)
    assert_equal(text_of(invalid, False).text, chr(0xFFFD))


# Catches: an exit that hides an OOM kill or invents one: no events, or no kill in them, leave the exit as `crun` gave it;
# a kill at the lease's own limit is a kill (137, flagged); a kill for no limit of the lease's is the host's memory, the
# exit unflagged; events that cannot be read say nothing of a kill, with the reason kept for the log; a container that did
# not run is 126.
def test_an_end_is_the_exit_with_the_kernels_account_of_an_oom_kill() raises:
    var node = Node()
    var cgroup = LeaseCgroup.at(node.root + "/cgroup", "/js.slice/actions", "js-x-r1")
    makedirs(cgroup.dir(), exist_ok=True)
    var plain = conclude(ended_as(node.root, RunEnd.Exited(5)), _tail("o\n", "e\n"), cgroup, None)
    assert_equal(plain.exit.code, 5)
    assert_false(plain.exit.oom_killed)
    assert_false(plain.host_memory)
    assert_true(Bool(plain.warning), "no memory.events to read")
    assert_true("never as an OOM kill" in plain.warning.value())
    assert_equal(plain.tail.stdout, "o\n")
    _write(cgroup.dir() + "/memory.events", "max 0\noom 0\noom_kill 0\n")
    var none = conclude(ended_as(node.root, RunEnd.Exited(5)), _tail("", ""), cgroup, None)
    assert_equal(none.exit.code, 5)
    assert_false(Bool(none.warning))
    _write(cgroup.dir() + "/memory.events", "max 3\noom 1\noom_kill 2\n")
    var own = conclude(ended_as(node.root, RunEnd.Exited(5)), _tail("", ""), cgroup, None)
    assert_equal(own.exit.code, KILLED)
    assert_true(own.exit.oom_killed)
    assert_false(own.host_memory)
    _write(cgroup.dir() + "/memory.events", "max 0\noom 0\noom_kill 1\n")
    var busy = conclude(ended_as(node.root, RunEnd.Exited(5)), _tail("", ""), cgroup, Optional[UInt64](0))
    assert_equal(busy.exit.code, 5)
    assert_false(busy.exit.oom_killed)
    assert_true(busy.host_memory)
    var not_run = conclude(ended_as(node.root, RunEnd.Failed("no crun")), _tail("", ""), cgroup, None)
    assert_equal(not_run.exit.code, NOT_RUN)
    assert_equal(not_run.tail.stderr, "crun: no crun\n")
    node.remove()


def main() raises:
    test_the_spec_of_an_adopted_run_names_its_lease()
    test_an_exit_is_read_with_the_log_and_the_init_report()
    test_the_tail_of_a_run_is_its_text_with_the_words_of_a_container_that_did_not_run()
    test_an_end_is_the_exit_with_the_kernels_account_of_an_oom_kill()
    print("test_adopted_spec: PASS")
