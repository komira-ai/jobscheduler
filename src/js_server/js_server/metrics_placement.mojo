# =============================================================================
# metrics_placement.mojo: the families of the placement by load: what admission
# has done, how each host is charged, what each host's agent reported besides
# its load, how the runs freed while serving did against what they booked, and
# how their checks against the classes' profiles came out.
#
# The port of crates/js-lease-server/src/metrics/placement.rs. The figures of
# the placer come from one `Telemetry` read at the scrape; with none (the server
# has no placer) each of those families is written as its HELP and TYPE lines
# alone. The families of the registry's hosts are written from the hosts read.
#
# Differences from the Rust code:
# - A series is written by `_row` (a name, its label text, a value text); there
#   is no table of function pointers: each gauge of a host's load has a small
#   function that reads it (`_load_of`), chosen by its slot in the table of
#   names.
# - `decimal` is js_server_metrics' `decimal` (integer arithmetic).
# =============================================================================

from js_placer import RatioHistogram, Telemetry, fit_bounds_permille
from js_placer.telemetry import CheckCounts, HostLoad
from js_server_metrics import counter, decimal, family, pair, sample, seconds_us

from .metrics_help import (
    JS_CURVE_CHECKS_TOTAL_HELP,
    JS_CURVE_OVERRUNS_TOTAL_HELP,
    JS_HOST_ACTIONS_OOM_EVENTS_TOTAL_HELP,
    JS_HOST_AGENT_INFO_HELP,
    JS_HOST_AGENT_RSS_BYTES_HELP,
    JS_HOST_AGENT_START_SECONDS_HELP,
    JS_HOST_CPU_CAPACITY_MILLICORES_HELP,
    JS_HOST_CPU_MEASURED_MILLICORES_HELP,
    JS_HOST_CPU_PREDICTED_MILLICORES_HELP,
    JS_HOST_CPU_PRESSURE_SOME_SECONDS_TOTAL_HELP,
    JS_HOST_CPU_UNCOVERED_MILLICORES_HELP,
    JS_HOST_LOAD_FALLBACK_HELP,
    JS_HOST_MEMORY_CAPACITY_BYTES_HELP,
    JS_HOST_MEMORY_PREDICTED_BYTES_HELP,
    JS_HOST_MEMORY_UNCOVERED_BYTES_HELP,
    JS_HOST_MEMORY_WORKING_SET_BYTES_HELP,
    JS_HOST_SWAP_USED_BYTES_HELP,
    JS_HOSTS_KEPT_EMPTY_HELP,
    JS_LOAD_FLOOR_BINDS_TOTAL_HELP,
    JS_LOAD_FLOOR_WINDOWS_TOTAL_HELP,
    JS_LOAD_READINGS_TOTAL_HELP,
    JS_PLACEMENT_ADMISSIONS_COLD_TOTAL_HELP,
    JS_PLACEMENT_ADMISSIONS_FALLBACK_TOTAL_HELP,
    JS_PLACEMENT_ADMISSIONS_TOTAL_HELP,
    JS_PLACEMENT_DECIDED_TOTAL_HELP,
    JS_PLACEMENT_SCORE_EVALUATIONS_TOTAL_HELP,
    JS_PLACEMENT_SCORED_TOTAL_HELP,
    JS_PROFILE_BUDGET_BYTES_HELP,
    JS_PROFILE_CLASSES_DROPPED_TOTAL_HELP,
    JS_PROFILE_HELD_BYTES_HELP,
    JS_PROFILE_OVER_BUDGET_HELP,
    JS_PROFILE_OVER_BUDGET_TOTAL_HELP,
    JS_RUN_CPU_MEAN_OVER_BOOKED_HELP,
    JS_RUN_CPU_PEAK_OVER_MEAN_HELP,
    JS_RUN_MEMORY_KILLS_TOTAL_HELP,
    JS_RUN_MEMORY_PEAK_OVER_BOOKED_HELP,
)
from .metrics_snapshot import HostSeen, Snapshot


