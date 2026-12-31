# =============================================================================
# sizes_profile_on.mojo: what the history says of the profiles its classes
# learned, and the entry points that teach them a run: the memory curve of a
# class, the counts of the classes that pass each check, the basis of a
# prediction's CPU and memory, and the scoring of a run (`profile_run`) or of a
# kill (`profile_kill`).
#
# The port of `crates/js-sched-placer/src/sizes_profile.rs`: the
# `impl JobSizes` block (lines 605-790, `drop_profiles_ended_by` included) and
# `class_changed` (lines 794-802).
#
# Differences from Rust:
# - The methods of `impl JobSizes` are free functions that take the history as
#   their first argument (`sizes` for `&self`, `mut sizes` for `&mut self`).
# - `class_changed` is here and not beside `Profiles`: it takes a `Stored`,
#   whose module imports `Profiles`.
# - A class is read from the profiles as a copy (`Classes.get`).
# - `drop_profiles_ended_by`, which Rust compiles for tests alone, is always
#   compiled, and raises where Rust panics.
# - `log_checks_start` takes the time the teaching took as nanoseconds, and
#   logs it in whole seconds.
# - Every line is logged to `sizes.log` under the target
#   `js_placer::sizes_profile`.
# =============================================================================

from js_jobs import JobRecord
from js_sizing import (
    Checks,
    JobCurve,
    Key,
    MEMORY_SLOTS,
    MemoryCurve,
    Run,
    in_curve_slots,
)
from js_types import CpuBasis, MemoryBasis, Slots
from js_types import CurveChecks as BasisChecks
from js_types.sched import FarmTime

from js_placer.curves import ClassChecks, MemoryClassChecks
from js_placer.log import LogField, LogLevel
from js_placer.sizes import JobSizes
from js_placer.sizes_base import key_of
from js_placer.sizes_kill import Kill
from js_placer.sizes_kind_on import teaches_kinds
from js_placer.sizes_profile import TARGET, Profiles, also_of
from js_placer.sizes_profile_ahead import prediction_slots
from js_placer.sizes_stored import Stored


def memory_curve_of(
    sizes: JobSizes, key: Key, flat_bytes: UInt64, now: FarmTime
) -> Optional[MemoryCurve]:
    """The memory curve `key`'s class would hold for a job whose flat memory
    booking is `flat_bytes`, at `now` (`MemoryCurve.of`): Some while profiles are
    kept (under `Curves.Shadow` and `Curves.On`) for a class whose memory profile
    has scored enough runs and none of whose last scored runs held more than it
    was charged (check 3: a run its host's memory ended above its booking keeps
    its class flat for the next 16). Nothing charges a host by it: it is the
    basis of a prediction's memory (`memory_basis`). `key` is the job's own
    class, never its kind or its client's."""
    if not sizes.profiles:
        return Optional[MemoryCurve]()
    var found = sizes.profiles.value().classes.get(key)
    if not found:
        return Optional[MemoryCurve]()
    ref class_ = found.value()
    if not class_.held_out.pass_all():
        return Optional[MemoryCurve]()
    return MemoryCurve.of(class_.memory, class_.memory_spans, flat_bytes, now.as_millis())


def memory_charge_of(
    sizes: JobSizes, key: Key, flat_bytes: UInt64, now: FarmTime
) -> Optional[MemoryCurve]:
    """The memory curve `key`'s class holds, from the class's first kept memory
    run (`MemoryCurve.from_first_run`), for a job whose flat memory booking is
    `flat_bytes`, at `now`: the rows the tests read the memory checks and the
    sum against. None: profiles not kept, no profile, or no memory run kept."""
    if not sizes.profiles:
        return Optional[MemoryCurve]()
    var found = sizes.profiles.value().classes.get(key)
    if not found:
        return Optional[MemoryCurve]()
    ref class_ = found.value()
    return MemoryCurve.from_first_run(class_.memory, class_.memory_spans, flat_bytes, now.as_millis())


def _one(passed: Bool) -> UInt64:
    """1 for a check that passed, 0 for one that did not."""
    if passed:
        return 1
    return 0


