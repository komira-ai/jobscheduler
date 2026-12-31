# =============================================================================
# sizes_profile.mojo: the profiles a class learns in shadow and on
# (`docs/design/cpu-over-time.md`, step 2): for each class, a CPU profile and a
# memory profile of the series its successful runs recorded, the learner that
# checks and learns each run, and the check line it logs.
#
# The port of `crates/js-sched-placer/src/sizes_profile.rs`: `Profiles` and its
# methods (lines 280-600) and `also_of`. `Curves` and `ClassProfile` are
# `sizes_class.mojo`; the bound on the bytes the classes hold is
# `sizes_profile_bound.mojo` (the budget, the classes in use and the release);
# the functions of `impl JobSizes` (`profile_run`,
# `profile_kill`, `memory_curve_of` and the rest) and `class_changed`, which
# takes a `Stored`, are `sizes_profile_on.mojo`.
#
# Each run the history observes is checked against its class's profiles as they
# stand, then learned; while the kind mode is not off it is checked and learned
# by its kind's profiles too, whose checks are counted and logged nowhere. A run
# freed while serving logs one line with what the profiles predicted and what
# the run did, and, last, where in the run its memory series peaked
# (`memory_peak_offset_ms`, left out when the run recorded none). Every line is
# logged under the target `js_placer::sizes_profile`.
#
# Differences from Rust:
# - `Profiles.learn`, which takes a closure, is the pair `learn_take` and
#   `learn_put`: the caller takes the class (made when it has none), changes it
#   and puts it back, so its bytes are counted again and the classes over the
#   bound go.
# - `Profiles.check_class` has no `self`: it is the free function `check_class`.
#   `check` and `kill` do not take the pair `(log, kinds)` of Rust but the log
#   (`PlaceLog`), whether to say the line (`log_on`) and `kinds` as arguments.
# - The closure `score` of `kill` is the free function `_score`.
# - `also_of` answers a list of the keys, the kind's first.
# - The class a run taught is read back through `Classes.get`, a copy.
# - A line's `Option` fields (`cpu_runs` and the like) are left out of the line
#   when absent, as `tracing` leaves them out; a `&str` field (`cpu`, `memory`)
#   is written quoted, as `tracing` writes a `Debug` value.
# =============================================================================

from js_jobs import JobRecord, JobResult
from js_types import JobId, MemorySeries
from js_sizing import (
    CPU_PRESSURE_MAX_PERMILLE,
    Key,
    Outcome,
    Run,
    StoredMemoryChecks,
    StoredTailSpans,
)

from js_placer.log import LogField, LogLevel, PlaceLog, quoted
from js_placer.sizes_base import (
    class_name,
    day_of_millis,
    fallback_key_of,
    key_of,
    micros,
    millis,
)
from js_placer.sizes_class import ClassProfile, Measured
from js_placer.sizes_kill import Kill
from js_placer.sizes_profile_bound import Classes, ProfileBudget
from js_placer.sizes_profile_demand import Squeeze
from js_placer.sizes_profile_part import Part, Shown, part, series_of, usable
from js_placer.sizes_profile_read import Read
from js_placer.sizes_target import target_key_of, target_kind_key_of
from js_placer.telemetry import CurveChecks, ProfileMemory

# The target of every line this module logs.
comptime TARGET: String = "js_placer::sizes_profile"