def _row(mut out: String, name: String, labels: String, value: String):
    """One series of `name`: its label text and its value."""
    sample(out, name, labels, value)


def _scalar(mut out: String, name: String, kind: String, help: String, value: Optional[UInt64]):
    """`value` as `name`'s one series, when there is one, under its family
    lines."""
    family(out, name, kind, help)
    if value:
        out += name + " " + String(value.value()) + "\n"


def _admission(mut out: String, telemetry: Optional[Telemetry]):
    """The counters of admission, which count since the scheduler was built."""
    var zero = Optional[UInt64]()
    if telemetry:
        ref c = telemetry.value().counters
        _scalar(out, "js_placement_admissions_total", "counter", JS_PLACEMENT_ADMISSIONS_TOTAL_HELP, Optional[UInt64](c.admitted))
        _scalar(out, "js_placement_admissions_fallback_total", "counter", JS_PLACEMENT_ADMISSIONS_FALLBACK_TOTAL_HELP, Optional[UInt64](c.admitted_fallback))
        _scalar(out, "js_placement_admissions_cold_total", "counter", JS_PLACEMENT_ADMISSIONS_COLD_TOTAL_HELP, Optional[UInt64](c.admitted_cold))
        _scalar(out, "js_placement_scored_total", "counter", JS_PLACEMENT_SCORED_TOTAL_HELP, Optional[UInt64](c.scored))
        family(out, "js_placement_decided_total", "counter", JS_PLACEMENT_DECIDED_TOTAL_HELP)
        _row(out, "js_placement_decided_total", pair("key", "slack"), String(c.chose_slack))
        _row(out, "js_placement_decided_total", pair("key", "distrusted"), String(c.chose_distrusted))
        _row(out, "js_placement_decided_total", pair("key", "concentrated"), String(c.chose_concentrated))
        _row(out, "js_placement_decided_total", pair("key", "tie-break"), String(c.chose_by_tie_break))
        _scalar(out, "js_placement_score_evaluations_total", "counter", JS_PLACEMENT_SCORE_EVALUATIONS_TOTAL_HELP, Optional[UInt64](c.score_evaluations))
        family(out, "js_load_readings_total", "counter", JS_LOAD_READINGS_TOTAL_HELP)
        _row(out, "js_load_readings_total", pair("result", "accepted"), String(c.readings_accepted))
        _row(out, "js_load_readings_total", pair("result", "dropped"), String(c.readings_dropped))
        _scalar(out, "js_load_floor_windows_total", "counter", JS_LOAD_FLOOR_WINDOWS_TOTAL_HELP, Optional[UInt64](c.floor_windows))
        _scalar(out, "js_load_floor_binds_total", "counter", JS_LOAD_FLOOR_BINDS_TOTAL_HELP, Optional[UInt64](c.floor_binds))
        return
    _scalar(out, "js_placement_admissions_total", "counter", JS_PLACEMENT_ADMISSIONS_TOTAL_HELP, zero)
    _scalar(out, "js_placement_admissions_fallback_total", "counter", JS_PLACEMENT_ADMISSIONS_FALLBACK_TOTAL_HELP, zero)
    _scalar(out, "js_placement_admissions_cold_total", "counter", JS_PLACEMENT_ADMISSIONS_COLD_TOTAL_HELP, zero)
    _scalar(out, "js_placement_scored_total", "counter", JS_PLACEMENT_SCORED_TOTAL_HELP, zero)
    family(out, "js_placement_decided_total", "counter", JS_PLACEMENT_DECIDED_TOTAL_HELP)
    _scalar(out, "js_placement_score_evaluations_total", "counter", JS_PLACEMENT_SCORE_EVALUATIONS_TOTAL_HELP, zero)
    family(out, "js_load_readings_total", "counter", JS_LOAD_READINGS_TOTAL_HELP)
    _scalar(out, "js_load_floor_windows_total", "counter", JS_LOAD_FLOOR_WINDOWS_TOTAL_HELP, zero)
    _scalar(out, "js_load_floor_binds_total", "counter", JS_LOAD_FLOOR_BINDS_TOTAL_HELP, zero)


