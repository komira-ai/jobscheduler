# =============================================================================
# test_recorder.mojo: the events the recorder counts and the text of each
# family (js_server_metrics.recorder).
#
# Ported from crates/js-lease-server/src/metrics/tests.rs
# (`only_a_capacity_or_quota_refusal_fails_over` in its half that is the
# recorder's, `the_pass_sink_counts_each_refusal_by_host_and_reason`,
# `a_refusal_is_written_with_its_host_and_reason_labels`,
# `a_refusal_code_outside_the_label_rule_is_counted_as_other`,
# `a_pool_name_is_written_escaped`), class_tests.rs
# (`a_placed_jobs_wait_counts_in_the_family_of_its_class_only`), oldest_tests.rs
# (`the_recorder_keeps_the_longest_wait_until_a_take_sets_it_back`), start_tests.rs
# (a start by the operating system its host reported) and retry_tests.rs and
# ends_tests.rs (the counts of retries and of ends, as the recorder keeps them).
# The tests that run a heartbeat, a job pass or a placement to produce the event
# are the passes' (js_server_passes); the recorder is told each event here.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import CallbackAnswer, FailureClass, Os
from js_server_metrics import (
    AgentRoute,
    MemoryEnd,
    PlacedClass,
    PlacementPass,
    Recorder,
    RetryOutcome,
    StreakChange,
    SubmitPhase,
    TALLY_KEYS,
    TablesFrom,
    code_label,
)
from js_server_metrics.testing import ms, secs


def _text(recorder: Recorder) -> String:
    var out = String()
    recorder.write(out)
    return out^


def _has(text: String, line: String) -> Bool:
    return ("\n" + line + "\n") in ("\n" + text)


def test_a_new_recorder_writes_every_fixed_series_at_zero_and_no_dynamic_one() raises:
    """A recorder told nothing writes each fixed-label series at 0, every ended
    pair and memory outcome at 0, and no series of a family keyed by a host, a
    pool or a route."""
    var text = _text(Recorder())
    assert_true(_has(text, "js_job_placements_total 0"))
    assert_true(_has(text, 'js_job_start_failures_total{code="input-unavailable"} 0'))
    assert_true(_has(text, 'js_jobs_ended_total{state="cancelled",reason="cancelled"} 0'))
    assert_true(_has(text, 'js_jobs_ended_total{state="succeeded",reason="exit"} 0'))
    assert_true(_has(text, 'js_job_memory_ends_total{kind="own-limit",outcome="retried-succeeded"} 0'))
    assert_true(_has(text, 'js_job_tables_total{from="changed"} 0'))
    assert_true(_has(text, 'js_submit_phase_seconds_bucket{phase="note-inserted",le="+Inf"} 0'))
    assert_true(_has(text, "js_absent_brake_hosts 0"))
    assert_true("js_placement_refusals_total{" not in text)
    assert_true("js_agent_start_refusals_total{" not in text)
    assert_true("js_host_start_streak_total{" not in text)
    assert_true("js_unknown_jobs_found_total{" not in text)
    assert_true("js_acquires_total{" not in text)
    assert_true("js_requests_total{" not in text)
    assert_true("js_request_abandoned_seconds_bucket" not in text)


def test_a_copy_of_a_recorder_is_a_handle_on_the_same_counters() raises:
    """An event told to a copy is counted by the original."""
    var recorder = Recorder()
    var copy = recorder.copy()
    copy.job_lost()
    copy.queue_status_written()
    assert_true(_has(_text(recorder), "js_jobs_lost_total 1"))
    assert_equal(recorder.queue_status_writes(), 1)


