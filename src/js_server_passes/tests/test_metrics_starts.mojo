# =============================================================================
# test_metrics_starts.mojo: what a heartbeat counts of a job's start
# (`js_job_start_seconds`): the time from the commit of the job's placement to
# the commit of the heartbeat that first listed it running, under the
# operating system its host reported.
#
# The port of the tests of crates/js-lease-server/src/metrics/start_tests.rs:
# `a_job_listed_running_three_seconds_after_its_placement_is_one_start_of_three_seconds`,
# `a_start_is_counted_from_the_placement_and_not_from_the_listing_that_said_starting`,
# `a_start_is_counted_under_the_operating_system_its_host_reported`,
# `a_job_first_listed_with_its_result_counts_no_start` and
# `a_start_is_counted_once_its_commit_lands`. A server over a fake agent on one
# manual clock; the test moves the clock, and so does each commit of the fake
# store by its own small cost, so a test reads the figure it expects off the
# job's own stamps.
#
# Differences from the Rust tests: the recorder is read from its text, each
# series of an `os` written as a whole (its buckets, `+Inf`, sum and count); a
# `Duration` is a number of nanoseconds; the rig places nothing itself, so the
# job is placed through `PassRig.place`.
# =============================================================================

from std.testing import assert_true

from js_jobs import JobId, JobState
from js_server_metrics import job_start_bounds, seconds_us
from js_types import TextMap
from js_wire import Outcome

from js_server_passes.limits import JobLimits
from js_server_passes.testing_agent import FakeAgent
from js_server_passes.testing_metrics import has, text_of
from js_server_passes.testing_pass import SECOND
from js_server_passes.testing_rig import PassRig

comptime _MS: UInt64 = 1_000_000


def _host(os: Optional[String]) raises -> PassRig:
    """A server, not placing, with `host-a` registered reporting the `os`
    capability `os` (none when none)."""
    var rig = PassRig.clocked(JobLimits.default())
    var capabilities = TextMap()
    _ = capabilities.insert("per-job", "true")
    _ = capabilities.insert("arch", "x86_64")
    if os:
        _ = capabilities.insert("os", os.value())
    rig.register_with("host-a", capabilities^)
    return rig^


