# =============================================================================
# test_metrics_oldest.mojo: the longest wait of the oldest queued job between
# two scrapes: what each pass over the queued jobs found before it placed,
# kept by the recorder at its largest and set back by each scrape, of every
# pass and of the passes that found an open host with room on the CPU for that
# job.
#
# The port of crates/js-lease-server/src/metrics/oldest_tests.rs:
# `a_wait_placed_between_two_scrapes_shows_in_the_longest_wait_once` and
# `a_job_no_host_has_cpu_for_waits_without_room_and_the_scrapes_own_reading_counts`;
# `the_recorder_keeps_the_longest_wait_until_a_take_sets_it_back` of that file
# is in js_server_metrics' test_recorder.mojo, and the pass sink that tells the
# recorder the wait is tested in js_server_passes' test_metrics_sink.mojo.
#
# Differences from the Rust tests: the server is the rig of the placement
# engine's tests (`testing_engine.Rig`), whose pass over the queued jobs
# (`place_jobs`) is what a heartbeat's poke runs in Rust; a scrape is the
# render of the snapshot a caller reads (`combine`, `read_jobs`), over the
# recorder the rig's `PassMetrics` counts into; the wait the host has no CPU
# for is 64 cores, where Rust's is 9 of a host of 8.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobId, JobState, Needs
from js_server.metrics_render import render
from js_server.metrics_snapshot import JobsRead, combine, placer_views, read_jobs
from js_server_metrics import Recorder
from js_server_passes.place import place_jobs
from js_server_passes.testing import spec
from js_server_passes.testing_engine import Rig
from js_server_passes.testing_place import queue, queue_spec, served, state
from js_types import Resources


def _scrape(r: Rig, recorder: Recorder) raises -> List[String]:
    """The values of a scrape of `r` read with `recorder`: the oldest queued
    job's wait, the longest since the last scrape, and the longest while an open
    host had CPU free for it."""
    var read = Optional[JobsRead](read_jobs(r.jobs[]))
    var seen = combine(r.registry().hosts(), read^, placer_views(r.placer()))
    var text = render(seen, recorder)
    var names = List[String]()
    names.append("js_queue_oldest_age_seconds")
    names.append("js_queue_oldest_age_seconds_max")
    names.append("js_queue_oldest_age_seconds_while_free_cpu")
    var out = List[String]()
    for name in names:
        var found = False
        for line in text.split("\n"):
            var parts = String(line).split(" ")
            if len(parts) == 2 and parts[0] == name:
                out.append(String(parts[1]))
                found = True
        assert_true(found, "no " + name + " in:\n" + text)
    return out^


def _nanos(seconds: String) raises -> Int:
    """The nanoseconds of a scrape's seconds text, a whole number of seconds
    and up to nine digits after the point."""
    var parts = seconds.split(".")
    var whole = Int(String(parts[0]))
    var fraction = String()
    if len(parts) == 2:
        fraction = String(parts[1])
    while len(fraction.as_bytes()) < 9:
        fraction += "0"
    return whole * 1_000_000_000 + Int(fraction)


def test_a_wait_placed_between_two_scrapes_shows_in_the_longest_wait_once() raises:
    """A job that waited 700 s and was placed before the scrape leaves the plain
    gauge at 0 and the two longest-wait gauges at the wait the placing pass
    found, which is at least the 700 s on the manual clock and no more than the
    wait from its submit to its placement; the host had CPU free for it, so the
    wait counts as one with room; and the next scrape, with no pass and no job
    queued since, reads both back at 0."""
    var r = served()
    var recorder = r.agents.server.metrics.recorder()
    _ = queue(r.jobs[], "waits-long", 1, 0)
    r.advance_both(700_000)
    # The host is heard again first: it has been silent past its grace.
    r.beat("h1", None)
    _ = place_jobs(r.agents)
    var job = r.jobs[].get_job(JobId.parse("waits-long")).value().copy()
    assert_true(job.state == JobState.Placed)
    var first = _scrape(r, recorder)
    assert_equal(first[0], "0")
    assert_equal(first[1], first[2])
    var longest = _nanos(first[1])
    var placed = Int(job.placed_at.value().since(job.submitted_at))
    assert_true(longest >= 700_000_000_000 and longest <= placed, first[1] + " " + String(placed))
    var again = _scrape(r, recorder)
    assert_equal(again[0], "0")
    assert_equal(again[1], "0")
    assert_equal(again[2], "0")


def test_a_job_no_host_has_cpu_for_waits_without_room_and_the_scrapes_own_reading_counts() raises:
    """A job no host has CPU for is told with no room: the longest wait follows
    it and the wait with room stays 0; and a scrape after no pass reads the
    longest wait as its own reading of the queue, which is longer than what the
    last pass found."""
    var r = served()
    var recorder = r.agents.server.metrics.recorder()
    var big = spec(None)
    big.needs = Needs.shape(Resources.new(64_000, UInt64(1) << 30, 0, Optional[String]()))
    _ = queue_spec(r.jobs[], "too-big", big^, 0)
    r.advance_both(300_000)
    r.beat("h1", None)
    _ = place_jobs(r.agents)
    assert_true(state(r.jobs[], "too-big") == JobState.Queued)
    var first = _scrape(r, recorder)
    assert_equal(first[1], first[0])
    assert_equal(first[2], "0")
    assert_true(_nanos(first[0]) >= 300_000_000_000, first[0])
    r.advance_both(50_000)
    var second = _scrape(r, recorder)
    assert_equal(second[1], second[0])
    assert_equal(second[2], "0")
    assert_true(_nanos(second[0]) >= 350_000_000_000, second[0])


def main() raises:
    test_a_wait_placed_between_two_scrapes_shows_in_the_longest_wait_once()
    test_a_job_no_host_has_cpu_for_waits_without_room_and_the_scrapes_own_reading_counts()
    print("test_metrics_oldest: PASS")
