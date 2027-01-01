# =============================================================================
# test_metrics_sink.mojo: what the sink of the server's placement pass
# (`PassSink`) forwards to the recorder of its metrics: each placement with its
# class, each refusal by host and reason, where the pass took the job tables
# from, each queue status written, the oldest queued job's wait, and the queued
# jobs examined.
#
# Ported from crates/js-lease-server/src/metrics/class_tests.rs
# (`the_pass_sink_passes_each_placement_on_with_its_class`), tests.rs
# (`the_pass_sink_counts_each_refusal_by_host_and_reason`) and oldest_tests.rs
# (the last lines of `the_recorder_keeps_the_longest_wait_until_a_take_sets_it_back`,
# which tell the pass sink's `oldest_queued`), and new tests for the other
# calls of Rust's `PassSink` (`job_tables`, `queue_status_written`,
# `jobs_examined`), each told to the sink directly as the placer's pass tells it.
#
# Differences from the Rust tests: the recorder is read from the text it
# writes, and the sink is made over a `PassMetrics`, whose recorder it counts
# into.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobClass
from js_placer.oldest import OldestQueued
from js_placer.pass_sinks import TablesFrom
from js_types import HostId

from js_server_passes.metrics import PassMetrics
from js_server_passes.place import PassSink
from js_server_passes.testing import secs
from js_server_passes.testing_metrics import expect, text_of


def test_the_pass_sink_passes_each_placement_on_with_its_class() raises:
    """A placement told with no class counts in the whole queue-wait family
    only; one told as release or merge-queue counts in the whole family and its
    class's; one of the default class or the class target counts in the whole
    family alone."""
    var metrics = PassMetrics()
    var sink = PassSink(metrics)
    sink.job_placed(secs(3))
    sink.job_placed_as(secs(3), JobClass.Release)
    sink.job_placed_as(secs(3), JobClass.MergeQueue)
    var text = text_of(metrics.recorder())
    expect(text, 'js_queue_wait_seconds_bucket{le="+Inf"} 3')
    expect(text, 'js_queue_wait_release_seconds_bucket{le="+Inf"} 1')
    expect(text, 'js_queue_wait_pr_check_seconds_bucket{le="+Inf"} 0')
    expect(text, 'js_queue_wait_merge_queue_seconds_bucket{le="+Inf"} 1')
    expect(text, "js_job_placements_total 3")
    sink.job_placed_as(secs(3), JobClass.Default)
    sink.job_placed_as(secs(3), JobClass.Target)
    sink.job_placed_as(secs(3), JobClass.PrCheck)
    text = text_of(metrics.recorder())
    expect(text, 'js_queue_wait_seconds_bucket{le="+Inf"} 6')
    expect(text, 'js_queue_wait_release_seconds_bucket{le="+Inf"} 1')
    expect(text, 'js_queue_wait_pr_check_seconds_bucket{le="+Inf"} 1')
    expect(text, 'js_queue_wait_merge_queue_seconds_bucket{le="+Inf"} 1')
    expect(text, "js_job_placements_total 6")


def test_the_pass_sink_counts_each_refusal_by_host_and_reason() raises:
    """The placer's pass tells the recorder each refusal through the pass sink,
    and the recorder keeps them by host and reason: two for `cpu` on one host,
    one for `cold-cap` on it and one for `cpu` on another."""
    var metrics = PassMetrics()
    var sink = PassSink(metrics)
    sink.refused(HostId.new("a"), "cpu")
    sink.refused(HostId.new("a"), "cpu")
    sink.refused(HostId.new("a"), "cold-cap")
    sink.refused(HostId.new("b"), "cpu")
    var text = text_of(metrics.recorder())
    expect(text, 'js_placement_refusals_total{host="a",reason="cold-cap"} 1')
    expect(text, 'js_placement_refusals_total{host="a",reason="cpu"} 2')
    expect(text, 'js_placement_refusals_total{host="b",reason="cpu"} 1')


def test_the_pass_sink_tells_the_oldest_queued_job_of_the_pass() raises:
    """The wait of the oldest queued job a pass found, told to the pass sink
    with the room it found for it, is the longest wait of every pass and of the
    passes that found room, which a take reads and sets back."""
    var metrics = PassMetrics()
    var sink = PassSink(metrics)
    sink.oldest_queued(OldestQueued(secs(5), True))
    sink.oldest_queued(OldestQueued(secs(9), False))
    var taken = metrics.recorder().take_oldest_queued()
    assert_equal(taken[0], secs(9))
    assert_equal(taken[1], secs(5))
    taken = metrics.recorder().take_oldest_queued()
    assert_equal(taken[0], 0)
    assert_equal(taken[1], 0)


def test_the_pass_sink_counts_where_the_job_tables_were_taken_from() raises:
    """Each source the placer's pass names for its job tables is counted under
    its own label of `js_job_tables_total`: the placer's order of the sources
    is not the recorder's."""
    var metrics = PassMetrics()
    var sink = PassSink(metrics)
    sink.job_tables(TablesFrom.Store)
    sink.job_tables(TablesFrom.Changed)
    sink.job_tables(TablesFrom.Changed)
    sink.job_tables(TablesFrom.Kept)
    sink.job_tables(TablesFrom.Kept)
    sink.job_tables(TablesFrom.Kept)
    sink.job_tables(TablesFrom.Submitted)
    var text = text_of(metrics.recorder())
    expect(text, 'js_job_tables_total{from="store"} 1')
    expect(text, 'js_job_tables_total{from="changed"} 2')
    expect(text, 'js_job_tables_total{from="kept"} 3')
    expect(text, 'js_job_tables_total{from="submitted"} 1')


def test_the_pass_sink_counts_each_queue_status_written_and_each_failed_write() raises:
    """A queue status the pass wrote for a job it did not place is counted, and
    so is a write of the pass that did not commit, in the counters of the
    metrics the sink was made over."""
    var metrics = PassMetrics()
    var sink = PassSink(metrics)
    sink.queue_status_written()
    sink.queue_status_written()
    sink.store_write_failed()
    assert_equal(metrics.recorder().queue_status_writes(), 2)
    assert_equal(metrics.store_write_failures(), 1)
    expect(text_of(metrics.recorder()), "js_store_write_failures_total 1")


def test_the_pass_sink_adds_up_the_queued_jobs_the_pass_examined() raises:
    """The queued jobs a pass told it examined are added up, as Rust's pass
    sink adds them, and a copy of the sink tells the same count."""
    var sink = PassSink(PassMetrics())
    assert_equal(sink.examined(), 0)
    sink.jobs_examined(2)
    sink.copy().jobs_examined(3)
    assert_equal(sink.examined(), 5)


def main() raises:
    test_the_pass_sink_passes_each_placement_on_with_its_class()
    test_the_pass_sink_counts_each_refusal_by_host_and_reason()
    test_the_pass_sink_tells_the_oldest_queued_job_of_the_pass()
    test_the_pass_sink_counts_where_the_job_tables_were_taken_from()
    test_the_pass_sink_counts_each_queue_status_written_and_each_failed_write()
    test_the_pass_sink_adds_up_the_queued_jobs_the_pass_examined()
    print("test_metrics_sink: PASS")
