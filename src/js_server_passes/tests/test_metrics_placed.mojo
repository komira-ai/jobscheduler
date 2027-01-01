# =============================================================================
# test_metrics_placed.mojo: what the server's pass over the queued jobs counts
# in the recorder of its metrics: a placement with its wait and a write that
# did not commit, the jobs a pass examined and placed by its kind, each pass
# timed under its kind, each queue status written, and where the pass took the
# job tables from.
#
# Ported from crates/js-lease-server/src/metrics/events_tests.rs:
# `a_placement_counts_its_wait_and_one_that_does_not_commit_a_failed_write`,
# `a_placement_pass_counts_the_queued_jobs_it_examined_and_placed`,
# `each_placement_pass_is_timed_under_its_kind`,
# `a_pass_counts_each_queue_status_it_writes_and_none_when_it_writes_none` and
# (as `a_placement_pass_counts_where_it_took_the_job_tables_from`)
# `a_pass_counts_where_it_took_the_job_tables_from`. The server is the rig of the
# placement engine's tests (`testing_engine.Rig`), the recorder the one its
# `PassMetrics` counts into.
#
# Differences from the Rust tests: a pass is timed by the server's clock, which
# a manual clock does not move within a pass, so a pass that took no time is
# counted with a sum of 0 where Rust's meter steps 7 ms at each reading; the
# placement is the rig's (`place_jobs`), where Rust's beat places the job; the
# queue statuses are read off the recorder (`queue_status_writes`), where Rust
# reads them from the text of the server's own work, which the scrape of
# `js_server` writes.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobState, Needs, NewJob
from js_server_metrics import Recorder, seconds_us
from js_types import JobId, Resources

from js_server_passes.place import note_inserted, place_jobs, place_jobs_if_changed
from js_server_passes.testing import spec
from js_server_passes.testing_engine import Rig
from js_server_passes.testing_metrics import expect, lines_of, text_of
from js_server_passes.testing_place import queue, queue_spec, served, state


def _huge(r: Rig, id: String) raises:
    """Queues the job `id`, which asks for 64 cores: no host can run it."""
    var job = spec(None)
    job.needs = Needs.shape(Resources.new(64_000, UInt64(1) << 30, 0, Optional[String]()))
    _ = queue_spec(r.jobs[], id, job^, 0)


def _recorder(r: Rig) -> Recorder:
    """The recorder the server of `r` counts into."""
    return r.agents.server.metrics.recorder()


def _counts(recorder: Recorder) -> List[String]:
    """The lines of the placement passes' counts: the times counted, the jobs
    examined and the jobs placed, each by kind."""
    var text = text_of(recorder)
    var out = lines_of(text, "js_placement_pass_duration_seconds_count")
    out.extend(lines_of(text, "js_placement_pass_jobs_"))
    return out^


def test_a_placement_counts_its_wait_and_one_that_does_not_commit_a_failed_write() raises:
    """A job that waited 40 s in the queue is counted once in the queue-wait
    histogram, in the bucket of 60 s and none below it; a placement whose
    commit fails leaves its job queued and counts a failed write, not a
    placement."""
    var r = served()
    var recorder = _recorder(r)
    _ = queue(r.jobs[], "waits-forty", 1, 0)
    r.advance_both(40_000)
    # The host is heard again first: it has been silent past its grace.
    r.beat("h1", None)
    _ = place_jobs(r.agents)
    assert_true(state(r.jobs[], "waits-forty") == JobState.Placed)
    var text = text_of(recorder)
    expect(text, 'js_queue_wait_seconds_bucket{le="30"} 0')
    expect(text, 'js_queue_wait_seconds_bucket{le="60"} 1')
    expect(text, "js_queue_wait_seconds_count 1")
    expect(text, "js_job_placements_total 1")
    _ = queue(r.jobs[], "not-committed", 1, 0)
    r.store[].fail_next()
    _ = place_jobs(r.agents)
    assert_true(state(r.jobs[], "not-committed") == JobState.Queued)
    text = text_of(recorder)
    expect(text, "js_job_placements_total 1")
    expect(text, "js_store_write_failures_total 1")