comptime _LOAD_GAUGES = 9


def _load_name(slot: Int) -> String:
    if slot == 0:
        return "js_host_cpu_capacity_millicores"
    if slot == 1:
        return "js_host_memory_capacity_bytes"
    if slot == 2:
        return "js_host_cpu_measured_millicores"
    if slot == 3:
        return "js_host_memory_working_set_bytes"
    if slot == 4:
        return "js_host_cpu_predicted_millicores"
    if slot == 5:
        return "js_host_cpu_uncovered_millicores"
    if slot == 6:
        return "js_host_memory_predicted_bytes"
    if slot == 7:
        return "js_host_memory_uncovered_bytes"
    return "js_host_load_fallback"


def _load_help(slot: Int) -> String:
    if slot == 0:
        return String(JS_HOST_CPU_CAPACITY_MILLICORES_HELP)
    if slot == 1:
        return String(JS_HOST_MEMORY_CAPACITY_BYTES_HELP)
    if slot == 2:
        return String(JS_HOST_CPU_MEASURED_MILLICORES_HELP)
    if slot == 3:
        return String(JS_HOST_MEMORY_WORKING_SET_BYTES_HELP)
    if slot == 4:
        return String(JS_HOST_CPU_PREDICTED_MILLICORES_HELP)
    if slot == 5:
        return String(JS_HOST_CPU_UNCOVERED_MILLICORES_HELP)
    if slot == 6:
        return String(JS_HOST_MEMORY_PREDICTED_BYTES_HELP)
    if slot == 7:
        return String(JS_HOST_MEMORY_UNCOVERED_BYTES_HELP)
    return String(JS_HOST_LOAD_FALLBACK_HELP)


def _load_of(slot: Int, host: HostLoad) -> Optional[UInt64]:
    """The gauge `slot` of a host's load; none writes no series for the
    host."""
    if slot == 0:
        return Optional[UInt64](host.cpu_capacity_millis)
    if slot == 1:
        return Optional[UInt64](host.memory_capacity_bytes)
    if slot == 2:
        if host.load.measured_cpu_millis:
            return Optional[UInt64](UInt64(host.load.measured_cpu_millis.value()))
        return Optional[UInt64]()
    if slot == 3:
        return host.load.working_set_bytes
    if slot == 4:
        return Optional[UInt64](host.load.predicted_cpu_millis)
    if slot == 5:
        return Optional[UInt64](host.load.uncovered_cpu_millis)
    if slot == 6:
        return Optional[UInt64](host.load.predicted_memory_bytes)
    if slot == 7:
        return Optional[UInt64](host.load.uncovered_memory_bytes)
    return Optional[UInt64](UInt64(1) if host.load.fallback else UInt64(0))


def _loads(mut out: String, telemetry: Optional[Telemetry]):
    """The gauges of how each host that is a worker of the scheduler is
    charged."""
    for slot in range(_LOAD_GAUGES):
        var name = _load_name(slot)
        family(out, name, "gauge", _load_help(slot))
        if not telemetry:
            continue
        ref hosts = telemetry.value().hosts
        for i in range(len(hosts)):
            var value = _load_of(slot, hosts.value_at(i))
            if value:
                _row(out, name, pair("host", hosts.key_at(i).as_str()), String(value.value()))


