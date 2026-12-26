# =============================================================================
# queue_key.mojo: how a job's class and age order the queue.
#
# The port of the `impl JobRecord` (`queue_key`, `rank_at`) and of
# `queue_order_at` of crates/js-jobs/src/class.rs. The type and the constants
# are in class_.mojo.
#
# Below `MAX_AGE_NS` the order is the same at every time, and is
# `queue_order`'s (store/queue.mojo); the placer orders a queue holding a job
# older than that at each pass (`queue_order_at`).
#
# Differences from the Rust code:
#   - The two methods of `JobRecord` are free functions over a `JobRecord`
#     (`queue_key(job)`, `rank_at(job, now)`): the record's module imports
#     class_.mojo, so these cannot be in it.
#   - `rank_at` returns nanoseconds (`UInt64`), not a `Duration`.
#   - `queue_order_at` returns -1, 0 or 1 for `Less`, `Equal` and `Greater`.
# =============================================================================

from js_state import StoreTime

from ._time import sat_add, sat_mul, sat_sub
from .class_ import CLASS_STEP_NS, MAX_AGE_NS, MAX_RANK
from .record_rows import JobRecord


def queue_key(job: JobRecord) -> StoreTime:
    """What the queue orders jobs of one priority by, the lower first: the job's
    submit, by the store's clock, plus `CLASS_STEP_NS` for each rank the job's
    class is below the highest (`MergeQueue`'s). Two jobs compare as their
    priorities in Slurm's multifactor model do at any one time, with the age
    factor never capped. The steps are added to the submit, never taken off it,
    so no key is below its submit; and no rank is above `MAX_RANK`, so the
    count of steps does not underflow."""
    var rank = job.class_.rank()
    var below = UInt32(0)
    if rank < MAX_RANK:
        below = MAX_RANK - rank
    var behind = sat_mul(CLASS_STEP_NS, UInt64(below))
    return StoreTime(sat_add(job.submitted_at.ns, behind))


def rank_at(job: JobRecord, now: StoreTime) -> UInt64:
    """The job's priority at `now` in Slurm's multifactor form, as a span of
    nanoseconds: `CLASS_STEP_NS` for each class above `Default`, plus the age
    since its submit up to `MAX_AGE_NS`. The higher goes first
    (`queue_order_at`)."""
    var class_part = sat_mul(CLASS_STEP_NS, UInt64(job.class_.rank()))
    var age = sat_sub(now.ns, job.submitted_at.ns)
    if age > MAX_AGE_NS:
        age = MAX_AGE_NS
    return sat_add(class_part, age)


def queue_order_at(a: JobRecord, b: JobRecord, now: StoreTime) -> Int:
    """The queue order of two jobs at `now`: -1 when `a` goes first, 1 when `b`
    does, 0 for the same job. The higher priority first; then, of one
    priority, the higher `rank_at` (class and age, the age capped at
    `MAX_AGE_NS`); then the earlier submit; then the lower job id. While
    neither job is older than `MAX_AGE_NS` it is `queue_order`."""
    if a.priority != b.priority:
        if b.priority < a.priority:
            return -1
        return 1
    var rank_a = rank_at(a, now)
    var rank_b = rank_at(b, now)
    if rank_a != rank_b:
        if rank_b < rank_a:
            return -1
        return 1
    if a.submitted_at != b.submitted_at:
        if a.submitted_at < b.submitted_at:
            return -1
        return 1
    if a.id != b.id:
        if a.id < b.id:
            return -1
        return 1
    return 0
