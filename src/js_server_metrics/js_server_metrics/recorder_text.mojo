# =============================================================================
# recorder_text.mojo: the families of the events the recorder counted, in the
# order a scrape writes them.
#
# The port of the second half of `render` (from `js_job_placements_total` to the
# placement passes) of crates/js-lease-server/src/metrics/render.rs, with
# `start::write`, `AbsentBrake::render`, `ends::write`, `Streaks::render`
# and `requests::write`.
#
# Differences from the Rust code:
# - The families of the snapshot (the jobs, the hosts, the placement) come
#   before and after them and are `js_server`'s; this writes the recorder's
#   alone, from one consistent read of its cells.
# =============================================================================

from .help import (
    JS_ABSENT_BRAKE_HOSTS_HELP,
    JS_ABSENT_BRAKE_PASSES_TOTAL_HELP,
    JS_ACQUIRES_TOTAL_HELP,
    JS_ACQUIRE_FAILOVERS_TOTAL_HELP,
    JS_AGENT_BODIES_TOO_LARGE_TOTAL_HELP,
    JS_AGENT_START_REFUSALS_TOTAL_HELP,
    JS_CALLBACK_DELIVERIES_TOTAL_HELP,
    JS_HOST_START_STREAK_TOTAL_HELP,
    JS_JOB_ATTEMPTS_EXHAUSTED_TOTAL_HELP,
    JS_JOB_MEMORY_ENDS_TOTAL_HELP,
    JS_JOB_PASS_DURATION_SECONDS_HELP,
    JS_JOB_PLACEMENTS_TOTAL_HELP,
    JS_JOB_RETRIES_TOTAL_HELP,
    JS_JOB_START_FAILURES_TOTAL_HELP,
    JS_JOB_START_SECONDS_HELP,
    JS_JOB_TABLES_TOTAL_HELP,
    JS_JOBS_ENDED_TOTAL_HELP,
    JS_JOBS_LOST_TOTAL_HELP,
    JS_PLACEMENT_PASS_DURATION_SECONDS_HELP,
    JS_PLACEMENT_PASS_JOBS_EXAMINED_TOTAL_HELP,
    JS_PLACEMENT_PASS_JOBS_PLACED_TOTAL_HELP,
    JS_PLACEMENT_REFUSALS_TOTAL_HELP,
    JS_QUEUE_WAIT_MERGE_QUEUE_SECONDS_HELP,
    JS_QUEUE_WAIT_PR_CHECK_SECONDS_HELP,
    JS_QUEUE_WAIT_RELEASE_SECONDS_HELP,
    JS_QUEUE_WAIT_SECONDS_HELP,
    JS_REQUEST_ABANDONED_SECONDS_HELP,
    JS_REQUEST_BLOCKING_TASKS_TOTAL_HELP,
    JS_REQUEST_DURATION_SECONDS_HELP,
    JS_REQUEST_STATEMENTS_TOTAL_HELP,
    JS_REQUESTS_TOTAL_HELP,
    JS_STORE_WRITE_FAILURES_TOTAL_HELP,
    JS_SUBMIT_PHASE_SECONDS_HELP,
    JS_UNKNOWN_JOBS_FOUND_TOTAL_HELP,
    JS_UNKNOWN_LISTING_GUARDED_TOTAL_HELP,
)
from .recorder_cells import (
    RecorderCells,
    agent_routes,
    callback_results,
    end_reasons,
    end_states,
    failure_codes,
    memory_kinds,
    memory_outcomes,
    placement_passes,
    retry_outcomes,
    start_os,
    submit_phases,
    tables_from_labels,
)
from .tally import Tally
from .text import counter, family, label, pair, sample


def _by_label(
    mut out: String,
    name: String,
    help: String,
    label_name: String,
    values: List[String],
    counts: List[UInt64],
):
    """A counter with one series for each of `values`, in that order."""
    family(out, name, "counter", help)
    for i in range(len(values)):
        sample(out, name, label_name + '="' + values[i] + '"', String(counts[i]))


def _by_host(mut out: String, name: String, help: String, tally: Tally):
    """A counter with one series for each host the tally holds."""
    family(out, name, "counter", help)
    for i in range(len(tally)):
        sample(out, name, pair("host", tally.firsts[i]), String(tally.counts[i]))