struct Profiles(Copyable, Movable):
    """The profiles of every class, holding at most their budget's bytes in all
    (`ProfileBudget`)."""

    var classes: Classes
    """Each class's profiles, by key."""
    var checks: CurveChecks
    """How the checks of the runs freed while serving came out."""

    def __init__(out self):
        """No class, no check."""
        self.classes = Classes()
        self.checks = CurveChecks()

    def len(self) -> Int:
        """How many classes have profiles."""
        return self.classes.len()

    def get(self, key: Key) -> Optional[ClassProfile]:
        """The profiles of the class `key`, if it has them (a copy)."""
        return self.classes.get(key)

    def bound_under_held(mut self):
        """Bounds the classes at one byte under what they hold, so that the next
        class put drops the one whose last run ended earliest."""
        var held = self.classes.byte_count()
        self.classes.set_bound(held - 1)

    def keys(self) -> List[Key]:
        """Every class that has profiles, in key order."""
        return self.classes.keys()

    def carry_from(mut self, replaced: Profiles):
        """Takes the place of `replaced`: held to its budget, saying what it
        says to its log, counting on its counters."""
        self.classes.carry_from(replaced.classes)

    def set_budget(mut self, budget: ProfileBudget):
        """Bounds the profiles by `budget`, evicting at once while they hold
        more than it."""
        self.classes.set_budget(budget)

    def release(mut self, now_ms: UInt64) -> Int:
        """The background release of the profiles at `now_ms`
        (`sizes_profile_bound`); how many classes went."""
        return self.classes.release(now_ms)

    def is_named(self, job: JobId) -> Bool:
        """Whether `job` names its classes already (`Classes.name`)."""
        return self.classes.is_named(job)

    def name(mut self, job: JobId, var keys: List[Key]):
        """Names the classes `keys` as in use by `job` (`Classes.name`)."""
        self.classes.name(job, keys^)

    def retain_named(mut self, keep: List[JobId]):
        """Lets go the jobs `keep` does not say are queued, placed or running
        (`Classes.retain_named`)."""
        self.classes.retain_named(keep)

    def memory(self) -> ProfileMemory:
        """What the profiles hold against their budget."""
        return self.classes.memory()

    def take_memory(mut self, key: Key, checks: StoredMemoryChecks) -> Bool:
        """Gives the class `key` the memory checks a server kept for it as
        `checks`, counting its bytes again; False when the profiles hold no such
        class."""
        var taken = self.classes.take(key)
        if not taken:
            return False
        var class_ = taken.take()
        class_.take_memory(checks)
        self.classes.put(key, class_^)
        return True

    def take_spans(mut self, key: Key, spans: StoredTailSpans) -> Bool:
        """Gives the class `key` the spans a server kept for it as `spans`,
        counting its bytes again; False when the profiles hold no such class."""
        var taken = self.classes.take(key)
        if not taken:
            return False
        var class_ = taken.take()
        class_.take_spans(spans)
        self.classes.put(key, class_^)
        return True

    def insert(mut self, key: Key, var class_: ClassProfile):
        """Holds `class_` as the profiles of the class `key`, in place of any it
        had, then drops the classes whose last run ended earliest while the
        profiles hold more than their bound, as after a class's run."""
        _ = self.classes.take(key)
        self.classes.put(key, class_^)

    def learn_take(mut self, key: Key, ended_ms: UInt64) -> ClassProfile:
        """Takes the class `key` (made when it has none) to teach it a run that
        ended at `ended_ms`: its last run ends at `ended_ms` unless it ended
        later. The caller changes the class and gives it back with `learn_put`,
        which counts its bytes again and, when the profiles now hold more than
        their bound, drops the classes whose last run ended earliest (the module
        header): this one too, when its own last run ended before every
        other's."""
        var taken = self.classes.take(key)
        var class_ = ClassProfile.new()
        if taken:
            class_ = taken.take()
        if ended_ms > class_.last_ended_ms:
            class_.last_ended_ms = ended_ms
        return class_^

    def learn_put(mut self, key: Key, var class_: ClassProfile):
        """Holds the class `learn_take` took, as the caller changed it."""
        self.classes.put(key, class_^)

    def check(
        mut self,
        job: JobRecord,
        result: JobResult,
        run: Run,
        kinds: Bool,
        squeeze: Optional[Squeeze],
    ) -> Tuple[Part, Part]:
        """Checks and learns both dimensions of the successful run of `job` that
        `result` records, in its class, target class, target kind class and (with
        `kinds`) kind (`also_of`); answers its class's."""
        var ended_ms = millis(result.timing.ended_at.ns)
        var key = key_of(job)
        var class_ = self.learn_take(key, ended_ms)
        var parts = check_class(class_, result, run, ended_ms, squeeze)
        self.learn_put(key, class_^)
        var alsos = also_of(job, kinds)
        for i in range(len(alsos)):
            var other = self.learn_take(alsos[i], ended_ms)
            _ = check_class(other, result, run, ended_ms, squeeze)
            self.learn_put(alsos[i], other^)
        return parts^

    def kill(
        mut self,
        job: JobRecord,
        kill: Kill,
        log: PlaceLog,
        log_on: Bool,
        kinds: Bool,
    ):
        """Scores `kill`, a run of `job` its host's memory ended, in its class's
        check 3 (and its target class's, its target kind class's, and its kind's
        when `kinds` is set): a
        miss when it held more up to the kill than it was charged, its booking
        (`Kill.held`). A kill with neither a series nor an exact peak is not
        scored. Logs its class's score to `log` when `log_on` is set."""
        var held_value = kill.held()
        if not held_value:
            return
        var held = held_value.value()
        var charge = kill.run.booked_memory_bytes
        var missed = held > charge
        # What it held up to the kill is in `held`: its exact peak is scored
        # there too.
        var key = key_of(job)
        var class_ = self.learn_take(key, kill.ended_ms)
        var misses = _score(class_, missed)
        self.learn_put(key, class_^)
        var alsos = also_of(job, kinds)
        for i in range(len(alsos)):
            var other = self.learn_take(alsos[i], kill.ended_ms)
            _ = _score(other, missed)
            self.learn_put(alsos[i], other^)
        if log_on:
            var fields = List[LogField]()
            fields.append(LogField("job", String(job.id)))
            fields.append(LogField("class", class_name(job)))
            fields.append(LogField("held_bytes", String(held)))
            fields.append(LogField("charge_bytes", String(charge)))
            fields.append(LogField("missed", _bool(missed)))
            fields.append(LogField("misses", String(misses)))
            log.say(
                LogLevel.Info,
                TARGET,
                "a run its host's memory ended was scored against what its class charged it",
                fields,
            )

    def feed(
        mut self,
        job: JobRecord,
        result: JobResult,
        run: Run,
        log: PlaceLog,
        log_on: Bool,
        kinds: Bool,
        squeeze: Optional[Squeeze],
    ):
        """Checks and learns the run of `job` that `result` records, `run` as
        the estimator takes it, in its class, its target class, its target kind
        class and, when `kinds` is set, its kind; logs its class's check to
        `log` when `log_on` is set."""
        if run.outcome == Outcome.NodePressureKill:
            var ended_ms = millis(result.timing.ended_at.ns)
            var exact_peak = Optional[UInt64]()
            if result.usage:
                exact_peak = Optional[UInt64](result.usage.value().peak_memory_bytes)
            var kill = Kill(
                run=run.copy(),
                day=day_of_millis(ended_ms),
                ended_ms=ended_ms,
                series=result.memory_series.copy(),
                exact_peak=exact_peak,
            )
            self.kill(job, kill, log, log_on, kinds)
        var cpu = Part.skipped("not-a-success")
        var memory = Part.skipped("not-a-success")
        if run.outcome == Outcome.Success:
            var parts = self.check(job, result, run, kinds, squeeze)
            cpu = parts[0].copy()
            memory = parts[1].copy()
        else:
            # A run that is no success starts no class; one of a class that
            # exists is a run with no usable series. It leaves the end of the
            # class's last run as it was. A run its host's memory ended does not
            # count in the memory check of whole series (it is scored in check 3
            # above).
            var counts = run.outcome != Outcome.NodePressureKill
            var keys = List[Key]()
            keys.append(key_of(job))
            var alsos = also_of(job, kinds)
            for i in range(len(alsos)):
                keys.append(alsos[i].copy())
            for i in range(len(keys)):
                var taken = self.classes.take(keys[i])
                if taken:
                    var class_ = taken.take()
                    class_.series.push(False)
                    if counts:
                        class_.memory_series.push(False)
                    self.classes.put(keys[i], class_^)
        if log_on:
            self._log_check(job, result, log, cpu, memory)

    def _log_check(
        mut self,
        job: JobRecord,
        result: JobResult,
        log: PlaceLog,
        cpu_part: Part,
        memory_part: Part,
    ):
        """Counts the check of the run `job` ended with, which `result` records,
        and logs it: what its class predicted and what the run did."""
        var after = Optional[Measured]()
        var own = self.classes.get(key_of(job))
        if own:
            after = Optional[Measured](Measured.of(own.value()))
        self.checks.cpu.count(cpu_part.status, _overran(cpu_part))
        self.checks.memory.count(memory_part.status, _overran(memory_part))
        var cpu = Shown.of(cpu_part, True)
        var memory = Shown.of(memory_part, False)
        var fields = List[LogField]()
        fields.append(LogField("job", String(job.id)))
        fields.append(LogField("class", class_name(job)))
        fields.append(LogField("cpu", quoted(cpu.status)))
        if cpu.runs:
            fields.append(LogField("cpu_runs", String(cpu.runs.value())))
        if cpu.shaped:
            fields.append(LogField("cpu_shaped", _bool(cpu.shaped.value())))
        _number(fields, "cpu_mean_millicores", cpu.mean)
        _number(fields, "cpu_level_millicores", cpu.level)
        _number(fields, "cpu_peak_millicores", cpu.peak)
        _number(fields, "cpu_predicted_peak_millicores", cpu.predicted_peak)
        _number(fields, "cpu_curve_error", cpu.curve_error)
        _number(fields, "cpu_flat_error", cpu.flat_error)
        _number(fields, "cpu_fit_permille", cpu.fit_permille)
        if after:
            fields.append(LogField("cpu_overruns", String(after.value().overruns)))
            fields.append(LogField("cpu_usable_series", String(after.value().usable)))
        fields.append(LogField("memory", quoted(memory.status)))
        if memory.runs:
            fields.append(LogField("memory_runs", String(memory.runs.value())))
        if memory.shaped:
            fields.append(LogField("memory_shaped", _bool(memory.shaped.value())))
        _number(fields, "memory_mean_mib", memory.mean)
        _number(fields, "memory_level_mib", memory.level)
        _number(fields, "memory_peak_mib", memory.peak)
        _number(fields, "memory_predicted_peak_mib", memory.predicted_peak)
        _number(fields, "memory_curve_error", memory.curve_error)
        _number(fields, "memory_flat_error", memory.flat_error)
        _number(fields, "memory_fit_permille", memory.fit_permille)
        _number(fields, "cpu_recorded_mean_millicores", cpu.recorded_mean)
        _number(fields, "cpu_squeeze_permille", cpu.squeeze_permille)
        _number(
            fields, "memory_peak_offset_ms", _peak_offset_ms(result.memory_series)
        )
        log.say(
            LogLevel.Info,
            TARGET,
            "a run was checked against its class's profile",
            fields,
        )