def test_a_placed_jobs_wait_counts_in_the_family_of_its_class_only() raises:
    """A placed job's wait counts in `js_queue_wait_seconds` whatever its
    class, and in the family of its class only: release, pr-check or
    merge-queue; the other classes in none."""
    var recorder = Recorder()
    recorder.job_placed_as(secs(2), PlacedClass.Other)
    var text = _text(recorder)
    assert_true(_has(text, 'js_queue_wait_seconds_bucket{le="5"} 1'))
    assert_true(_has(text, 'js_queue_wait_release_seconds_bucket{le="+Inf"} 0'))
    recorder.job_placed_as(secs(2), PlacedClass.Release)
    text = _text(recorder)
    assert_true(_has(text, 'js_queue_wait_seconds_bucket{le="+Inf"} 2'))
    assert_true(_has(text, 'js_queue_wait_release_seconds_bucket{le="+Inf"} 1'))
    assert_true(_has(text, 'js_queue_wait_pr_check_seconds_bucket{le="+Inf"} 0'))
    recorder.job_placed_as(secs(2), PlacedClass.PrCheck)
    recorder.job_placed_as(secs(2), PlacedClass.MergeQueue)
    recorder.job_placed(secs(2))
    text = _text(recorder)
    assert_true(_has(text, "js_job_placements_total 5"))
    assert_true(_has(text, 'js_queue_wait_seconds_bucket{le="+Inf"} 5'))
    assert_true(_has(text, 'js_queue_wait_release_seconds_bucket{le="+Inf"} 1'))
    assert_true(_has(text, 'js_queue_wait_pr_check_seconds_bucket{le="+Inf"} 1'))
    assert_true(_has(text, 'js_queue_wait_merge_queue_seconds_bucket{le="+Inf"} 1'))


def test_a_start_is_counted_under_the_operating_system_its_host_reported() raises:
    """A start is a series of its host's operating system, and a host that
    reported none a series of `unknown`."""
    var recorder = Recorder()
    recorder.job_started(Optional[Os](Os.Linux), ms(80))
    recorder.job_started(Optional[Os](Os.Macos), secs(3))
    recorder.job_started(Optional[Os](), secs(90))
    var text = _text(recorder)
    assert_true(_has(text, 'js_job_start_seconds_bucket{os="linux",le="0.1"} 1'))
    assert_true(_has(text, 'js_job_start_seconds_bucket{os="linux",le="+Inf"} 1'))
    assert_true(_has(text, 'js_job_start_seconds_bucket{os="macos",le="2.5"} 0'))
    assert_true(_has(text, 'js_job_start_seconds_bucket{os="macos",le="5"} 1'))
    assert_true(_has(text, 'js_job_start_seconds_sum{os="unknown"} 90'))
    assert_true(_has(text, 'js_job_start_seconds_bucket{os="unknown",le="60"} 0'))
    assert_true(_has(text, 'js_job_start_seconds_count{os="unknown"} 1'))


def test_a_start_failure_is_counted_by_its_code_and_another_text_is_not() raises:
    """Each of the five codes has its own counter; a text that is no code is
    counted nowhere."""
    var recorder = Recorder()
    recorder.start_failed("agent-refused")
    recorder.start_failed("agent-refused")
    recorder.start_failed("start-timeout")
    recorder.start_failed("no such code")
    var text = _text(recorder)
    assert_true(_has(text, 'js_job_start_failures_total{code="agent-refused"} 2'))
    assert_true(_has(text, 'js_job_start_failures_total{code="start-timeout"} 1'))
    assert_true(_has(text, 'js_job_start_failures_total{code="no-capacity"} 0'))


def test_a_retry_counts_by_how_the_attempt_ended_and_exhausted_attempts_once() raises:
    """A retry is counted under its outcome; an exhausted attempt and a loss
    are counted apart from the retries."""
    var recorder = Recorder()
    recorder.job_retried(RetryOutcome.HostLost)
    recorder.job_retried(RetryOutcome.HostLost)
    recorder.job_retried(RetryOutcome.Memory)
    recorder.job_retried(RetryOutcome.HostMemory)
    recorder.job_retried(RetryOutcome.StartFailed)
    recorder.attempts_exhausted()
    recorder.job_lost()
    var text = _text(recorder)
    assert_true(_has(text, 'js_job_retries_total{outcome="start-failed"} 1'))
    assert_true(_has(text, 'js_job_retries_total{outcome="host-lost"} 2'))
    assert_true(_has(text, 'js_job_retries_total{outcome="memory"} 1'))
    assert_true(_has(text, 'js_job_retries_total{outcome="host-memory"} 1'))
    assert_true(_has(text, "js_job_attempts_exhausted_total 1"))
    assert_true(_has(text, "js_jobs_lost_total 1"))


