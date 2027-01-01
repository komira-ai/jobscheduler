# =============================================================================
# sizes_mean.mojo: the keys a job's flat memory term is read under
# (`docs/design/memory-host-charge.md`, section 3.4): what a host's memory sum
# charges, for as long as the job runs, a job none of whose class, target class,
# target kind class and kind has a memory curve with a point at its age, or
# whose chain of those classes ends, before any curve, at a class whose runs
# measured a memory figure and whose profile keeps no run (`measured_memory`).
#
# The port of crates/js-sched-placer/src/sizes_mean.rs: `MeanKeys` and
# `JobSizes::mean_keys_of`. The functions that read a `JobSizes` are in
# sizes_mean_on.mojo.
#
# Differences from Rust:
#
#   - `mean_keys_of` is a free function.
#   - `MeanKeys.__eq__` compares the optional keys by value.
# =============================================================================

from js_jobs import JobRecord
from js_sizing import Key

from .sizes_base import client_key_of, fallback_key_of, key_of
from .sizes_target import target_key_of, target_kind_key_of


def _same_key(a: Optional[Key], b: Optional[Key]) -> Bool:
    """Whether two optional keys are both none or hold equal keys."""
    if Bool(a) != Bool(b):
        return False
    return (not Bool(a)) or a.value() == b.value()


@fieldwise_init
struct MeanKeys(Copyable, Equatable, Movable):
    """The keys a job's mean memory is read under, and the operating system it
    names."""

    var own: Key
    """The job's own class."""
    var target: Optional[Key]
    """Its target class, if it has one: the class whose rows charge it while
    its own class has kept no memory run and measured no memory figure (for
    memory)."""
    var target_kind: Optional[Key]
    """Its target kind class (`target_kind_key_of`), if it has one: the class
    whose rows charge it while neither its own class nor its target class has
    kept a memory run or measured a memory figure (for memory)."""
    var fallback: Optional[Key]
    """Its fallback class, if it names one."""
    var client: Key
    """Its client's whole history on its platform."""
    var os: String
    """The `os` its constraints name, or empty."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.own == other.own
            and _same_key(self.target, other.target)
            and _same_key(self.target_kind, other.target_kind)
            and _same_key(self.fallback, other.fallback)
            and self.client == other.client
            and self.os == other.os
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def mean_keys_of(job: JobRecord) -> MeanKeys:
    """The keys `job`'s flat memory is read under."""
    var os = String("")
    if job.spec.constraints.os:
        os = job.spec.constraints.os.value()
    return MeanKeys(
        key_of(job),
        target_key_of(job),
        target_kind_key_of(job),
        fallback_key_of(job),
        client_key_of(job),
        os^,
    )