def _by_host_and(
    mut out: String, name: String, help: String, second: String, tally: Tally
):
    """A counter with one series for each host and `second` the tally holds."""
    family(out, name, "counter", help)
    for i in range(len(tally)):
        var labels = pair("host", tally.firsts[i]) + "," + second + '="' + tally.seconds[i] + '"'
        sample(out, name, labels, String(tally.counts[i]))


def write_cells(ref cells: RecorderCells, mut out: String):
    """Appends the families of the events `cells` counted."""
    counter(out, "js_job_placements_total", JS_JOB_PLACEMENTS_TOTAL_HELP, cells.placed)
    cells.queue_wait.write(out, "js_queue_wait_seconds", JS_QUEUE_WAIT_SECONDS_HELP)
    cells.class_waits[0].write(
        out, "js_queue_wait_release_seconds", JS_QUEUE_WAIT_RELEASE_SECONDS_HELP
    )
    cells.class_waits[1].write(
        out, "js_queue_wait_pr_check_seconds", JS_QUEUE_WAIT_PR_CHECK_SECONDS_HELP
    )
    cells.class_waits[2].write(
        out, "js_queue_wait_merge_queue_seconds", JS_QUEUE_WAIT_MERGE_QUEUE_SECONDS_HELP
    )
    family(out, "js_job_start_seconds", "histogram", JS_JOB_START_SECONDS_HELP)
    var systems = start_os()
    for i in range(len(systems)):
        cells.job_start[i].write_series(out, "js_job_start_seconds", "os", systems[i])
    _by_label(
        out,
        "js_job_start_failures_total",
        JS_JOB_START_FAILURES_TOTAL_HELP,
        "code",
        failure_codes(),
        cells.start_failures,
    )
    counter(out, "js_jobs_lost_total", JS_JOBS_LOST_TOTAL_HELP, cells.lost)
    _by_label(
        out,
        "js_job_retries_total",
        JS_JOB_RETRIES_TOTAL_HELP,
        "outcome",
        retry_outcomes(),
        cells.retries,
    )
    counter(
        out,
        "js_job_attempts_exhausted_total",
        JS_JOB_ATTEMPTS_EXHAUSTED_TOTAL_HELP,
        cells.attempts_exhausted,
    )
    counter(
        out,
        "js_absent_brake_passes_total",
        JS_ABSENT_BRAKE_PASSES_TOTAL_HELP,
        cells.absent_passes,
    )
    family(out, "js_absent_brake_hosts", "gauge", JS_ABSENT_BRAKE_HOSTS_HELP)
    out += "js_absent_brake_hosts " + String(cells.absent_hosts) + "\n"
    _write_ends(cells, out)
    counter(
        out,
        "js_store_write_failures_total",
        JS_STORE_WRITE_FAILURES_TOTAL_HELP,
        cells.store_write_failures,
    )
    cells.job_pass.write(
        out, "js_job_pass_duration_seconds", JS_JOB_PASS_DURATION_SECONDS_HELP
    )
    _by_label(
        out,
        "js_job_tables_total",
        JS_JOB_TABLES_TOTAL_HELP,
        "from",
        tables_from_labels(),
        cells.job_tables,
    )
    family(out, "js_submit_phase_seconds", "histogram", JS_SUBMIT_PHASE_SECONDS_HELP)
    var phases = submit_phases()
    for i in range(len(phases)):
        cells.submit_phases[i].write_series(
            out, "js_submit_phase_seconds", "phase", phases[i]
        )
    _by_label(
        out,
        "js_callback_deliveries_total",
        JS_CALLBACK_DELIVERIES_TOTAL_HELP,
        "result",
        callback_results(),
        cells.callbacks,
    )
    _by_host_and(
        out,
        "js_placement_refusals_total",
        JS_PLACEMENT_REFUSALS_TOTAL_HELP,
        "reason",
        cells.refusals,
    )
    _by_host_and(
        out,
        "js_agent_start_refusals_total",
        JS_AGENT_START_REFUSALS_TOTAL_HELP,
        "code",
        cells.start_refusals,
    )
    _by_host_and(
        out,
        "js_host_start_streak_total",
        JS_HOST_START_STREAK_TOTAL_HELP,
        "change",
        cells.streaks,
    )
    _by_label(
        out,
        "js_agent_bodies_too_large_total",
        JS_AGENT_BODIES_TOO_LARGE_TOTAL_HELP,
        "route",
        agent_routes(),
        cells.bodies_too_large,
    )
    _by_host(
        out, "js_unknown_jobs_found_total", JS_UNKNOWN_JOBS_FOUND_TOTAL_HELP, cells.unknown_found
    )
    _by_host(
        out,
        "js_unknown_listing_guarded_total",
        JS_UNKNOWN_LISTING_GUARDED_TOTAL_HELP,
        cells.unknown_guarded,
    )
    family(out, "js_acquires_total", "counter", JS_ACQUIRES_TOTAL_HELP)
    for i in range(len(cells.acquires)):
        sample(
            out,
            "js_acquires_total",
            pair("pool", cells.acquires.firsts[i]),
            String(cells.acquires.counts[i]),
        )
    family(out, "js_acquire_failovers_total", "counter", JS_ACQUIRE_FAILOVERS_TOTAL_HELP)
    for i in range(len(cells.failed_over)):
        sample(
            out,
            "js_acquire_failovers_total",
            pair("pool", cells.failed_over.firsts[i]),
            String(cells.failed_over.counts[i]),
        )
    _write_requests(cells, out)


