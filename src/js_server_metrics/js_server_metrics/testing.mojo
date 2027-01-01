# =============================================================================
# testing.mojo: the events and the procfs the tests of the metrics share.
#
# The port of the fixture of crates/js-lease-server/src/metrics/tests.rs (the
# events the recorder is told of, in `fixture`) and of `procfs` and `known` of
# process_tests.rs.
#
# This module is in the package, not in `tests/`, so that the tests of the
# package and of `js_server` build on one copy and its lines are measured.
#
# Differences from the Rust code:
# - The five ended jobs are told to `job_ended` by their state and reason (the
#   ends the records of the Rust fixture come to), as the package sits below
#   `js_jobs`.
# - A scratch directory is `std.tempfile.mkdtemp`'s.
# =============================================================================

from std.os import mkdir
from std.os.path import realpath
from std.tempfile import mkdtemp

from js_types import CallbackAnswer, FailureClass, Os

from .kinds import (
    AgentRoute,
    MemoryEnd,
    PlacedClass,
    PlacementPass,
    RetryOutcome,
    StreakChange,
    SubmitPhase,
    TablesFrom,
)
from .process import Reading, Span
from .recorder import Recorder

comptime BOOT: UInt64 = 1_800_000_000
"""The boot time of the host of the known procfs, in seconds since the epoch."""


def ms(n: UInt64) -> UInt64:
    """`n` milliseconds in nanoseconds."""
    return n * 1_000_000


def secs(n: UInt64) -> UInt64:
    """`n` seconds in nanoseconds."""
    return n * 1_000_000_000


def feed_known_events(recorder: Recorder):
    """Tells `recorder` the events of the golden: the five ends of jobs, three
    placements of each class, three starts, a start failure of each code, two
    losses, three retries of the host's start, one of a loss, two of memory and
    two of the host's memory, two exhausted, a failed write, two job passes,
    the passes' sources, a submit's two phases, the refusals, the starts an
    agent refused, the streaks, the brake, the bodies over the cap, the unknown
    jobs, the callback answers, three launches of the pool `gpu`, three
    requests and three placement passes."""
    recorder.job_ended("succeeded", "exit", MemoryEnd.Never, MemoryEnd.Never)
    recorder.job_ended("failed", "exit", MemoryEnd.Never, MemoryEnd.Never)
    recorder.job_ended("lost", "host-lost", MemoryEnd.Never, MemoryEnd.Never)
    recorder.job_ended("cancelled", "cancelled", MemoryEnd.Never, MemoryEnd.Never)
    recorder.job_ended("failed-to-start", "no-capacity", MemoryEnd.Never, MemoryEnd.Never)
    recorder.job_placed_as(secs(1), PlacedClass.PrCheck)
    recorder.job_placed_as(secs(45), PlacedClass.Release)
    recorder.job_placed_as(secs(200), PlacedClass.MergeQueue)
    recorder.job_started(Optional[Os](Os.Linux), ms(80))
    recorder.job_started(Optional[Os](Os.Linux), secs(3))
    recorder.job_started(Optional[Os](Os.Macos), secs(90))
    recorder.start_failed("no-capacity")
    recorder.start_failed("start-timeout")
    recorder.start_failed("exclusive-not-ready")
    recorder.start_failed("agent-refused")
    recorder.start_failed("input-unavailable")
    recorder.job_lost()
    recorder.job_lost()
    for _ in range(3):
        recorder.job_retried(RetryOutcome.StartFailed)
    recorder.job_retried(RetryOutcome.HostLost)
    for _ in range(2):
        recorder.job_retried(RetryOutcome.Memory)
    for _ in range(2):
        recorder.job_retried(RetryOutcome.HostMemory)
    for _ in range(2):
        recorder.attempts_exhausted()
    recorder.store_write_failed()
    recorder.job_pass_took(ms(3))
    recorder.job_pass_took(ms(30))
    for times in range(1, 5):
        for _ in range(times):
            recorder.job_tables(TablesFrom(_v=UInt8(times - 1)))
    recorder.submit_phase(SubmitPhase.Validation, 50_000)
    recorder.submit_phase(SubmitPhase.InsertTransaction, ms(2))
    for _ in range(3):
        recorder.placement_refused("host-a", "cpu")
    recorder.placement_refused("host-a", "predicted-memory")
    for _ in range(2):
        recorder.placement_refused("host-b", "booked-memory")
    for _ in range(2):
        recorder.start_refused("host-a", "no-capacity")
    recorder.start_refused("host-b", "input-not-allowed")
    recorder.host_start_streak("host-a", StreakChange.HeldBack)
    for _ in range(2):
        recorder.host_start_streak("host-a", StreakChange.ProbeRefused)
    recorder.host_start_streak("host-b", StreakChange.Recovered)
    # Two passes held by the brake, then one not, then one holding three
    # hosts: the counter counts the held passes, and the gauge is the last
    # pass's.
    recorder.absent_brake(4)
    recorder.absent_brake(2)
    recorder.absent_brake(0)
    recorder.absent_brake(3)
    recorder.agent_body_too_large(AgentRoute.Hello)
    for _ in range(2):
        recorder.agent_body_too_large(AgentRoute.Heartbeat)
    recorder.unknown_jobs_found("host-a", 3)
    recorder.unknown_jobs_found("host-a", 2)
    for _ in range(2):
        recorder.unknown_listing_guarded("host-b")
    recorder.callback_answered(CallbackAnswer.Delivered())
    for _ in range(2):
        recorder.callback_answered(CallbackAnswer.Abandoned())
    for _ in range(3):
        recorder.callback_answered(CallbackAnswer.Failed(FailureClass.Failed))
    for _ in range(4):
        recorder.callback_answered(CallbackAnswer.Failed(FailureClass.RefusedAddress))
    recorder.acquire_answered("gpu", True)
    recorder.acquire_answered("gpu", False)
    recorder.acquire_answered("gpu", False)
    var beat = "/v1/agent/heartbeat"
    recorder.request_served(beat, ms(3), 31, 4)
    recorder.request_served("GetJob", ms(2), 1, 1)
    recorder.request_served(beat, ms(40), 27, 3)
    recorder.placement_pass_took(PlacementPass.Always, ms(20), 5, 2)
    recorder.placement_pass_took(PlacementPass.IfChanged, ms(1), 0, 0)
    recorder.placement_pass_took(PlacementPass.IfChanged, ms(3), 3, 1)


