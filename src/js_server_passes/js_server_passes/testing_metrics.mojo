# =============================================================================
# testing_metrics.mojo: what the tests that read the counts of a pass share: the
# text a recorder writes, the lines of one family in it, and the parts of the
# agent side's rig that the tests of the counts of retries, losses and starts
# use (a host taken out of the registry as the scaler does, a host's hello
# again, a job that retries).
#
# The port of the helpers of crates/js-lease-server/src/metrics/events_tests.rs,
# retry_tests.rs and ends_tests.rs (`remove`, `hello_again`, `retrying`,
# `series`, `counted`).
#
# Differences from the Rust code:
# - The counts are read from the text of the recorder (`Recorder.write`), the
#   one place every family is spelled, where Rust reads the atomics of the
#   recorder's fields.
# - A rig has no placement (`PassRig.tick` is the job pass and the registry's
#   advance), so a job a retry queued again is placed by the test
#   (`JobStore.place`) where Rust's tick places it.
# =============================================================================

from js_jobs import JobSpec
from js_server_metrics import Recorder
from js_types import HostId, RetryPolicy

from .testing import spec
from .testing_agent import FakeAgent
from .testing_pass import SECOND, agent_beat, grace_ns
from .testing_rig import PassRig

comptime BACKOFF_NS: UInt64 = 30_000_000_000
"""The wait before a retried job's next attempt: the policy's initial and
longest wait alike."""


def text_of(recorder: Recorder) -> String:
    """The text `recorder` writes for the events it counted."""
    var out = String()
    recorder.write(out)
    return out^


def has(text: String, line: String) -> Bool:
    """Whether `text` holds the whole line `line`."""
    return ("\n" + line + "\n") in ("\n" + text)


def expect(text: String, line: String) raises:
    """Raises when `text` does not hold the whole line `line`; the error names
    the line and the lines of its family, not the whole text."""
    if has(text, line):
        return
    var name = String(line.split("{")[0].split(" ")[0])
    var found = String()
    for other in lines_of(text, name):
        found += " | " + other
    raise Error("no line `" + line + "`; the family holds:" + found)


def lines_of(text: String, family: String) -> List[String]:
    """The samples of `family` in `text` (a series, a bucket, a sum or a count
    of it, not its `HELP` or `TYPE`), each as written, in the order written."""
    var out = List[String]()
    for line in text.split("\n"):
        if line.startswith(family):
            out.append(String(line))
    return out^


def counted(text: String, family: String) -> List[String]:
    """The samples of `family` in `text` that count above zero, each as
    written."""
    var out = List[String]()
    for line in lines_of(text, family):
        if not line.endswith(" 0"):
            out.append(line.copy())
    return out^


def retrying(max_attempts: UInt32) raises -> JobSpec:
    """A job that retries the ends that retry: `max_attempts` attempts,
    `BACKOFF_NS` between."""
    return spec(
        Optional[RetryPolicy](
            RetryPolicy(
                max_attempts=max_attempts,
                initial_backoff_ns=Optional[UInt64](BACKOFF_NS),
                max_backoff_ns=Optional[UInt64](BACKOFF_NS),
            )
        )
    )


def remove_host(rig: PassRig, host: String) raises:
    """Takes `host` out of the registry as the scaler does when its provider
    reads it gone: drained, released, removed, and its row deleted, which the
    job pass reads as absent."""
    var id = HostId.new(host)
    rig.server.registry.drain(id)
    rig.server.registry.release_host(id)
    rig.server.registry.remove(id)
    var row = rig.jobs[].read_node(id).value().copy()
    if not rig.jobs[].forget_node(id, row.version):
        raise Error("the row of " + host + " was not forgotten")


def hello_again(mut rig: PassRig, host: String) raises:
    """`host` says hello again, past the grace, and its first listing, from a
    fresh agent, names no job: each starting or running job it held is not
    listed."""
    rig.advance(grace_ns() + SECOND)
    rig.register(host, True)
    var fresh = FakeAgent(host)
    agent_beat(rig, fresh)