def _write_ends(ref cells: RecorderCells, mut out: String):
    """The ends of jobs by state and reason, and the memory kills by kind and
    outcome: every series is written, at 0 before its first."""
    family(out, "js_jobs_ended_total", "counter", JS_JOBS_ENDED_TOTAL_HELP)
    var states = end_states()
    var reasons = end_reasons()
    for i in range(len(states)):
        var labels = 'state="' + states[i] + '",reason="' + reasons[i] + '"'
        sample(out, "js_jobs_ended_total", labels, String(cells.ended[i]))
    family(out, "js_job_memory_ends_total", "counter", JS_JOB_MEMORY_ENDS_TOTAL_HELP)
    var kinds = memory_kinds()
    var outcomes = memory_outcomes()
    for k in range(len(kinds)):
        for o in range(len(outcomes)):
            var labels = 'kind="' + kinds[k] + '",outcome="' + outcomes[o] + '"'
            sample(out, "js_job_memory_ends_total", labels, String(cells.memory_ends[k * 3 + o]))


def _write_requests(ref cells: RecorderCells, mut out: String):
    """The families of the requests by route, and of the placement passes."""
    family(out, "js_requests_total", "counter", JS_REQUESTS_TOTAL_HELP)
    for i in range(len(cells.route_keys)):
        sample(
            out,
            "js_requests_total",
            pair("route", cells.route_keys[i]),
            String(cells.routes[i].took.count()),
        )
    family(out, "js_request_duration_seconds", "histogram", JS_REQUEST_DURATION_SECONDS_HELP)
    for i in range(len(cells.route_keys)):
        cells.routes[i].took.write_series(
            out, "js_request_duration_seconds", "route", label(cells.route_keys[i])
        )
    family(out, "js_request_statements_total", "counter", JS_REQUEST_STATEMENTS_TOTAL_HELP)
    for i in range(len(cells.route_keys)):
        sample(
            out,
            "js_request_statements_total",
            pair("route", cells.route_keys[i]),
            String(cells.routes[i].statements),
        )
    family(
        out, "js_request_blocking_tasks_total", "counter", JS_REQUEST_BLOCKING_TASKS_TOTAL_HELP
    )
    for i in range(len(cells.route_keys)):
        sample(
            out,
            "js_request_blocking_tasks_total",
            pair("route", cells.route_keys[i]),
            String(cells.routes[i].hand_offs),
        )
    family(out, "js_request_abandoned_seconds", "histogram", JS_REQUEST_ABANDONED_SECONDS_HELP)
    for i in range(len(cells.abandoned_keys)):
        cells.abandoned[i].write_series(
            out, "js_request_abandoned_seconds", "route", label(cells.abandoned_keys[i])
        )
    family(
        out,
        "js_placement_pass_duration_seconds",
        "histogram",
        JS_PLACEMENT_PASS_DURATION_SECONDS_HELP,
    )
    var kinds = placement_passes()
    for i in range(len(kinds)):
        cells.passes[i].write_series(
            out, "js_placement_pass_duration_seconds", "pass", kinds[i]
        )
    _by_label(
        out,
        "js_placement_pass_jobs_examined_total",
        JS_PLACEMENT_PASS_JOBS_EXAMINED_TOTAL_HELP,
        "pass",
        kinds,
        cells.examined,
    )
    _by_label(
        out,
        "js_placement_pass_jobs_placed_total",
        JS_PLACEMENT_PASS_JOBS_PLACED_TOTAL_HELP,
        "pass",
        kinds,
        cells.placed_by_pass,
    )