def test_every_end_is_counted_once_under_its_state_and_reason() raises:
    """An end is counted under its state and reason, and a pair that is no way
    a job ends is not counted."""
    var recorder = Recorder()
    recorder.job_ended("failed", "memory", MemoryEnd.Never, MemoryEnd.Final)
    recorder.job_ended("failed", "host-memory", MemoryEnd.Final, MemoryEnd.Never)
    recorder.job_ended("succeeded", "exit", MemoryEnd.RetriedSucceeded, MemoryEnd.RetriedSucceeded)
    recorder.job_ended("failed", "exit", MemoryEnd.Never, MemoryEnd.RetriedFailed)
    recorder.job_ended("lost", "host-silent", MemoryEnd.Never, MemoryEnd.Never)
    recorder.job_ended("lost", "memory", MemoryEnd.Never, MemoryEnd.Never)
    var text = _text(recorder)
    assert_true(_has(text, 'js_jobs_ended_total{state="failed",reason="memory"} 1'))
    assert_true(_has(text, 'js_jobs_ended_total{state="failed",reason="host-memory"} 1'))
    assert_true(_has(text, 'js_jobs_ended_total{state="succeeded",reason="exit"} 1'))
    assert_true(_has(text, 'js_jobs_ended_total{state="lost",reason="host-silent"} 1'))
    assert_true(_has(text, 'js_jobs_ended_total{state="lost",reason="host-lost"} 0'))
    assert_true(_has(text, 'js_job_memory_ends_total{kind="own-limit",outcome="final"} 1'))
    assert_true(_has(text, 'js_job_memory_ends_total{kind="host-memory",outcome="final"} 1'))
    assert_true(_has(text, 'js_job_memory_ends_total{kind="host-memory",outcome="retried-succeeded"} 1'))
    assert_true(_has(text, 'js_job_memory_ends_total{kind="own-limit",outcome="retried-succeeded"} 1'))
    assert_true(_has(text, 'js_job_memory_ends_total{kind="own-limit",outcome="retried-failed"} 1'))
    assert_true(_has(text, 'js_job_memory_ends_total{kind="host-memory",outcome="retried-failed"} 0'))


def test_the_brake_counts_a_held_pass_and_the_gauge_is_the_last_passes() raises:
    """A pass that held is counted and a pass that did not is not; the gauge is
    the last pass's number either way."""
    var recorder = Recorder()
    recorder.absent_brake(4)
    recorder.absent_brake(2)
    recorder.absent_brake(0)
    assert_equal(recorder.absent_brakes()[0], 2)
    assert_equal(recorder.absent_brakes()[1], 0)
    recorder.absent_brake(3)
    assert_equal(recorder.absent_brakes()[0], 3)
    assert_equal(recorder.absent_brakes()[1], 3)
    var text = _text(recorder)
    assert_true(_has(text, "js_absent_brake_passes_total 3"))
    assert_true(_has(text, "js_absent_brake_hosts 3"))


def test_a_pass_counts_where_it_took_the_job_tables_from() raises:
    """Each source of the job tables has its own counter."""
    var recorder = Recorder()
    recorder.job_tables(TablesFrom.Store)
    recorder.job_tables(TablesFrom.Kept)
    recorder.job_tables(TablesFrom.Kept)
    recorder.job_tables(TablesFrom.Changed)
    var text = _text(recorder)
    assert_true(_has(text, 'js_job_tables_total{from="store"} 1'))
    assert_true(_has(text, 'js_job_tables_total{from="kept"} 2'))
    assert_true(_has(text, 'js_job_tables_total{from="submitted"} 0'))
    assert_true(_has(text, 'js_job_tables_total{from="changed"} 1'))


def test_a_submit_phase_and_a_job_pass_are_timed_in_their_histograms() raises:
    """A phase of a submit is a series of its own and a job pass a histogram;
    a failed write is counted."""
    var recorder = Recorder()
    recorder.submit_phase(SubmitPhase.Get, 100_000)
    recorder.submit_phase(SubmitPhase.Get, 300_000)
    recorder.job_pass_took(ms(3))
    recorder.store_write_failed()
    var text = _text(recorder)
    assert_true(_has(text, 'js_submit_phase_seconds_bucket{phase="get",le="0.0001"} 1'))
    assert_true(_has(text, 'js_submit_phase_seconds_bucket{phase="get",le="0.0005"} 2'))
    assert_true(_has(text, 'js_submit_phase_seconds_sum{phase="get"} 0.0004'))
    assert_true(_has(text, 'js_submit_phase_seconds_count{phase="validation"} 0'))
    assert_true(_has(text, 'js_job_pass_duration_seconds_bucket{le="0.005"} 1'))
    assert_true(_has(text, "js_store_write_failures_total 1"))