def _reports(mut out: String, hosts: List[HostSeen]):
    """What the hosts' agents reported besides what the scheduler charges, and
    how many hosts stand empty."""
    var name = String("js_host_cpu_pressure_some_seconds_total")
    family(out, name, "counter", JS_HOST_CPU_PRESSURE_SOME_SECONDS_TOTAL_HELP)
    for i in range(len(hosts)):
        if hosts[i].cpu_pressure_some_usec:
            _row(out, name, pair("host", hosts[i].host.as_str()), seconds_us(hosts[i].cpu_pressure_some_usec.value()))
    name = "js_host_actions_oom_events_total"
    family(out, name, "counter", JS_HOST_ACTIONS_OOM_EVENTS_TOTAL_HELP)
    for i in range(len(hosts)):
        if hosts[i].actions_oom_events:
            _row(out, name, pair("host", hosts[i].host.as_str()), String(hosts[i].actions_oom_events.value()))
    name = "js_host_swap_used_bytes"
    family(out, name, "gauge", JS_HOST_SWAP_USED_BYTES_HELP)
    for i in range(len(hosts)):
        if hosts[i].host_swap_used_bytes:
            _row(out, name, pair("host", hosts[i].host.as_str()), String(hosts[i].host_swap_used_bytes.value()))
    name = "js_host_agent_info"
    family(out, name, "gauge", JS_HOST_AGENT_INFO_HELP)
    for i in range(len(hosts)):
        if hosts[i].agent_version:
            var labels = pair("host", hosts[i].host.as_str()) + "," + pair("version", hosts[i].agent_version.value())
            _row(out, name, labels, "1")
    name = "js_host_agent_start_seconds"
    family(out, name, "gauge", JS_HOST_AGENT_START_SECONDS_HELP)
    for i in range(len(hosts)):
        if hosts[i].agent_start_secs:
            _row(out, name, pair("host", hosts[i].host.as_str()), String(hosts[i].agent_start_secs.value()))
    name = "js_host_agent_rss_bytes"
    family(out, name, "gauge", JS_HOST_AGENT_RSS_BYTES_HELP)
    for i in range(len(hosts)):
        if hosts[i].agent_rss_bytes:
            _row(out, name, pair("host", hosts[i].host.as_str()), String(hosts[i].agent_rss_bytes.value()))
    var empty = UInt64(0)
    for i in range(len(hosts)):
        if hosts[i].live and not hosts[i].mark and hosts[i].cpu_flat == 0 and hosts[i].memory_flat == 0:
            empty += 1
    _scalar(out, "js_hosts_kept_empty", "gauge", JS_HOSTS_KEPT_EMPTY_HELP, Optional[UInt64](empty))


def _ratio_histogram(mut out: String, name: String, help: String, held: Optional[RatioHistogram]):
    """One histogram of a ratio, its buckets cumulative; with none, its family
    lines alone."""
    family(out, name, "histogram", help)
    if not held:
        return
    var bounds = fit_bounds_permille()
    var below = UInt64(0)
    var counts = held.value().counts.copy()
    for i in range(len(bounds)):
        below += counts[i]
        out += name + '_bucket{le="' + decimal(bounds[i]) + '"} ' + String(below) + "\n"
    var total = below + counts[len(bounds)]
    out += name + '_bucket{le="+Inf"} ' + String(total) + "\n"
    out += name + "_sum " + decimal(held.value().sum_permille) + "\n"
    out += name + "_count " + String(total) + "\n"


def _fit(mut out: String, telemetry: Optional[Telemetry]):
    """How the runs freed while serving did against what they booked."""
    var mean = Optional[RatioHistogram]()
    var peak = Optional[RatioHistogram]()
    var memory = Optional[RatioHistogram]()
    var kills = Optional[UInt64]()
    if telemetry:
        ref fit = telemetry.value().fit
        mean = Optional[RatioHistogram](fit.cpu_mean_over_booked.copy())
        peak = Optional[RatioHistogram](fit.cpu_peak_over_mean.copy())
        memory = Optional[RatioHistogram](fit.memory_peak_over_booked.copy())
        kills = Optional[UInt64](fit.memory_kills)
    _ratio_histogram(out, "js_run_cpu_mean_over_booked", JS_RUN_CPU_MEAN_OVER_BOOKED_HELP, mean)
    _ratio_histogram(out, "js_run_cpu_peak_over_mean", JS_RUN_CPU_PEAK_OVER_MEAN_HELP, peak)
    _ratio_histogram(out, "js_run_memory_peak_over_booked", JS_RUN_MEMORY_PEAK_OVER_BOOKED_HELP, memory)
    _scalar(out, "js_run_memory_kills_total", "counter", JS_RUN_MEMORY_KILLS_TOTAL_HELP, kills)