def scratch() raises -> String:
    """A new empty directory for a test, as its real path."""
    return realpath(mkdtemp())


def stat_line(comm: String, utime: String, stime: String, start: String) -> String:
    """A `self/stat` line of a process named `comm` that spent `utime` and
    `stime` ticks and started `start` ticks after boot; every other field is 0.
    Fields are numbered as proc(5) numbers them, the pid first."""
    var fields = List[String]()
    for _ in range(50):
        fields.append("0")
    fields[0] = "S"
    fields[14 - 3] = utime
    fields[15 - 3] = stime
    fields[22 - 3] = start
    var joined = String()
    for i in range(len(fields)):
        if i > 0:
            joined += " "
        joined += fields[i]
    return "4242 (" + comm + ") " + joined + "\n"


def status_text(rss: String) -> String:
    """A `self/status` whose `VmRSS` line reads `rss`."""
    return "Name:\tjs-lease-server\nVmPeak:\t  99999 kB\nVmRSS:\t" + rss + "\nThreads:\t9\n"


def host_stat(btime: String) -> String:
    """The host's `stat`, booted at `btime`."""
    return "cpu  1 2 3 4\nintr 9\nctxt 7\nbtime " + btime + "\nprocesses 12\n"


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def procfs_of(
    stat: Optional[String],
    status: Optional[String],
    host: Optional[String],
    fds: Int,
) raises -> String:
    """A procfs in a new scratch directory: `self/stat`, `self/status` and the
    host's `stat` (each absent for none), and `self/fd` with `fds` entries (no
    such directory for -1). Its root."""
    var root = scratch()
    mkdir(root + "/self")
    if fds >= 0:
        mkdir(root + "/self/fd")
        for fd in range(fds):
            _write(root + "/self/fd/" + String(fd), "")
    if stat:
        _write(root + "/self/stat", stat.value())
    if status:
        _write(root + "/self/status", status.value())
    if host:
        _write(root + "/stat", host.value())
    return root^


def known_stat() -> String:
    """The `self/stat` of `known_procfs`: a process named `js (lease) server`."""
    return stat_line("js (lease) server", "250", "125", "12345")


def known_procfs() raises -> String:
    """The procfs of a process named with spaces and parentheses that spent
    2.5 s of user time and 1.25 s of system time, started 123.45 s after a boot
    at `BOOT`, holds 10 MiB resident and three descriptors: what `known`
    reads."""
    return procfs_of(
        Optional[String](known_stat()),
        Optional[String](status_text("   10240 kB")),
        Optional[String](host_stat("1800000000")),
        3,
    )


def known() -> Reading:
    """What the collector reads of `known_procfs`."""
    return Reading(
        Optional[Span](Span(3, 750_000_000)),
        Optional[UInt64](3),
        Optional[UInt64](10 << 20),
        Optional[Span](Span(BOOT + 123, 450_000_000)),
    )
