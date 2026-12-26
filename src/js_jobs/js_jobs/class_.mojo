# =============================================================================
# class_.mojo: a job's priority class: its names, its row byte and its rank.
# How class and age order the queue is in queue_key.mojo, which needs the job
# record that holds a class.
#
# The port of the type and the constants of crates/js-jobs/src/class.rs
# (docs/design/queue-place.md). The model is Slurm's multifactor priority with
# two of its factors, the QOS and the age: a job's priority at a time is its
# class's weight plus the age it has waited, the age counted up to `MAX_AGE_NS`
# (Slurm's `PriorityMaxAge`). A job of a higher class goes ahead of the jobs of
# a lower one submitted up to `CLASS_STEP_NS` per class between them before it,
# and a job of a lower class that has waited longer than that goes ahead of it,
# until both have waited `MAX_AGE_NS`. The classes are the default, the
# pull-request check and the build target (one step over the default each),
# release work (two steps) and merge-queue work (three); the target class
# orders the queue as the check does and differs from it in what a start of it
# may reach, not in its place.
#
# The class is not a field a submitter sets: the server takes it from the
# client the caller's token names, and records it on the job's row once. A job
# of a client with no class, and every job recorded before classes, is of
# `JobClass.Default`.
#
# Differences from the Rust code:
#   - The `impl JobRecord` methods `queue_key` and `rank_at` and the function
#     `queue_order_at` are in queue_key.mojo (Rust's class.rs and record.rs
#     import each other; Mojo has no import cycle).
#   - `Duration` constants are `UInt64` nanoseconds with the suffix `_ns`;
#     `CLASS_STEP` and `MAX_AGE` are the same values under the names the other
#     modules were told. The list `JOB_CLASSES` is the function `job_classes()`
#     (a `comptime` list of structs is not relied on).
#   - `JobClass` is ordered by its declaration order (`_v`), which is not its
#     row byte (`code()`), as in Rust where the derive orders by variant.
#     `Default` is `JobClass()` or `JobClass.Default`. `Hash` is not derived:
#     nothing in the package keys a map by class.
#   - `rank` is public (Rust's is private to class.rs) because queue_key.mojo
#     reads it; it is for that module.
# =============================================================================

# The age one class is worth over the class below it: a job of a class goes
# ahead of every job of the class below submitted less than this before it, and
# behind every one submitted longer before. Slurm's `PriorityWeightQOS` over
# `PriorityWeightAge`, as a time: thirty minutes.
comptime CLASS_STEP_NS: UInt64 = 30 * 60 * 1_000_000_000

# `CLASS_STEP_NS` under the name the other modules were told.
comptime CLASS_STEP: UInt64 = CLASS_STEP_NS

# The most age a job's priority counts (Slurm's `PriorityMaxAge`): a job that
# has waited longer ranks as one that has waited this long. Twice
# `CLASS_STEP_NS`, so a check that waited the whole of it still ranks ahead of
# release work submitted now.
comptime MAX_AGE_NS: UInt64 = 60 * 60 * 1_000_000_000

# `MAX_AGE_NS` under the name the other modules were told.
comptime MAX_AGE: UInt64 = MAX_AGE_NS

# The highest rank a class has, `JobClass.MergeQueue`'s: the queue key counts
# the steps a class is below it, so no class's key is taken off its submit.
comptime MAX_RANK: UInt32 = 3

# The number of classes.
comptime JOB_CLASS_COUNT: Int = 5


struct JobClass(
    Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """The priority class of a job, by its rank: the `CLASS_STEP_NS`s it is over
    the default. The values are in the order of their ranks, and `Target` ranks
    with `PrCheck`, so the order the type has puts it after it though the queue
    does not. Writes the variant name (Rust's `Debug`), such as `PrCheck`."""

    # The place in the declaration: the order of the type, not the row byte.
    var _v: UInt8

    # Work of a client with no class: the lowest.
    comptime Default = JobClass(_v=0)
    # A pull-request check: one `CLASS_STEP_NS` over `Default`.
    comptime PrCheck = JobClass(_v=1)
    # The work of one build target: the check work of the build's own graph, so
    # it ranks as `PrCheck` does. What sets it apart from a check is not its
    # place in the queue but where it may reach.
    comptime Target = JobClass(_v=2)
    # Release work: one `CLASS_STEP_NS` over `PrCheck`.
    comptime Release = JobClass(_v=3)
    # The work of a merge queue's runs: one `CLASS_STEP_NS` over `Release`, the
    # highest.
    comptime MergeQueue = JobClass(_v=4)

    def __init__(out self):
        """The default class, `Default`."""
        self._v = 0

    def __init__(out self, *, _v: UInt8):
        """The class at place `_v` of the declaration (not checked)."""
        self._v = _v

    @staticmethod
    def parse(text: String) -> Optional[JobClass]:
        """The class named `text` as a configuration names it (`default`,
        `pr-check`, `target`, `release`, `merge-queue`), nothing for any other
        text (case and spaces count)."""
        var all = job_classes()
        for i in range(len(all)):
            if all[i].as_str() == text:
                return Optional[JobClass](all[i])
        return Optional[JobClass]()

    def as_str(self) -> String:
        """The class's name, as a configuration and a metric label write it."""
        if self._v == 0:
            return String("default")
        if self._v == 1:
            return String("pr-check")
        if self._v == 2:
            return String("target")
        if self._v == 3:
            return String("release")
        return String("merge-queue")

    def rank(self) -> UInt32:
        """How many `CLASS_STEP_NS`s the class is over `Default`: one for
        `PrCheck` and for `Target`, two for `Release`, three (`MAX_RANK`) for
        `MergeQueue`. For queue_key.mojo."""
        if self._v == 0:
            return 0
        if self._v == 1 or self._v == 2:
            return 1
        if self._v == 3:
            return 2
        return MAX_RANK

    def code(self) -> UInt8:
        """The byte a job row holds for the class; `Default` is written as no
        byte. A byte is never renumbered: `Target`'s, 3, was added after
        `Release`'s, 2, and `MergeQueue`'s, 4, after it."""
        if self._v == 0:
            return 0
        if self._v == 1:
            return 1
        if self._v == 3:
            return 2
        if self._v == 2:
            return 3
        return 4

    @staticmethod
    def of_code(code: UInt8) -> Optional[JobClass]:
        """The class of the byte `code`, nothing for a byte no class has (a
        later build's)."""
        var all = job_classes()
        for i in range(len(all)):
            if all[i].code() == code:
                return Optional[JobClass](all[i])
        return Optional[JobClass]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name: `Default`, `PrCheck`, `Target`, `Release`
        or `MergeQueue`."""
        if self._v == 0:
            writer.write("Default")
        elif self._v == 1:
            writer.write("PrCheck")
        elif self._v == 2:
            writer.write("Target")
        elif self._v == 3:
            writer.write("Release")
        else:
            writer.write("MergeQueue")


def job_classes() -> List[JobClass]:
    """Every class, in the order of the declaration: by rank, `Target` with
    `PrCheck` (Rust's `JOB_CLASSES`)."""
    return [
        JobClass.Default,
        JobClass.PrCheck,
        JobClass.Target,
        JobClass.Release,
        JobClass.MergeQueue,
    ]
