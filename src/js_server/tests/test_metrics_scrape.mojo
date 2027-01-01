# =============================================================================
# test_metrics_scrape.mojo: the text of a scrape of a known state, and what a
# scrape reads.
#
# Ported from crates/js-lease-server/src/metrics/tests.rs:
# `the_text_of_a_known_state_is_the_golden`, `an_ended_job_is_counted_under_no_
# state`, `the_text_holds_no_job_id_or_token`, `the_scrape_counts_the_pending_
# callbacks`, `without_the_job_tables_no_job_family_is_written` and
# `a_scrape_without_the_job_tables_reads_the_hosts_alone`; and from
# telemetry_tests.rs `a_scrape_reads_the_telemetry_of_the_placer` (the
# placer's own telemetry is read in js_placer's tests; here the scrape reads
# the views a caller hands it).
#
# Differences from the Rust tests: the rig is js_server_passes' `PassRig` (its
# registry takes a hello as the route does); the rig's store clock advances
# with each commit as the Rust fixture's does, so the wait of the oldest
# queued job is the same 90.064 s.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    CallbackKey,
    JobCallback,
    JobEnd,
    JobId,
    JobSpec,
    JobState,
    NewJob,
    Output,
    StartFailure,
)
from js_jobs import Booked
from js_placer import Telemetry
from js_server.metrics_render import render
from js_server.metrics_snapshot import (
    JobsRead,
    JobsSeen,
    PlacerViews,
    Snapshot,
    combine,
    read_jobs,
)
from js_server.metrics_testing import known_telemetry
from js_server_metrics import Process, Recorder, write_process
from js_server_metrics.testing import feed_known_events, known_procfs
from js_server_passes.limits import JobLimits
from js_server_passes.testing import booked_share, exited, placed, spec
from js_server_passes.testing_rig import PassRig
from js_types import HostId, SigningKey

comptime _GOLDEN = "golden/golden.prom"
comptime _TOKEN = "s3cret-client-token"


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


struct Fixture(Movable):
    """A rig in the state of the Rust fixture, the recorder told its events and
    a procfs."""

    var rig: PassRig
    var recorder: Recorder
    var ids: List[String]
    var procfs: String

    def __init__(out self, var rig: PassRig, var ids: List[String], var procfs: String):
        self.rig = rig^
        self.recorder = Recorder()
        self.ids = ids^
        self.procfs = procfs^


def _fixture() raises -> Fixture:
    var rig = PassRig.clocked(JobLimits.default())
    for host in ["host-a", "host-b", "host-c", "host-d"]:
        rig.register(String(host), True)
    var ids = List[String]()
    var queued = rig.queue("alpha-queued", spec(None))
    ids.append("alpha-queued")
    for id in ["bravo-placed", "charlie-starting", "delta-running", "echo-ok", "foxtrot-bad", "golf-gone"]:
        _ = rig.place(String(id), "host-a")
        ids.append(String(id))
    var jobs = rig.jobs.copy()
    var starting = JobId.parse("charlie-starting")
    _ = jobs[].transition(starting, JobState.Placed, JobState.Starting)
    for id in ["delta-running", "echo-ok", "foxtrot-bad", "golf-gone"]:
        var job = JobId.parse(String(id))
        _ = jobs[].transition(job, JobState.Placed, JobState.Starting)
        _ = jobs[].transition(job, JobState.Starting, JobState.Running)
    _ = jobs[].end_job(JobId.parse("echo-ok"), exited(0))
    _ = jobs[].end_job(JobId.parse("foxtrot-bad"), exited(1))
    _ = jobs[].end_job(JobId.parse("golf-gone"), JobEnd.lost())
    var cancelled = rig.queue("hotel-cancelled", spec(None))
    ids.append("hotel-cancelled")
    _ = jobs[].request_cancel(cancelled)
    rig.advance(85 * 1_000_000_000)
    _ = rig.queue("kilo-young", spec(None))
    ids.append("kilo-young")
    rig.advance(5 * 1_000_000_000)
    var refused = rig.queue("india-refused", spec(None))
    ids.append("india-refused")
    _ = jobs[].end_job(refused, JobEnd.failed_to_start(StartFailure.NoCapacity))
    _ = placed(jobs[], "juliet-whole", "host-c", spec(None), Booked.whole_host())
    ids.append("juliet-whole")
    rig.server.registry.drain(HostId.new("host-d"))
    var fixture = Fixture(rig^, ids^, known_procfs())
    feed_known_events(fixture.recorder)
    return fixture^


def _snapshot(ref fixture: Fixture, known_placer: Bool) raises -> Snapshot:
    var views = PlacerViews()
    if known_placer:
        views.telemetry = Optional[Telemetry](known_telemetry())
    var read = Optional[JobsRead](read_jobs(fixture.rig.jobs[]))
    return combine(fixture.rig.server.registry.hosts(), read^, views^)


def _scraped(ref fixture: Fixture) raises -> String:
    var seen = _snapshot(fixture, True)
    var text = render(seen, fixture.recorder)
    write_process(text, Process.start(fixture.procfs).read())
    return text^


def _first_difference(got: String, want: String) -> String:
    """The first line on which two texts differ, each side, for a failure's
    message."""
    var a = got.split("\n")
    var b = want.split("\n")
    for i in range(min(len(a), len(b))):
        if a[i] != b[i]:
            return "line " + String(i + 1) + ": got `" + String(a[i]) + "` want `" + String(b[i]) + "`"
    return "lengths " + String(len(a)) + " and " + String(len(b))