def test_a_callback_answer_is_counted_under_its_result() raises:
    """Each answer of a try of a callback is counted under its result."""
    var recorder = Recorder()
    recorder.callback_answered(CallbackAnswer.Delivered())
    recorder.callback_answered(CallbackAnswer.Abandoned())
    recorder.callback_answered(CallbackAnswer.Abandoned())
    recorder.callback_answered(CallbackAnswer.Failed(FailureClass.Failed))
    recorder.callback_answered(CallbackAnswer.Failed(FailureClass.RefusedAddress))
    var text = _text(recorder)
    assert_true(_has(text, 'js_callback_deliveries_total{result="delivered"} 1'))
    assert_true(_has(text, 'js_callback_deliveries_total{result="abandoned"} 2'))
    assert_true(_has(text, 'js_callback_deliveries_total{result="failed"} 1'))
    assert_true(_has(text, 'js_callback_deliveries_total{result="refused-address"} 1'))


def test_the_recorder_counts_each_refusal_by_host_and_reason_in_byte_order() raises:
    """A refusal is a line of its host and reason, in the byte order of the pair:
    two for `cpu` on one host, one for `cold-cap` on it and one for `cpu` on
    another."""
    var recorder = Recorder()
    recorder.placement_refused("b", "cpu")
    recorder.placement_refused("a", "cpu")
    recorder.placement_refused("a", "cpu")
    recorder.placement_refused("a", "cold-cap")
    var text = _text(recorder)
    var first = text.find('js_placement_refusals_total{host="a",reason="cold-cap"} 1').value()
    var second = text.find('js_placement_refusals_total{host="a",reason="cpu"} 2').value()
    var third = text.find('js_placement_refusals_total{host="b",reason="cpu"} 1').value()
    assert_true(first > 0 and first < second and second < third)


def test_a_refusal_code_outside_the_label_rule_is_counted_as_other() raises:
    """A refusal code is counted under itself when it is 1 to 64 characters of
    `a-z`, `0-9` and `-` (the part before the first colon), and under `other`
    otherwise."""
    var recorder = Recorder()
    var codes = List[String]()
    codes.append("no-capacity")
    codes.append("tree-v2")
    codes.append("No-capacity")
    codes.append("no capacity")
    codes.append('x"y')
    codes.append("")
    codes.append("a" * 64)
    codes.append("a" * 65)
    codes.append("provider-refused: tree list not supported: missing_sidecar")
    codes.append("provider-refused")
    codes.append(": no code")
    for i in range(len(codes)):
        recorder.start_refused("h", codes[i])
    var text = _text(recorder)
    assert_true(_has(text, 'js_agent_start_refusals_total{host="h",code="no-capacity"} 1'))
    assert_true(_has(text, 'js_agent_start_refusals_total{host="h",code="tree-v2"} 1'))
    assert_true(_has(text, 'js_agent_start_refusals_total{host="h",code="provider-refused"} 2'))
    assert_true(_has(text, 'js_agent_start_refusals_total{host="h",code="other"} 6'))
    assert_true(_has(text, 'js_agent_start_refusals_total{host="h",code="' + "a" * 64 + '"} 1'))
    assert_equal(code_label("x:y"), "x")
    assert_equal(code_label("A"), "other")


def test_a_streak_change_is_counted_by_host_and_change() raises:
    """A change of a host's start streak is a line of the host and the
    change."""
    var recorder = Recorder()
    recorder.host_start_streak("host-a", StreakChange.HeldBack)
    recorder.host_start_streak("host-a", StreakChange.ProbeRefused)
    recorder.host_start_streak("host-a", StreakChange.ProbeRefused)
    recorder.host_start_streak("host-b", StreakChange.Recovered)
    var text = _text(recorder)
    assert_true(_has(text, 'js_host_start_streak_total{host="host-a",change="held-back"} 1'))
    assert_true(_has(text, 'js_host_start_streak_total{host="host-a",change="probe-refused"} 2'))
    assert_true(_has(text, 'js_host_start_streak_total{host="host-b",change="recovered"} 1'))


