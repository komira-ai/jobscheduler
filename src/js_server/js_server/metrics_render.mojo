# =============================================================================
# metrics_render.mojo: the text a scrape answers: the snapshot it read and the
# events the recorder counted, in the Prometheus text format, every family with
# its HELP and TYPE lines and in a fixed order, so the same state renders the
# same text.
#
# The port of `render`, `hosts`, `orphans` and the tables of the hosts' gauges
# (`PER_HOST`, `PER_SUM`) of crates/js-lease-server/src/metrics/render.rs. The
# families of the recorder are written by `Recorder.write`
# (js_server_metrics); those of the placement by `write_placement`
# (metrics_placement.mojo) and those of the curve mode and the memory shadow by
# metrics_curves.mojo.
#
# Differences from the Rust code:
# - A duration is nanoseconds and is written by `seconds_ns`.
# - The gauges of a host (`PER_HOST`, `PER_SUM`) are read by slot, by `_per_host`
#   and `_per_sum`, rather than by a table of function pointers.
# =============================================================================

from js_server_metrics import Recorder, family, label, pair, sample, seconds_ns
from js_types import HostMark

from .metrics_curves import write_curves, write_memory_shadow
from .metrics_help import (
    JS_CALLBACK_PENDING_HELP,
    JS_HOST_CPU_BOOKED_FLAT_MILLICORES_HELP,
    JS_HOST_CPU_BOOKED_MAX_MILLICORES_HELP,
    JS_HOST_CPU_BOOKED_MAX_OFFSET_SECONDS_HELP,
    JS_HOST_CPU_BOOKED_MILLICORES_HELP,
    JS_HOST_CPU_FREE_MILLICORES_HELP,
    JS_HOST_MEMORY_BOOKED_BYTES_HELP,
    JS_HOST_MEMORY_BOOKED_FLAT_BYTES_HELP,
    JS_HOST_MEMORY_BOOKED_MAX_BYTES_HELP,
    JS_HOST_MEMORY_BOOKED_MAX_OFFSET_SECONDS_HELP,
    JS_HOST_MEMORY_FREE_BYTES_HELP,
    JS_HOST_OLDEST_ORPHAN_AGE_SECONDS_HELP,
    JS_HOST_ORPHANS_HELP,
    JS_HOST_WHOLE_MARK_HELP,
    JS_JOBS_HELP,
    JS_QUEUE_OLDEST_AGE_SECONDS_HELP,
    JS_QUEUE_OLDEST_AGE_SECONDS_MAX_HELP,
    JS_QUEUE_OLDEST_AGE_SECONDS_WHILE_FREE_CPU_HELP,
)
from .metrics_placement import write_placement
from .metrics_snapshot import HostSeen, JobsSeen, Snapshot


def mark_text(mark: HostMark) -> String:
    """How a host set aside is spelled in a label: `reserved`, `held`,
    `draining` or `releasing`."""
    if mark == HostMark.Reserved:
        return String("reserved")
    if mark == HostMark.Held:
        return String("held")
    if mark == HostMark.Draining:
        return String("draining")
    return String("releasing")


def _orphans(mut out: String, jobs: JobsSeen):
    """The hosts that hold orphans now, each with how many and how long the
    oldest has been listed."""
    family(out, "js_host_orphans", "gauge", JS_HOST_ORPHANS_HELP)
    for i in range(len(jobs.orphans)):
        sample(out, "js_host_orphans", pair("host", jobs.orphans[i].host), String(jobs.orphans[i].count))
    family(out, "js_host_oldest_orphan_age_seconds", "gauge", JS_HOST_OLDEST_ORPHAN_AGE_SECONDS_HELP)
    for i in range(len(jobs.orphans)):
        sample(
            out,
            "js_host_oldest_orphan_age_seconds",
            pair("host", jobs.orphans[i].host),
            seconds_ns(jobs.orphans[i].oldest_ns),
        )


def _jobs(mut out: String, jobs: JobsSeen, recorder: Recorder):
    """The jobs block: the jobs by state, the age of the oldest queued job (and
    the longest since the last scrape), the pending callbacks and the
    orphans."""
    family(out, "js_jobs", "gauge", JS_JOBS_HELP)
    sample(out, "js_jobs", pair("state", "queued"), String(jobs.by_state[0]))
    sample(out, "js_jobs", pair("state", "placed"), String(jobs.by_state[1]))
    sample(out, "js_jobs", pair("state", "starting"), String(jobs.by_state[2]))
    sample(out, "js_jobs", pair("state", "running"), String(jobs.by_state[3]))
    family(out, "js_queue_oldest_age_seconds", "gauge", JS_QUEUE_OLDEST_AGE_SECONDS_HELP)
    out += "js_queue_oldest_age_seconds " + seconds_ns(jobs.oldest_queued_ns) + "\n"
    var taken = recorder.take_oldest_queued()
    var longest = taken[0]
    if jobs.oldest_queued_ns > longest:
        longest = jobs.oldest_queued_ns
    family(out, "js_queue_oldest_age_seconds_max", "gauge", JS_QUEUE_OLDEST_AGE_SECONDS_MAX_HELP)
    out += "js_queue_oldest_age_seconds_max " + seconds_ns(longest) + "\n"
    family(
        out,
        "js_queue_oldest_age_seconds_while_free_cpu",
        "gauge",
        JS_QUEUE_OLDEST_AGE_SECONDS_WHILE_FREE_CPU_HELP,
    )
    out += "js_queue_oldest_age_seconds_while_free_cpu " + seconds_ns(taken[1]) + "\n"
    family(out, "js_callback_pending", "gauge", JS_CALLBACK_PENDING_HELP)
    out += "js_callback_pending " + String(jobs.callbacks_pending) + "\n"
    _orphans(out, jobs)