def test_the_text_of_a_known_state_is_the_golden() raises:
    """The whole text of a scrape of a known state, the placer's figures fixed
    and the process's read from a procfs, is golden.prom byte for byte: the
    jobs by state, the older queued job's wait, each host booked and free with
    host-a past its shape and host-c booked whole, host-d draining, every event
    the recorder was told, the placement families and the process's."""
    var fixture = _fixture()
    var got = _scraped(fixture)
    var want = _read(_GOLDEN)
    assert_true(got == want, _first_difference(got, want))


def test_an_ended_job_is_counted_under_no_state() raises:
    """A job that ended is counted under no state and leaves the oldest queued
    wait as it was."""
    var seen = JobsSeen()
    seen.count(JobState.Succeeded, 9_000_000_000)
    seen.count(JobState.failed_to_start(StartFailure.NoCapacity), 9_000_000_000)
    var clean = JobsSeen()
    for i in range(4):
        assert_equal(seen.by_state[i], clean.by_state[i])
    assert_equal(seen.oldest_queued_ns, UInt64(0))


def test_the_text_holds_no_job_id_or_token() raises:
    """The text names none of the fixture's job ids or the client token: a
    scrape shows states, codes, hosts, pools and marks only."""
    var fixture = _fixture()
    var text = _scraped(fixture)
    for i in range(len(fixture.ids)):
        assert_false(fixture.ids[i] in text, fixture.ids[i])
    assert_false(String(_TOKEN) in text)


def test_the_scrape_counts_the_pending_callbacks() raises:
    """The gauge counts the completion callbacks pending in the store: none
    for the fixture, one for a job that asks for one and ended, none again for
    one that has not ended (armed, not pending)."""
    var fixture = _fixture()
    assert_true("\njs_callback_pending 0\n" in _scraped(fixture))
    for pair in [("pending-ended", True), ("pending-armed", False)]:
        var job = spec(None)
        var bytes = List[UInt8]()
        for _ in range(32):
            bytes.append(5)
        job.callback = Optional[JobCallback](
            JobCallback("https://hooks.example/x", CallbackKey.Key(SigningKey.new(bytes^)), Optional[UInt32]())
        )
        var id = fixture.rig.queue(String(pair[0]), job^)
        if pair[1]:
            _ = fixture.rig.jobs[].request_cancel(id)
    assert_true("\njs_callback_pending 1\n" in _scraped(fixture))


def test_without_the_job_tables_no_job_family_is_written() raises:
    """A server without the job tables writes no job family, whatever its
    hosts, and still writes the event families, at zero."""
    var text = render(Snapshot(), Recorder())
    assert_false("js_jobs{" in text)
    assert_false("js_queue_oldest_age_seconds" in text)
    assert_false("js_callback_pending" in text)
    assert_true("\njs_job_placements_total 0\n" in text)
    assert_true("\njs_jobs_lost_total 0\n" in text)


def test_a_scrape_without_the_job_tables_reads_the_hosts_alone() raises:
    """With no job tables read, a scrape has its hosts, booked nothing and all
    free, live, and no job part, curves, telemetry or memory shadow."""
    var rig = PassRig.clocked(JobLimits.default())
    rig.register("host-a", True)
    var seen = combine(rig.server.registry.hosts(), Optional[JobsRead](), PlacerViews())
    assert_false(Bool(seen.jobs))
    assert_false(Bool(seen.curves))
    assert_false(Bool(seen.telemetry))
    assert_false(Bool(seen.memory))
    assert_equal(len(seen.hosts), 1)
    ref host = seen.hosts[0]
    assert_equal(host.host.as_str(), "host-a")
    assert_equal(host.cpu.booked, UInt64(0))
    assert_equal(host.cpu.free, UInt64(8000))
    assert_equal(host.memory.booked, UInt64(0))
    assert_equal(host.memory.free, UInt64(17_179_869_184))
    assert_equal(host.cpu_flat, UInt64(0))
    assert_equal(host.memory_flat, UInt64(0))
    assert_true(host.live)
    assert_false(Bool(host.mark))
    assert_false(Bool(host.cpu_sum))
    assert_false(Bool(host.memory_sum))


def test_a_scrape_reads_the_telemetry_the_caller_hands_it() raises:
    """The views a caller read of the placer are in the snapshot: none for a
    caller with no placer, and the telemetry it gave otherwise."""
    var rig = PassRig.clocked(JobLimits.default())
    rig.register("host-a", True)
    var bare = combine(rig.server.registry.hosts(), Optional[JobsRead](), PlacerViews())
    assert_false(Bool(bare.telemetry))
    var views = PlacerViews()
    views.telemetry = Optional[Telemetry](known_telemetry())
    var seen = combine(rig.server.registry.hosts(), Optional[JobsRead](), views^)
    assert_true(Bool(seen.telemetry))
    assert_equal(seen.telemetry.value().counters.admitted, UInt64(7))


def main() raises:
    test_the_text_of_a_known_state_is_the_golden()
    test_an_ended_job_is_counted_under_no_state()
    test_the_text_holds_no_job_id_or_token()
    test_the_scrape_counts_the_pending_callbacks()
    test_without_the_job_tables_no_job_family_is_written()
    test_a_scrape_without_the_job_tables_reads_the_hosts_alone()
    test_a_scrape_reads_the_telemetry_the_caller_hands_it()
    print("test_metrics_scrape: PASS")
