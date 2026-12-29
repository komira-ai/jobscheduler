# =============================================================================
# sizes_target.mojo: a job's target class (`docs/design/memory-host-charge.md`,
# section 3.4): the class its `size-class` label names when its client also
# sends a history key, which is then its class. A build farm sends each action's
# history key as its target, its kind and its output path, and its `size-class`
# label as its target and kind, so a job's target class holds the runs of every
# action of its target and kind: its sibling actions'. Every run is taught to it,
# as to the job's class and its fallback class.
#
# The port of crates/js-sched-placer/src/sizes_target.rs (the whole file).
#
# Differences from Rust:
#
#   - `JobSizes::target_key_of` and `keys_of_run` are free functions.
#   - The keys of a run are listed in the order Rust lists them: the client's
#     (unless the run is a kill at its own limit), the fallback class's, the
#     target class's and the job's own.
# =============================================================================

from js_jobs import JobRecord
from js_sizing import Key, Outcome, Run
from js_types import SIZE_CLASS_LABEL

from .sizes_base import client_key_of, fallback_key_of, key_of, key_under, label_hash


def target_key_of(job: JobRecord) -> Optional[Key]:
    """The key of `job`'s target class: the class its `size-class` label names
    when it also has a history key, under its client and platform; None when it
    has no history key or no label, or when that class is its own or its
    fallback class."""
    if not job.spec.history_key:
        return Optional[Key]()
    var named = job.spec.labels.get(String(SIZE_CLASS_LABEL))
    if not named:
        return Optional[Key]()
    var key = key_under(job, label_hash(named.value()))
    if key == key_of(job):
        return Optional[Key]()
    var fallback = fallback_key_of(job)
    if fallback and key == fallback.value():
        return Optional[Key]()
    return Optional[Key](key^)


def keys_of_run(job: JobRecord, run: Run) -> List[Key]:
    """The keys `run` of `job` is taught to: its client's whole history unless
    the run is a kill at its own limit, its fallback class, its target class and
    its own class."""
    var keys = List[Key]()
    if run.outcome != Outcome.OwnLimitKill:
        keys.append(client_key_of(job))
    var fallback = fallback_key_of(job)
    if fallback:
        keys.append(fallback.take())
    var target = target_key_of(job)
    if target:
        keys.append(target.take())
    keys.append(key_of(job))
    return keys^