def memory_curve_counts(sizes: JobSizes) -> Tuple[UInt64, UInt64, MemoryClassChecks]:
    """How many classes with a profile have kept a memory run (charged by their
    rows on the hosts whose memory the walk judges under `Curves.On`) and how
    many have not (charged flat), and how many pass each of the six memory
    checks (`MemoryClassChecks`); all 0 when profiles are not kept. A kind's,
    target class's or target kind class's profile counts as its own class."""
    var checks = MemoryClassChecks()
    var learned = 0
    var total = 0
    if sizes.profiles:
        var classes = sizes.profiles.value().classes.values()
        total = len(classes)
        for i in range(len(classes)):
            ref class_ = classes[i]
            if class_.memory.runs() > 0:
                learned += 1
            var passes = class_.memory_checks()
            checks.scored += _one(passes.scored)
            checks.shaped += _one(passes.shaped)
            checks.held_out += _one(passes.held_out)
            checks.exact_peak += _one(passes.exact_peak)
            checks.series_whole += _one(passes.series_whole)
            checks.spread += _one(passes.spread)
            checks.all += _one(passes.pass_all() and class_.held_out.pass_all())
    return (UInt64(learned), UInt64(total - learned), checks)


def cpu_basis(sizes: JobSizes, key: Key, curve: Optional[JobCurve]) -> CpuBasis:
    """What `key`'s class predicts of a job's CPU, for a job that left its CPU at
    0, given `curve`, the job's term at age 0 (`ahead_of`) when its class, its
    target class, its target kind class or (under `--placement-kind-curves on`)
    its kind has a curve:
    that curve in the slots of a prediction (`prediction_slots`) when there is
    one; else `CpuBasis.NoProfile` while no profiles are kept or the hosts'
    bounds are not known, or for a class with no profile; else (a class whose
    profile has kept no CPU run) `CpuBasis.Gated` with its four checks, as they
    measure it."""
    if curve:
        var slots = prediction_slots(curve.value())
        if slots:
            return CpuBasis.Curve(slots.take())
    if not sizes.profiles or not sizes.bounds:
        return CpuBasis.NoProfile()
    var found = sizes.profiles.value().classes.get(key)
    if not found:
        return CpuBasis.NoProfile()
    ref class_ = found.value()
    var checks = Checks.of(class_.cpu, class_.series)
    return CpuBasis.Gated(
        BasisChecks(checks.scored, checks.shaped, checks.calibrated, checks.usable)
    )


def memory_basis(sizes: JobSizes, key: Key, flat_bytes: UInt64, now: FarmTime) -> MemoryBasis:
    """What `key`'s class predicts of a job's memory, for a job that left its
    memory at 0 and whose flat memory booking is `flat_bytes`, at `now`:
    `MemoryBasis.NoProfile` while no profiles are kept or for a class with no
    profile; `MemoryBasis.HeldOut` while one of its last scored runs held more
    than it was charged; `MemoryBasis.Unscored` while its memory profile has no
    curve (`memory_curve_of`); else its curve in MiB per slot, rounded up: its
    booking (the 90th percentile by run of what the kept runs held at the slot,
    with the flat margin, held to the flat booking) at each slot a kept run
    reached, and its flat booking at each slot none did. It is the prediction's
    basis only: no host is charged by it."""
    if not sizes.profiles:
        return MemoryBasis.NoProfile()
    var known = sizes.profiles.value().classes.get(key)
    if not known:
        return MemoryBasis.NoProfile()
    if not known.value().held_out.pass_all():
        return MemoryBasis.HeldOut()
    var curve = memory_curve_of(sizes, key, flat_bytes, now)
    if curve:
        ref held = curve.value()
        var row = List[UInt64]()
        for slot in range(MEMORY_SLOTS):
            if held.reach(slot) == 0:
                row.append(flat_bytes)
            else:
                row.append(held.booking(slot))
        var in_slots = in_curve_slots(row)
        var mib = List[UInt64]()
        for i in range(len(in_slots)):
            mib.append((in_slots[i] + (1 << 20) - 1) >> 20)
        var slots = Slots.new(mib^)
        if slots:
            return MemoryBasis.Curve(slots.take())
    return MemoryBasis.Unscored()


