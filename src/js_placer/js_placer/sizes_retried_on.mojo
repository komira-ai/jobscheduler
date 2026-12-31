# =============================================================================
# sizes_retried_on.mojo: the floor a job the job service ran again after a kill
# at its own memory limit books above what its class's history says.
#
# The port of the `impl JobSizes` of crates/js-sched-placer/src/sizes_retried.rs
# (`floored`).
#
# Differences from Rust:
#
#   - `floored` is a free function taking the `JobSizes`.
#   - The pair `(cpu, memory)` it returns is a `Tuple[UInt64, UInt64]`.
# =============================================================================

from js_jobs import JobRecord
from js_sizing import Bounds, Day

from .sizes import JobSizes
from .sizes_mean_on import size_of


def floored(sizes: JobSizes, job: JobRecord, day: Day, bounds: Bounds) -> Tuple[UInt64, UInt64]:
    """The CPU and memory `job` books on `day` under `bounds`: the history's
    (`size_of`), the memory at least what the kill of an earlier attempt asked
    for (`JobRecord.retry_memory_bytes`), held at the most bookable memory a host
    has."""
    var sized = size_of(sizes, job, day, bounds)
    var memory = sized.memory
    if job.retry_memory_bytes:
        var floor = job.retry_memory_bytes.value()
        if floor > bounds.host_memory:
            floor = bounds.host_memory
        if floor > memory:
            memory = floor
    return (sized.cpu, memory)