def test_the_bodies_over_the_cap_and_the_unknown_jobs_are_counted() raises:
    """A body over the cap is counted by route, unknown jobs found by host with
    the counts added, and a guarded listing once by host."""
    var recorder = Recorder()
    recorder.agent_body_too_large(AgentRoute.Hello)
    recorder.agent_body_too_large(AgentRoute.Heartbeat)
    recorder.agent_body_too_large(AgentRoute.Heartbeat)
    recorder.unknown_jobs_found("host-a", 3)
    recorder.unknown_jobs_found("host-a", 2)
    recorder.unknown_jobs_found("host-b", UInt64.MAX)
    recorder.unknown_jobs_found("host-b", 1)
    recorder.unknown_listing_guarded("host-b")
    var text = _text(recorder)
    assert_true(_has(text, 'js_agent_bodies_too_large_total{route="hello"} 1'))
    assert_true(_has(text, 'js_agent_bodies_too_large_total{route="heartbeat"} 2'))
    assert_true(_has(text, 'js_unknown_jobs_found_total{host="host-a"} 5'))
    assert_true(_has(text, 'js_unknown_jobs_found_total{host="host-b"} 18446744073709551615'))
    assert_true(_has(text, 'js_unknown_listing_guarded_total{host="host-b"} 1'))


def test_a_pool_name_is_written_escaped() raises:
    """A pool's name is written escaped in the text, so a name with a quote or a
    line feed cannot end its label or add a line."""
    var recorder = Recorder()
    recorder.acquire_answered('a"b\nc', False)
    assert_true(_has(_text(recorder), 'js_acquires_total{pool="a\\"b\\nc"} 1'))


def test_only_a_launch_that_fails_over_counts_as_a_failover_and_each_pool_is_its_own() raises:
    """Every launch counts as asked, and only one told as failing over counts
    as one, each pool on its own."""
    var recorder = Recorder()
    recorder.acquire_answered("gpu", True)
    recorder.acquire_answered("gpu", True)
    for _ in range(4):
        recorder.acquire_answered("gpu", False)
    recorder.acquire_answered("cpu", True)
    var text = _text(recorder)
    assert_true(_has(text, 'js_acquires_total{pool="cpu"} 1'))
    assert_true(_has(text, 'js_acquires_total{pool="gpu"} 6'))
    assert_true(_has(text, 'js_acquire_failovers_total{pool="cpu"} 1'))
    assert_true(_has(text, 'js_acquire_failovers_total{pool="gpu"} 2'))


def test_a_request_is_counted_by_route_with_its_bill_and_an_abandoned_one_apart() raises:
    """A served request counts in its route's count, duration, statements and
    hand-offs, an abandoned one only in its own histogram, and the routes are
    written in byte order."""
    var recorder = Recorder()
    recorder.request_served("/v1/agent/heartbeat", ms(3), 31, 4)
    recorder.request_served("GetJob", ms(2), 1, 1)
    recorder.request_served("/v1/agent/heartbeat", ms(40), 27, 3)
    recorder.request_abandoned("GetJob", ms(7))
    recorder.request_abandoned("A\"", ms(1))
    recorder.request_abandoned("GetJob", ms(9))
    var text = _text(recorder)
    assert_true(_has(text, 'js_requests_total{route="/v1/agent/heartbeat"} 2'))
    assert_true(_has(text, 'js_requests_total{route="GetJob"} 1'))
    assert_true(text.find('{route="/v1/agent/heartbeat"} 2').value() < text.find('{route="GetJob"} 1').value())
    assert_true(_has(text, 'js_request_statements_total{route="/v1/agent/heartbeat"} 58'))
    assert_true(_has(text, 'js_request_blocking_tasks_total{route="/v1/agent/heartbeat"} 7'))
    assert_true(_has(text, 'js_request_duration_seconds_bucket{route="/v1/agent/heartbeat",le="0.005"} 1'))
    assert_true(_has(text, 'js_request_duration_seconds_sum{route="/v1/agent/heartbeat"} 0.043'))
    assert_true(_has(text, 'js_request_abandoned_seconds_count{route="GetJob"} 2'))
    assert_true(_has(text, 'js_request_abandoned_seconds_count{route="A\\""} 1'))
    assert_true(_has(text, 'js_request_duration_seconds_count{route="GetJob"} 1'))


def test_each_placement_pass_is_timed_under_its_kind_with_the_jobs_it_examined_and_placed() raises:
    """A placement pass is a series of its kind in the histogram and the two
    counters of jobs examined and placed."""
    var recorder = Recorder()
    recorder.placement_pass_took(PlacementPass.Always, ms(20), 5, 2)
    recorder.placement_pass_took(PlacementPass.IfChanged, ms(1), 0, 0)
    recorder.placement_pass_took(PlacementPass.IfChanged, ms(3), 3, 1)
    var text = _text(recorder)
    assert_true(_has(text, 'js_placement_pass_duration_seconds_bucket{pass="always",le="0.025"} 1'))
    assert_true(_has(text, 'js_placement_pass_duration_seconds_count{pass="if-changed"} 2'))
    assert_true(_has(text, 'js_placement_pass_jobs_examined_total{pass="always"} 5'))
    assert_true(_has(text, 'js_placement_pass_jobs_examined_total{pass="if-changed"} 3'))
    assert_true(_has(text, 'js_placement_pass_jobs_placed_total{pass="always"} 2'))
    assert_true(_has(text, 'js_placement_pass_jobs_placed_total{pass="if-changed"} 1'))