def _counted(text: String, os: String, took_ns: UInt64, le: String, count: UInt64) raises -> Bool:
    """Whether `text` writes the series of `os` as `count` starts, each that
    took `took_ns` in the bucket `le`: each bucket's `le` with how many fell at
    or below it, `+Inf`, the sum and the count."""
    var seen = UInt64(0)
    var bounds = job_start_bounds()
    for i in range(len(bounds)):
        if bounds[i].le == le:
            seen = count
        var line = String('js_job_start_seconds_bucket{os="') + os + '",le="' + bounds[i].le + '"} ' + String(seen)
        if not has(text, line):
            return False
    var inf = String('js_job_start_seconds_bucket{os="') + os + '",le="+Inf"} ' + String(count)
    var sum = String('js_job_start_seconds_sum{os="') + os + '"} ' + seconds_us(took_ns // 1000 * count)
    var total = String('js_job_start_seconds_count{os="') + os + '"} ' + String(count)
    return has(text, inf) and has(text, sum) and has(text, total)


def _none(text: String, os: String) raises -> Bool:
    """Whether `text` writes the series of `os` with nothing counted."""
    return _counted(text, os, 0, "", 0)


def _stamped(rig: PassRig, id: JobId, least: UInt64) raises -> UInt64:
    """The time from the placement of the job `id` to its start, as the store
    stamped them: what a start of it counts. It is never less than `least`, the
    time the test moved the clock between the two, and is less than a second
    more (the commits' own costs)."""
    var job = rig.job(id)
    var took = job.started_at.value().since(job.placed_at.value())
    assert_true(took >= least and took < least + SECOND, String(took))
    return took


def test_a_job_listed_running_three_seconds_after_its_placement_is_one_start_of_three_seconds() raises:
    """A job placed at t and first listed running by the heartbeat at t+3 s is
    one start of 3 s, in the bucket `le="5"` and in none below it, under
    `linux`; the beats that list it running again count nothing more; and no
    other `os` counts it."""
    var rig = _host(Optional[String]("linux"))
    var agent = FakeAgent("host-a")
    var id = rig.place("job-a", "host-a")
    agent.take(rig.beat(agent))
    var recorder = rig.server.metrics.recorder()
    assert_true(_none(text_of(recorder), "linux"), text_of(recorder))
    rig.advance(3 * SECOND)
    agent.run("job-a")
    _ = rig.beat(agent)
    assert_true(rig.job(id).state == JobState.Running)
    var took = _stamped(rig, id, 3 * SECOND)
    assert_true(_counted(text_of(recorder), "linux", took, "5", 1), text_of(recorder))
    for _ in range(2):
        rig.advance(SECOND)
        _ = rig.beat(agent)
    assert_true(_counted(text_of(recorder), "linux", took, "5", 1), text_of(recorder))
    assert_true(_none(text_of(recorder), "macos"), text_of(recorder))
    assert_true(_none(text_of(recorder), "unknown"), text_of(recorder))


def test_a_start_is_counted_from_the_placement_and_not_from_the_listing_that_said_starting() raises:
    """A job listed starting by a beat at t+1 s and running by one at t+3 s is
    one start of 3 s, counted from its placement and not from the beat that
    listed it starting, and the beat that listed it starting counted
    nothing."""
    var rig = _host(Optional[String]("linux"))
    var agent = FakeAgent("host-a")
    var id = rig.place("job-a", "host-a")
    agent.take(rig.beat(agent))
    rig.advance(SECOND)
    _ = rig.beat(agent)
    assert_true(rig.job(id).state == JobState.Starting)
    var recorder = rig.server.metrics.recorder()
    assert_true(_none(text_of(recorder), "linux"), text_of(recorder))
    rig.advance(2 * SECOND)
    agent.run("job-a")
    _ = rig.beat(agent)
    var took = _stamped(rig, id, 3 * SECOND)
    assert_true(_counted(text_of(recorder), "linux", took, "5", 1), text_of(recorder))


def test_a_start_is_counted_under_the_operating_system_its_host_reported() raises:
    """A start is counted under the operating system its host reported:
    `macos` for a host that reported `macos`, and `unknown` for one that
    reported another word (`windows`, `Linux` in another case) or none; and in
    that `os` alone. A start of 200 ms falls in `le="0.25"`."""
    var reported = List[Optional[String]]()
    reported.append(Optional[String]("macos"))
    reported.append(Optional[String]("windows"))
    reported.append(Optional[String]("Linux"))
    reported.append(Optional[String]())
    var labels = List[String]()
    labels.append("macos")
    labels.append("unknown")
    labels.append("unknown")
    labels.append("unknown")
    var all = List[String]()
    all.append("linux")
    all.append("macos")
    all.append("unknown")
    for n in range(len(reported)):
        var rig = _host(reported[n])
        var agent = FakeAgent("host-a")
        var id = rig.place("job-a", "host-a")
        agent.take(rig.beat(agent))
        rig.advance(200 * _MS)
        agent.run("job-a")
        _ = rig.beat(agent)
        var took = _stamped(rig, id, 200 * _MS)
        assert_true(took <= 250 * _MS, String(took))
        var text = text_of(rig.server.metrics.recorder())
        for each in all:
            if each == labels[n]:
                assert_true(_counted(text, each, took, "0.25", 1), String(n) + ": " + each)
            else:
                assert_true(_none(text, each), String(n) + ": " + each)


def test_a_job_first_listed_with_its_result_counts_no_start() raises:
    """A job that ran and ended between two heartbeats, so that the first
    listing of it is its result, counts no start: no beat listed it running,
    and the time to its result holds its run."""
    var rig = _host(Optional[String]("linux"))
    var agent = FakeAgent("host-a")
    var id = rig.place("job-a", "host-a")
    agent.take(rig.beat(agent))
    rig.advance(2 * SECOND)
    agent.run("job-a")
    agent.end("job-a", Outcome.Succeeded, Optional[Int32](0))
    _ = rig.beat(agent)
    assert_true(rig.job(id).state == JobState.Succeeded)
    var text = text_of(rig.server.metrics.recorder())
    assert_true(_none(text, "linux"), text)


def test_a_start_is_counted_once_its_commit_lands() raises:
    """A listing whose move to running failed to commit counts no start, and
    the beat after it, which commits the move, counts the one start, from the
    placement to that commit: placed at t, the failed beat at t+3 s, the beat
    that commits at t+4 s."""
    var rig = _host(Optional[String]("linux"))
    var agent = FakeAgent("host-a")
    var id = rig.place("job-a", "host-a")
    agent.take(rig.beat(agent))
    rig.advance(3 * SECOND)
    agent.run("job-a")
    # The beat's row write and the listing's move to starting go through; its
    # move to running fails.
    rig.store[].fail_after(2)
    var failed = False
    try:
        _ = rig.beat(agent)
    except e:
        failed = True
    assert_true(failed, "the beat that cannot commit its listing is refused")
    assert_true(rig.job(id).state == JobState.Starting)
    var recorder = rig.server.metrics.recorder()
    assert_true(_none(text_of(recorder), "linux"), text_of(recorder))
    rig.advance(SECOND)
    _ = rig.beat(agent)
    assert_true(rig.job(id).state == JobState.Running)
    var took = _stamped(rig, id, 4 * SECOND)
    assert_true(_counted(text_of(recorder), "linux", took, "5", 1), text_of(recorder))


def main() raises:
    test_a_job_listed_running_three_seconds_after_its_placement_is_one_start_of_three_seconds()
    test_a_start_is_counted_from_the_placement_and_not_from_the_listing_that_said_starting()
    test_a_start_is_counted_under_the_operating_system_its_host_reported()
    test_a_job_first_listed_with_its_result_counts_no_start()
    test_a_start_is_counted_once_its_commit_lands()
    print("test_metrics_starts: PASS")