def _peak_offset_ms(series: Optional[MemorySeries]) -> Optional[UInt64]:
    """Where `series` reached its most memory: the offset from the run's start,
    in milliseconds, of the first of its points that holds its largest figure;
    None for no series or a series with no point."""
    if not series:
        return Optional[UInt64]()
    ref held = series.value()
    if len(held.points) == 0:
        return Optional[UInt64]()
    var first_most = 0
    for i in range(1, len(held.points)):
        if held.points[i] > held.points[first_most]:
            first_most = i
    return Optional[UInt64](_offset_ms(first_most, held.granularity_secs))


def _offset_ms(at: Int, granularity_secs: UInt32) -> UInt64:
    """The offset of point `at` of a series of `granularity_secs` seconds a
    point, in milliseconds, saturated at `UInt64.MAX` as the Rust placer's
    `saturating_mul` is."""
    var step_ms = UInt64(granularity_secs) * 1000
    var index = UInt64(at)
    if step_ms != 0 and index > UInt64.MAX // step_ms:
        return UInt64.MAX
    return index * step_ms


def _read_of_cpu(result: JobResult) -> Read:
    """The CPU series `result` records, as the learner reads it: its points in
    sixteenths of a core, which `result` must hold."""
    ref series = result.cpu_series.value()
    var points = List[UInt32]()
    for i in range(len(series.points)):
        points.append(UInt32(series.points[i]))
    return Read(series.granularity_secs, points^, series.run_usec, series.partial)


