# =============================================================================
# sizes_budget.mojo: the budget of the class profiles as the sizes hold it
# (`sizes_profile_bound`): the server sets it at its start, each pass over the
# queued jobs runs the background release before it writes the sizes, so the
# rows of the classes it let go are deleted by that write, and `/metrics` reads
# what the profiles hold against it.
#
# The classes in use are the ones the jobs queued, placed or running name: a job
# names its own class, its target class, its target kind class and its kind, the
# classes its curves are read from (`mean_keys_of`). The walk names the jobs it
# walks, the pass names every queued job before it teaches the jobs freed and
# lets go the jobs that are neither queued nor live, and the engine names a live
# job once it reads its record. A class in use is never let go.
#
# The port of `crates/js-sched-placer/src/sizes_budget.rs` (the whole file).
#
# Differences from Rust:
# - The methods of `impl JobSizes` are free functions taking the history first.
# - `set_profile_budget` is `pub(crate)` in Rust and is a plain function here.
# - The line of a release is logged to `sizes.log` under the target
#   `js_placer::sizes_budget`.
# =============================================================================

from js_jobs import AllocationRecord, JobRecord
from js_sched.ordered import set_of
from js_sizing import Key
from js_types import JobId
from js_types.sched import FarmTime

from js_placer.log import LogField, LogLevel
from js_placer.sizes import JobSizes
from js_placer.sizes_mean import mean_keys_of
from js_placer.sizes_profile_bound import ProfileBudget
from js_placer.telemetry import ProfileMemory

# The target of the line a release logs.
comptime TARGET: String = "js_placer::sizes_budget"


def set_profile_budget(mut sizes: JobSizes, budget: ProfileBudget):
    """Bounds the class profiles by `budget` from now on, evicting at once the
    classes whose last run ended earliest while they hold more than it. Sizes
    that keep no profiles (`Curves.Off`) have nothing to bound."""
    if sizes.profiles:
        sizes.profiles.value().set_budget(budget)


def release_profiles(mut sizes: JobSizes, now: FarmTime):
    """The background release of the class profiles at `now`: once they hold more
    than nine tenths of their budget, the classes idle past its keep window go,
    the one whose last run ended earliest first, until the profiles hold four
    fifths of it. A release that let a class go logs one line with how many, and
    what the profiles hold now against their budget."""
    if not sizes.profiles:
        return
    var released = sizes.profiles.value().release(now.as_millis())
    if released > 0:
        var memory = sizes.profiles.value().memory()
        var budget = UInt64(0)
        if memory.budget_bytes:
            budget = memory.budget_bytes.value()
        var fields = List[LogField]()
        fields.append(LogField("released", String(released)))
        fields.append(LogField("held_bytes", String(memory.held_bytes)))
        fields.append(LogField("budget_bytes", String(budget)))
        sizes.log.say(
            LogLevel.Info,
            TARGET,
            "class profiles idle past the history retention released",
            fields,
        )


def classes_named_by(job: JobRecord) -> List[Key]:
    """The keys of the classes `job`'s curves are read from."""
    var keys = mean_keys_of(job)
    var named = List[Key]()
    named.append(keys.own.copy())
    if keys.target:
        named.append(keys.target.value().copy())
    if keys.target_kind:
        named.append(keys.target_kind.value().copy())
    if keys.fallback:
        named.append(keys.fallback.value().copy())
    return named^


def name_in_use(mut sizes: JobSizes, job: JobRecord):
    """Names the classes `job`'s curves are read from as in use, until the job
    is no longer queued or live (`retain_in_use`): its own class, its target
    class, its target kind class and its kind. A job named already names nothing
    more, and sizes that keep no profiles name nothing."""
    if not sizes.profiles:
        return
    if not sizes.profiles.value().is_named(job.id):
        sizes.profiles.value().name(job.id.copy(), classes_named_by(job))


def name_all_in_use(mut sizes: JobSizes, jobs: List[JobRecord]):
    """Names the classes of each of `jobs` as in use (`name_in_use`)."""
    for i in range(len(jobs)):
        name_in_use(sizes, jobs[i])


def retain_in_use(
    mut sizes: JobSizes, queued: List[JobRecord], live: List[AllocationRecord]
):
    """Names the classes of every job in `queued` as in use, and lets go the jobs
    that are neither in `queued` nor in `live`, the live allocations of the job
    table: the classes only they named are not in use any more, and go by their
    last runs when the profiles hold more than their budget."""
    name_all_in_use(sizes, queued)
    if not sizes.profiles:
        return
    var kept = List[JobId]()
    for i in range(len(queued)):
        kept.append(queued[i].id.copy())
    for i in range(len(live)):
        kept.append(live[i].job.copy())
    sizes.profiles.value().retain_named(set_of(kept))


def profile_memory(sizes: JobSizes) -> Optional[ProfileMemory]:
    """What the class profiles hold against their budget; None when the sizes
    keep none."""
    if not sizes.profiles:
        return Optional[ProfileMemory]()
    return Optional[ProfileMemory](sizes.profiles.value().memory())