def _status_name(slot: Int) -> String:
    if slot == 0:
        return "learned"
    if slot == 1:
        return "not-learned"
    if slot == 2:
        return "no-series"
    if slot == 3:
        return "partial"
    if slot == 4:
        return "disagrees"
    return "not-a-success"


def _by_status(counts: CheckCounts, slot: Int) -> UInt64:
    if slot == 0:
        return counts.learned
    if slot == 1:
        return counts.not_learned
    if slot == 2:
        return counts.no_series
    if slot == 3:
        return counts.partial
    if slot == 4:
        return counts.disagrees
    return counts.not_a_success


def _checks(mut out: String, telemetry: Optional[Telemetry]):
    """The checks of the runs freed while serving against their classes'
    profiles."""
    family(out, "js_curve_checks_total", "counter", JS_CURVE_CHECKS_TOTAL_HELP)
    if telemetry:
        for r in range(2):
            var resource = "cpu" if r == 0 else "memory"
            var counts = telemetry.value().checks.cpu if r == 0 else telemetry.value().checks.memory
            for slot in range(6):
                var labels = pair("resource", resource) + "," + pair("status", _status_name(slot))
                _row(out, "js_curve_checks_total", labels, String(_by_status(counts, slot)))
    family(out, "js_curve_overruns_total", "counter", JS_CURVE_OVERRUNS_TOTAL_HELP)
    if telemetry:
        _row(out, "js_curve_overruns_total", pair("resource", "cpu"), String(telemetry.value().checks.cpu.overran))
        _row(out, "js_curve_overruns_total", pair("resource", "memory"), String(telemetry.value().checks.memory.overran))


def _profiles(mut out: String, telemetry: Optional[Telemetry]):
    """What the class profiles hold against their budget, and the classes that
    went each way; only the family lines when the placer keeps no profiles."""
    var held = Optional[UInt64]()
    var budget = Optional[UInt64]()
    var over = Optional[UInt64]()
    var crossings = Optional[UInt64]()
    if telemetry and telemetry.value().profiles:
        ref memory = telemetry.value().profiles.value()
        held = Optional[UInt64](memory.held_bytes)
        budget = memory.budget_bytes
        if memory.budget_bytes:
            over = Optional[UInt64](UInt64(1) if memory.over_budget else UInt64(0))
            crossings = Optional[UInt64](memory.over_budget_total)
    _scalar(out, "js_profile_held_bytes", "gauge", JS_PROFILE_HELD_BYTES_HELP, held)
    _scalar(out, "js_profile_budget_bytes", "gauge", JS_PROFILE_BUDGET_BYTES_HELP, budget)
    family(out, "js_profile_classes_dropped_total", "counter", JS_PROFILE_CLASSES_DROPPED_TOTAL_HELP)
    if telemetry and telemetry.value().profiles:
        ref memory = telemetry.value().profiles.value()
        _row(out, "js_profile_classes_dropped_total", pair("reason", "idle"), String(memory.released))
        _row(out, "js_profile_classes_dropped_total", pair("reason", "budget"), String(memory.evicted))
    _scalar(out, "js_profile_over_budget", "gauge", JS_PROFILE_OVER_BUDGET_HELP, over)
    _scalar(out, "js_profile_over_budget_total", "counter", JS_PROFILE_OVER_BUDGET_TOTAL_HELP, crossings)


def write_placement(mut out: String, seen: Snapshot):
    """Appends the families of the placement and of the hosts' reports, after
    the hosts' own gauges."""
    _admission(out, seen.telemetry)
    _loads(out, seen.telemetry)
    _reports(out, seen.hosts)
    _fit(out, seen.telemetry)
    _checks(out, seen.telemetry)
    _profiles(out, seen.telemetry)