def curve_counts(sizes: JobSizes) -> Tuple[UInt64, UInt64, ClassChecks]:
    """How many classes with a profile have kept a CPU run (book their curve
    under `Curves.On`) and how many have not (book flat), and how many pass each
    of the four checks (`ClassChecks`); all 0 when profiles are not kept. A
    kind's, a target class's or a target kind class's profile is counted as the
    class it is keyed as."""
    var checks = ClassChecks()
    var learned = 0
    var total = 0
    if sizes.profiles:
        var classes = sizes.profiles.value().classes.values()
        total = len(classes)
        for i in range(len(classes)):
            ref class_ = classes[i]
            if class_.cpu.runs() > 0:
                learned += 1
            var passes = Checks.of(class_.cpu, class_.series)
            checks.scored += _one(passes.scored)
            checks.shaped += _one(passes.shaped)
            checks.calibrated += _one(passes.calibrated)
            checks.usable += _one(passes.usable)
            checks.all += _one(passes.pass_all())
    return (UInt64(learned), UInt64(total - learned), checks)


def profile_kill(mut sizes: JobSizes, job: JobRecord, kill: Kill, log: Bool):
    """Scores `kill`, a run of `job` its host's memory ended, in its class's
    check 3 (and its kind's, while kinds are taught), when profiles are kept;
    logs the score when `log` is set."""
    var kinds = teaches_kinds(sizes)
    var sink = sizes.log.copy()
    if sizes.profiles:
        sizes.profiles.value().kill(job, kill, sink, log, kinds)
        class_changed(sizes.stored, sizes.profiles.value(), job, kinds)


def profile_run(mut sizes: JobSizes, job: JobRecord, run: Run, log: Bool):
    """Checks the run of `job`, `run` as the estimator takes it, against its
    class's profiles (its target class's, its target kind class's, its kind's
    while kinds are taught) and
    learns it, when profiles are kept; logs the check when `log` is set. A job
    with no result has no run. Its CPU is learned as it would have run with room
    for it, by the squeeze of the host it ran on (`sizes_profile_demand`)."""
    var kinds = teaches_kinds(sizes)
    if not sizes.profiles:
        return
    var sink = sizes.log.copy()
    var squeeze = sizes.squeezes.of(job)
    if job.result:
        sizes.profiles.value().feed(job, job.result.value(), run, sink, log, kinds, squeeze)
    class_changed(sizes.stored, sizes.profiles.value(), job, kinds)


def log_checks_start(sizes: JobSizes, ended_jobs: Int, took_ns: UInt64):
    """Logs, when profiles are kept, that the checks start: a start's teaching
    of the ended jobs has taught `ended_jobs` of them in `took_ns` nanoseconds,
    and the profiles hold the classes they made. Called once per teaching, after
    the ended jobs and before the runs the passes held, whose check lines follow
    it."""
    if not sizes.profiles:
        return
    var fields = List[LogField]()
    fields.append(LogField("classes", String(sizes.profiles.value().classes.len())))
    fields.append(LogField("ended_jobs", String(ended_jobs)))
    fields.append(LogField("took_secs", String(took_ns // 1_000_000_000)))
    sizes.log.say(
        LogLevel.Info,
        TARGET,
        "placement curves: the shadow checks start, the profiles learned from the ended jobs",
        fields,
    )


def class_changed(mut stored: Stored, profiles: Profiles, job: JobRecord, kinds: Bool):
    """Counts the profiles of `job`'s class, its target class, its target kind
    class, and its kind when `kinds` is set, changed in `stored`, when
    `profiles` hold them (a run that made no class changed none)."""
    var keys = List[Key]()
    keys.append(key_of(job))
    var alsos = also_of(job, kinds)
    for i in range(len(alsos)):
        keys.append(alsos[i].copy())
    for i in range(len(keys)):
        if profiles.classes.contains(keys[i]):
            stored.class_changed(keys[i])


def drop_profiles_ended_by(mut sizes: JobSizes, ended_ms: UInt64) raises:
    """Drops from the profiles, as their bound drops classes, every class whose
    last run ended at or before `ended_ms`, keeping the others; the summaries the
    flat sizes read keep every class. The history keeps profiles."""
    if not sizes.profiles:
        raise Error("profiles are kept")
    sizes.profiles.value().classes.bound_to_ended_after(ended_ms)
