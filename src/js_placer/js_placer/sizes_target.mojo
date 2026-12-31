# =============================================================================
# sizes_target.mojo: a job's target class (`docs/design/memory-host-charge.md`,
# section 3.4): the class its `size-class` label names when its client also
# sends a history key, which is then its class. A build farm sends each action's
# history key as its target, its kind and its output path, and its `size-class`
# label as its target and kind, so a job's target class holds the runs of every
# action of its target and kind: its sibling actions'. A new action, whose key
# has kept no run and measured no memory, is charged by that history before the
# kind's, which mixes every target. Every run is taught to it, as to the job's
# class and its fallback class.
#
# A job's target kind class (`target_kind_key_of`) is the next nearest: every
# action of its target that its kind's program ran, whatever directory it writes
# under, named by the first two words of its history key, its target and its
# program, before its output path. A build farm's coverage compile of a test
# (`cov/`) has the test's own compile (`tests/`) there, the same source files
# compiled by the same program, where its target class holds only the target's
# coverage compiles. A new action whose target class has kept no run and measured
# no memory figure is charged by it before its kind, and every run is taught to
# it too.
#
# The port of crates/js-sched-placer/src/sizes_target.rs (the whole file).
#
# Differences from Rust:
#
#   - `JobSizes::target_key_of`, `JobSizes::target_kind_key_of` and
#     `keys_of_run` are free functions.
#   - `target_kind_key_of` reads the history key's bytes for Rust's
#     `splitn(3, ' ')`: the first word ends at the first space, the second at
#     the next, and the third is the rest, so a path with a space in it is one
#     word. It hashes the same bytes Rust formats (`target-kind`, NUL, then the
#     key up to its second space), so a stored row of the class has the key
#     Rust gives it.
#   - The keys of a run are listed in the order Rust lists them: the client's
#     (unless the run is a kill at its own limit), the fallback class's, the
#     target class's, the target kind class's and the job's own.
# =============================================================================

from js_jobs import JobRecord
from js_sizing import Key, Outcome, Run
from js_types import SIZE_CLASS_LABEL

from .sizes_base import (
    _bytes_of,
    _hash_of,
    client_key_of,
    fallback_key_of,
    key_of,
    key_under,
    label_hash,
)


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


def target_kind_key_of(job: JobRecord) -> Optional[Key]:
    """The key of `job`'s target kind class: the class of the first two words
    of its history key (its target and its program) when a third follows them
    (its output path), under its client and platform; None when it sends no
    history key or one of fewer words, or when one of the three is empty. Its
    hash is of `target-kind`, NUL and those two words, so no history key or
    label names it."""
    if not job.spec.history_key:
        return Optional[Key]()
    var text = job.spec.history_key.value().as_str()
    var bytes = text.as_bytes()
    var first = -1
    var second = -1
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord(" ")):
            if first < 0:
                first = i
            else:
                second = i
                break
    if first <= 0 or second <= first + 1 or second + 1 >= len(bytes):
        return Optional[Key]()
    var data = List[UInt8]()
    _bytes_of("target-kind", data)
    data.append(0)
    for i in range(second):
        data.append(bytes[i])
    return Optional[Key](key_under(job, _hash_of(data)))


def keys_of_run(job: JobRecord, run: Run) -> List[Key]:
    """The keys `run` of `job` is taught to: its client's whole history unless
    the run is a kill at its own limit (a kill raises the floor of its class, its
    target class, its target kind class and its fallback, never of every class
    of the client), its fallback class, its target class, its target kind class
    and its own class."""
    var keys = List[Key]()
    if run.outcome != Outcome.OwnLimitKill:
        keys.append(client_key_of(job))
    var fallback = fallback_key_of(job)
    if fallback:
        keys.append(fallback.take())
    var target = target_key_of(job)
    if target:
        keys.append(target.take())
    var target_kind = target_kind_key_of(job)
    if target_kind:
        keys.append(target_kind.take())
    keys.append(key_of(job))
    return keys^