def _per_host_name(slot: Int) -> String:
    if slot == 0:
        return "js_host_cpu_booked_millicores"
    if slot == 1:
        return "js_host_cpu_free_millicores"
    if slot == 2:
        return "js_host_memory_booked_bytes"
    if slot == 3:
        return "js_host_memory_free_bytes"
    if slot == 4:
        return "js_host_cpu_booked_flat_millicores"
    return "js_host_memory_booked_flat_bytes"


def _per_host_help(slot: Int) -> String:
    if slot == 0:
        return String(JS_HOST_CPU_BOOKED_MILLICORES_HELP)
    if slot == 1:
        return String(JS_HOST_CPU_FREE_MILLICORES_HELP)
    if slot == 2:
        return String(JS_HOST_MEMORY_BOOKED_BYTES_HELP)
    if slot == 3:
        return String(JS_HOST_MEMORY_FREE_BYTES_HELP)
    if slot == 4:
        return String(JS_HOST_CPU_BOOKED_FLAT_MILLICORES_HELP)
    return String(JS_HOST_MEMORY_BOOKED_FLAT_BYTES_HELP)


def _per_host(slot: Int, host: HostSeen) -> UInt64:
    if slot == 0:
        return host.cpu.booked
    if slot == 1:
        return host.cpu.free
    if slot == 2:
        return host.memory.booked
    if slot == 3:
        return host.memory.free
    if slot == 4:
        return host.cpu_flat
    return host.memory_flat


def _per_sum_name(slot: Int) -> String:
    if slot == 0:
        return "js_host_cpu_booked_max_millicores"
    if slot == 1:
        return "js_host_memory_booked_max_bytes"
    if slot == 2:
        return "js_host_cpu_booked_max_offset_seconds"
    return "js_host_memory_booked_max_offset_seconds"


def _per_sum_help(slot: Int) -> String:
    if slot == 0:
        return String(JS_HOST_CPU_BOOKED_MAX_MILLICORES_HELP)
    if slot == 1:
        return String(JS_HOST_MEMORY_BOOKED_MAX_BYTES_HELP)
    if slot == 2:
        return String(JS_HOST_CPU_BOOKED_MAX_OFFSET_SECONDS_HELP)
    return String(JS_HOST_MEMORY_BOOKED_MAX_OFFSET_SECONDS_HELP)


def _per_sum(slot: Int, host: HostSeen) -> Optional[String]:
    """The value of the sum gauge `slot` of `host`; none for a host with no
    such sum."""
    if slot == 0 or slot == 2:
        if not host.cpu_sum:
            return Optional[String]()
        var sum = host.cpu_sum.value()
        if slot == 0:
            return Optional[String](String(sum.max))
        return Optional[String](seconds_ns(sum.max_offset_ms * 1_000_000))
    if not host.memory_sum:
        return Optional[String]()
    var sum = host.memory_sum.value()
    if slot == 1:
        return Optional[String](String(sum.max))
    return Optional[String](seconds_ns(sum.max_offset_ms * 1_000_000))


def _hosts(mut out: String, seen: Snapshot):
    """The gauges of each host's CPU and memory, the largest totals of the
    curve hosts' sums and the hosts set aside whole."""
    for slot in range(6):
        var name = _per_host_name(slot)
        family(out, name, "gauge", _per_host_help(slot))
        for i in range(len(seen.hosts)):
            sample(out, name, pair("host", seen.hosts[i].host.as_str()), String(_per_host(slot, seen.hosts[i])))
    for slot in range(4):
        var name = _per_sum_name(slot)
        family(out, name, "gauge", _per_sum_help(slot))
        for i in range(len(seen.hosts)):
            var value = _per_sum(slot, seen.hosts[i])
            if value:
                sample(out, name, pair("host", seen.hosts[i].host.as_str()), value.value())
    family(out, "js_host_whole_mark", "gauge", JS_HOST_WHOLE_MARK_HELP)
    for i in range(len(seen.hosts)):
        if seen.hosts[i].mark:
            var labels = pair("host", seen.hosts[i].host.as_str()) + "," + pair("state", mark_text(seen.hosts[i].mark.value()))
            sample(out, "js_host_whole_mark", labels, "1")


def render(seen: Snapshot, recorder: Recorder) -> String:
    """The text of a scrape that read `seen`, with the events `recorder`
    counted."""
    var out = String()
    if seen.jobs:
        _jobs(out, seen.jobs.value(), recorder)
    recorder.write(out)
    _hosts(out, seen)
    write_placement(out, seen)
    if seen.curves:
        write_curves(out, seen.curves.value())
    if seen.memory:
        write_memory_shadow(out, seen.memory.value())
    return out^