def test_the_recorder_keeps_the_longest_wait_until_a_take_sets_it_back() raises:
    """The recorder keeps the longest wait of every pass and of the passes that
    found room; a take reads both and sets them back to zero."""
    var recorder = Recorder()
    assert_equal(recorder.take_oldest_queued()[0], 0)
    recorder.oldest_queued(secs(40), True)
    recorder.oldest_queued(secs(90), False)
    recorder.oldest_queued(secs(60), True)
    recorder.oldest_queued(secs(10), False)
    var taken = recorder.take_oldest_queued()
    assert_equal(taken[0], secs(90))
    assert_equal(taken[1], secs(60))
    taken = recorder.take_oldest_queued()
    assert_equal(taken[0], 0)
    assert_equal(taken[1], 0)
    recorder.oldest_queued(secs(5), True)
    taken = recorder.take_oldest_queued()
    assert_equal(taken[0], secs(5))
    assert_equal(taken[1], secs(5))


def test_a_map_keyed_from_outside_holds_a_fixed_number_of_keys() raises:
    """A recorder keeps at most `TALLY_KEYS` hosts, routes and abandoned
    routes; one past the bound is not counted and the keys kept still count."""
    var recorder = Recorder()
    for i in range(TALLY_KEYS + 1):
        var name = "h" + String(10_000 + i)
        recorder.unknown_listing_guarded(name)
        recorder.request_served(name, ms(1), 0, 0)
        recorder.request_abandoned(name, ms(1))
    recorder.unknown_listing_guarded("h10000")
    recorder.request_served("h10000", ms(1), 1, 1)
    recorder.request_abandoned("h10000", ms(1))
    var text = _text(recorder)
    assert_true(_has(text, 'js_unknown_listing_guarded_total{host="h10000"} 2'))
    assert_true('host="h' + String(10_000 + TALLY_KEYS) + '"' not in text)
    assert_true('route="h' + String(10_000 + TALLY_KEYS) + '"' not in text)
    assert_true(_has(text, 'js_requests_total{route="h10000"} 2'))
    assert_true(_has(text, 'js_request_abandoned_seconds_count{route="h10000"} 2'))
    assert_true(_has(text, 'js_request_statements_total{route="h10000"} 1'))


def main() raises:
    test_a_new_recorder_writes_every_fixed_series_at_zero_and_no_dynamic_one()
    test_a_copy_of_a_recorder_is_a_handle_on_the_same_counters()
    test_a_placed_jobs_wait_counts_in_the_family_of_its_class_only()
    test_a_start_is_counted_under_the_operating_system_its_host_reported()
    test_a_start_failure_is_counted_by_its_code_and_another_text_is_not()
    test_a_retry_counts_by_how_the_attempt_ended_and_exhausted_attempts_once()
    test_every_end_is_counted_once_under_its_state_and_reason()
    test_the_brake_counts_a_held_pass_and_the_gauge_is_the_last_passes()
    test_a_pass_counts_where_it_took_the_job_tables_from()
    test_a_submit_phase_and_a_job_pass_are_timed_in_their_histograms()
    test_a_callback_answer_is_counted_under_its_result()
    test_the_recorder_counts_each_refusal_by_host_and_reason_in_byte_order()
    test_a_refusal_code_outside_the_label_rule_is_counted_as_other()
    test_a_streak_change_is_counted_by_host_and_change()
    test_the_bodies_over_the_cap_and_the_unknown_jobs_are_counted()
    test_a_pool_name_is_written_escaped()
    test_only_a_launch_that_fails_over_counts_as_a_failover_and_each_pool_is_its_own()
    test_a_request_is_counted_by_route_with_its_bill_and_an_abandoned_one_apart()
    test_each_placement_pass_is_timed_under_its_kind_with_the_jobs_it_examined_and_placed()
    test_the_recorder_keeps_the_longest_wait_until_a_take_sets_it_back()
    test_a_map_keyed_from_outside_holds_a_fixed_number_of_keys()
    print("test_recorder: PASS")