def test_a_placement_pass_counts_the_queued_jobs_it_examined_and_placed() raises:
    """A pass over a queue of three jobs, one that fits the host and two that no
    host can run, is timed once and counts the three it examined and the one it
    placed under `always`; the pass a heartbeat runs after it, which runs
    because the placement wrote, counts the two left examined and none placed
    under `if-changed`."""
    var r = served()
    var recorder = _recorder(r)
    _ = queue(r.jobs[], "fits", 1, 0)
    _huge(r, "huge-1")
    _huge(r, "huge-2")
    _ = place_jobs(r.agents)
    assert_true(state(r.jobs[], "fits") == JobState.Placed)
    var first = _counts(recorder)
    assert_equal(len(first), 6)
    assert_equal(first[0], 'js_placement_pass_duration_seconds_count{pass="always"} 1')
    assert_equal(first[1], 'js_placement_pass_duration_seconds_count{pass="if-changed"} 0')
    assert_equal(first[2], 'js_placement_pass_jobs_examined_total{pass="always"} 3')
    assert_equal(first[3], 'js_placement_pass_jobs_examined_total{pass="if-changed"} 0')
    assert_equal(first[4], 'js_placement_pass_jobs_placed_total{pass="always"} 1')
    assert_equal(first[5], 'js_placement_pass_jobs_placed_total{pass="if-changed"} 0')
    _ = place_jobs_if_changed(r.agents)
    var second = _counts(recorder)
    assert_equal(len(second), 6)
    assert_equal(second[0], 'js_placement_pass_duration_seconds_count{pass="always"} 1')
    assert_equal(second[1], 'js_placement_pass_duration_seconds_count{pass="if-changed"} 1')
    assert_equal(second[2], 'js_placement_pass_jobs_examined_total{pass="always"} 3')
    assert_equal(second[3], 'js_placement_pass_jobs_examined_total{pass="if-changed"} 2')
    assert_equal(second[4], 'js_placement_pass_jobs_placed_total{pass="always"} 1')
    assert_equal(second[5], 'js_placement_pass_jobs_placed_total{pass="if-changed"} 0')


def test_each_placement_pass_is_timed_under_its_kind() raises:
    """Each placement pass is timed under its kind: the tick's pass under
    `always`, a heartbeat's under `if-changed` whether it then ran or was
    skipped."""
    var r = served()
    var recorder = _recorder(r)
    _ = place_jobs(r.agents)
    _ = place_jobs_if_changed(r.agents)
    _ = place_jobs_if_changed(r.agents)
    var text = text_of(recorder)
    var name = "js_placement_pass_duration_seconds"
    var took = seconds_us(0)
    expect(text, name + '_sum{pass="always"} ' + took)
    expect(text, name + '_count{pass="always"} 1')
    expect(text, name + '_sum{pass="if-changed"} ' + took)
    expect(text, name + '_count{pass="if-changed"} 2')


def test_a_pass_counts_each_queue_status_it_writes_and_none_when_it_writes_none() raises:
    """A job no host can run gets its first status from the first pass (1), the
    next pass changes nothing (still 1), and a second such job's first pass
    writes its status alone (2)."""
    var r = served()
    var recorder = _recorder(r)
    _huge(r, "huge-1")
    _ = place_jobs(r.agents)
    assert_equal(recorder.queue_status_writes(), 1)
    _ = place_jobs(r.agents)
    assert_equal(recorder.queue_status_writes(), 1)
    _huge(r, "huge-2")
    _ = place_jobs(r.agents)
    assert_equal(recorder.queue_status_writes(), 2)


def test_a_placement_pass_counts_where_it_took_the_job_tables_from() raises:
    """Each pass counts where it took the job tables from: read from the store
    at first; kept with a submit's job added when the submit's commit is the
    only write since; brought up to date from the store's feed after the
    placement that pass wrote; and kept with no write since."""
    var r = served()
    var recorder = _recorder(r)
    _ = place_jobs(r.agents)
    var text = text_of(recorder)
    expect(text, 'js_job_tables_total{from="store"} 1')
    expect(text, 'js_job_tables_total{from="kept"} 0')
    expect(text, 'js_job_tables_total{from="submitted"} 0')
    expect(text, 'js_job_tables_total{from="changed"} 0')
    var inserted = r.jobs[].insert_queued(
        NewJob(id=Optional[JobId](JobId.parse("submitted")), spec=spec(None), priority=0, client=None)
    )
    assert_true(note_inserted(r.agents, inserted))
    _ = place_jobs(r.agents)
    assert_true(state(r.jobs[], "submitted") == JobState.Placed)
    text = text_of(recorder)
    expect(text, 'js_job_tables_total{from="store"} 1')
    expect(text, 'js_job_tables_total{from="submitted"} 1')
    _ = place_jobs(r.agents)
    _ = place_jobs(r.agents)
    text = text_of(recorder)
    expect(text, 'js_job_tables_total{from="store"} 1')
    expect(text, 'js_job_tables_total{from="kept"} 1')
    expect(text, 'js_job_tables_total{from="submitted"} 1')
    expect(text, 'js_job_tables_total{from="changed"} 1')


def main() raises:
    test_a_placement_counts_its_wait_and_one_that_does_not_commit_a_failed_write()
    test_a_placement_pass_counts_the_queued_jobs_it_examined_and_placed()
    test_each_placement_pass_is_timed_under_its_kind()
    test_a_pass_counts_each_queue_status_it_writes_and_none_when_it_writes_none()
    test_a_placement_pass_counts_where_it_took_the_job_tables_from()
    print("test_metrics_placed: PASS")
