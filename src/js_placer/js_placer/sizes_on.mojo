# =============================================================================
# sizes_on.mojo: the sizes of the jobs that book nothing: a job whose needs
# leave the CPU or the memory at zero is booked, for each dimension it leaves at
# zero, what the history of its class says (`docs/design/sizing.md`, section
# 7.7), through the estimator of `js_sizing`; and the log line of a placement
# the history sized.
#
# The port of the `impl JobSizes` of crates/js-sched-placer/src/sizes.rs
# (`sized`, `sized_from`, `fit`, `curve_checks`) and of `SchedPlacer::log_sized`.
# `set_bounds`, `size_of`, `cold_memory`, `cpu_of` and `cold_cpu` are
# defined in sizes_mean_on.mojo and imported here (so they are importable from
# this module too), and `floored`, which `sized` calls, is in
# sizes_retried_on.mojo.
#
# Differences from Rust:
#
#   - These are free functions taking the `JobSizes`; `fit()` is `run_fit`.
#   - `log_sized` takes the farm time `now` of the placement and the log of the
#     `JobSizes`. Rust also read the engine's memory shadow of the placement
#     (`engine.placed_memory`) and, when it had one, logged through its own
#     `log`; the walk that holds that shadow is not in this package, so only
#     the line of a placement with none is written:
#     `a job the history sized was placed`, with the job, the host, the class
#     and what sized it.
# =============================================================================

from js_jobs import JobRecord, Needs, SizedFrom
from js_sizing import Day
from js_types import HostId
from js_types.sched import FarmTime

from .log import LogField, LogLevel, quoted
from .sizes import JobSizes
from .sizes_base import class_name, day_of
from .sizes_mean_on import (
    SizedTriple,
    cold_cpu,
    cold_memory,
    cpu_of,
    set_bounds,
    size_of,
)
from .sizes_retried_on import floored
from .telemetry import CurveChecks, RunFit


def sized(sizes: JobSizes, job: JobRecord, day: Day) -> JobRecord:
    """`job` as the walk books it on `day`: a job whose needs leave the CPU or
    the memory at zero, with each of them sized from its class's history; any
    other job, and every job while no bounds are known (no host to place it on),
    as it is."""
    if not job.spec.needs.is_shape() or not sizes.bounds:
        return job.copy()
    var resources = job.spec.needs.resources()
    var cpu = resources.cpu_millis()
    var memory = resources.memory_bytes()
    if cpu != 0 and memory != 0:
        return job.copy()
    var books = floored(sizes, job, day, sizes.bounds.value())
    if cpu == 0:
        cpu = books[0]
    if memory == 0:
        memory = books[1]
    var out = job.copy()
    out.spec.needs = Needs.shape(resources^.with_cpu_millis(cpu).with_memory_bytes(memory))
    return out^


def sized_from(sizes: JobSizes, job: JobRecord, day: Day) -> Optional[SizedFrom]:
    """What sized `job` on `day` when it leaves its CPU or its memory at zero
    and a host is known; none for any other job, which `sized` leaves as it
    is."""
    if not job.spec.needs.is_shape() or not sizes.bounds:
        return Optional[SizedFrom]()
    var resources = job.spec.needs.resources()
    if resources.cpu_millis() != 0 and resources.memory_bytes() != 0:
        return Optional[SizedFrom]()
    return Optional[SizedFrom](size_of(sizes, job, day, sizes.bounds.value()).from_)


def run_fit(sizes: JobSizes) -> RunFit:
    """How the runs freed while serving did against what they booked: not the
    runs read from the history at the server's start."""
    return sizes.fit.copy()


def curve_checks(sizes: JobSizes) -> CurveChecks:
    """The checks of the runs freed while serving against their classes'
    profiles; all zero when profiles are not kept."""
    if sizes.profiles:
        return sizes.profiles.value().checks.copy()
    return CurveChecks()


def log_sized(sizes: JobSizes, job: JobRecord, host: HostId, now: FarmTime):
    """Logs the placement of `job` on `host` at `now` with what sized it
    (`SizedFrom`), when the history sized it: the record of which history books
    the farm's jobs."""
    var from_ = sized_from(sizes, job, day_of(now))
    if not from_:
        return
    var fields = List[LogField]()
    fields.append(LogField("job", String(job.id.as_str())))
    fields.append(LogField("host", String(host.as_str())))
    fields.append(LogField("class", class_name(job)))
    fields.append(LogField("sized_from", quoted(from_.value().as_str())))
    sizes.log.say(
        LogLevel.Info,
        "js_placer::sizes",
        "a job the history sized was placed",
        fields,
    )