def _read_of_memory(result: JobResult) -> Read:
    """The memory series `result` records, as the learner reads it, which
    `result` must hold."""
    ref series = result.memory_series.value()
    return Read(series.granularity_secs, series.points.copy(), series.run_usec, series.partial)


def _overran(part: Part) -> Bool:
    """Whether the check of `part` found the run overran its predicted peak."""
    if not part.checked:
        return False
    var overran = part.checked.value().overran
    return Bool(overran) and overran.value()


def _bool(value: Bool) -> String:
    """`value` as `tracing` writes a bool."""
    if value:
        return "true"
    return "false"


def _number(mut fields: List[LogField], name: String, value: Optional[UInt64]):
    """Adds the field `name` of `value` when there is one."""
    if value:
        fields.append(LogField(name, String(value.value())))


def _score(mut class_: ClassProfile, missed: Bool) -> Int:
    """Scores a run its host's memory ended in `class_`'s check 3: it missed
    when it held more than it was charged. Answers the misses the class's
    window now holds."""
    class_.held_out.push(missed)
    class_.scored.push(not missed, True)
    return class_.held_out.misses()


def check_class(
    mut class_: ClassProfile,
    result: JobResult,
    run: Run,
    ended_ms: UInt64,
    squeeze: Optional[Squeeze],
) -> Tuple[Part, Part]:
    """Checks and learns both dimensions of `class_` from the successful run
    `result` records, which ended at `ended_ms`: its CPU as it would have run
    with room for it when `squeeze` says its host squeezed it, its memory as
    recorded."""
    # A run slowed by contention or held at a ceiling may only raise its class.
    var quiet = False
    if run.node_cpu_pressure_permille:
        quiet = run.node_cpu_pressure_permille.value() < CPU_PRESSURE_MAX_PERMILLE
    var clean = quiet and not run.cpu_held
    var cpu = Optional[Read]()
    if result.cpu_series:
        cpu = Optional[Read](_read_of_cpu(result))
    var memory = Optional[Read]()
    if result.memory_series:
        memory = Optional[Read](_read_of_memory(result))
    var usage_usec = Optional[UInt64]()
    if result.usage:
        usage_usec = Optional[UInt64](micros(result.usage.value().cpu_time_ns))
    class_.hold_out(memory, run, ended_ms)
    var cpu_part = part(
        class_.cpu,
        class_.cpu_curves,
        cpu,
        ended_ms,
        clean,
        usage_usec,
        True,
        squeeze,
    ).recorded(cpu, squeeze)
    var learned = part(
        class_.memory,
        class_.memory_curves,
        memory,
        ended_ms,
        True,
        Optional[UInt64](),
        False,
        Optional[Squeeze](),
    )
    # The spans learn the run the memory profile learned, so they keep the same
    # runs.
    if memory and learned.status == "learned":
        class_.memory_spans.learn(series_of(memory.value()), ended_ms)
    class_.series.push(usable(cpu_part.status))
    class_.memory_series.push(usable(learned.status))
    # A run its class booked flat that ran to its end passes check 3: memory is
    # booked flat.
    if learned.checked:
        class_.held_out.push(False)
    return (cpu_part^, learned^)


def also_of(job: JobRecord, kinds: Bool) -> List[Key]:
    """The keys of the other classes a run of `job` teaches: its kind when
    `kinds` is set (the class its `size-fallback` label names,
    `fallback_key_of`), its target class (`target_key_of`) and its target kind
    class (`target_kind_key_of`), whose memory runs charge a job of a class that
    has kept none."""
    var out = List[Key]()
    if kinds:
        var kind = fallback_key_of(job)
        if kind:
            out.append(kind.take())
    var target = target_key_of(job)
    if target:
        out.append(target.take())
    var target_kind = target_kind_key_of(job)
    if target_kind:
        out.append(target_kind.take())
    return out^
