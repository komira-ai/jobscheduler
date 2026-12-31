# =============================================================================
# sizes_profile_part.mojo: what one dimension of a run came to when the history
# checked and learned it (`Part`, `part`), and what the check line logs of it
# (`Shown`).
#
# The port of `crates/js-sched-placer/src/sizes_profile_part.rs`, except
# `Measured` (lines 95-111), which needs the class and is in
# `sizes_class.mojo`.
#
# Differences from Rust:
# - `Part.status` is a `String`, the same words (`learned`, `not-learned`,
#   `no-series`, `partial`, `disagrees`, `not-a-success`).
# - The function pointers of Rust (`scale: fn(u64) -> u64` in `Shown::of`,
#   `agrees: fn(RunSeries, Option<u64>) -> bool` in `part`) are a `Bool`,
#   `cpu`: CPU series are scaled by `millicores` and checked by `cpu_agrees`,
#   memory series by `mebibytes` and `memory_agrees`.
# - The pair `(&mut Profile, &mut RunCurves)` and the pairs `(ended_ms,
#   clean)` of `part` are separate arguments.
# - `RunSeries` holds its points: `series_of` copies them.
# =============================================================================

from js_sizing import Checked, Profile, RunCurves, RunSeries, series_agrees

from js_placer.sizes_profile_demand import Squeeze, permille
from js_placer.sizes_profile_read import Read


@fieldwise_init
struct Part(Copyable, Movable):
    """What one dimension (CPU or memory) of a run came to."""

    var status: String
    """`learned`, `not-learned`, `no-series`, `partial`, `disagrees` or
    `not-a-success`."""
    var checked: Optional[Checked]
    """What the check found; None when the run was not checked."""
    var recorded_mean: Optional[UInt32]
    """The mean of the series as the run recorded it, before its host's squeeze
    was taken out (`Squeeze.demand`), in the profile's unit; None when the run
    was not checked, and for memory, whose series is learned as recorded."""
    var squeeze_permille: Optional[UInt64]
    """How far over its cores the run's host was over the run, in thousandths
    (`permille`); None when the run was not checked, and for memory."""

    @staticmethod
    def skipped(status: String) -> Self:
        """A dimension that was not checked, for `status`."""
        return Self(status.copy(), Optional[Checked](), Optional[UInt32](), Optional[UInt64]())

    def recorded(self, rd: Optional[Read], squeeze: Optional[Squeeze]) -> Self:
        """`self` with the mean of `rd`, the series as the run recorded it, and
        the squeeze of its host over it, when the run was checked: what the
        check line logs beside the mean the class learned."""
        var mean = Optional[UInt32]()
        var squeezed = Optional[UInt64]()
        if rd and self.checked:
            mean = rd.value().mean()
            squeezed = Optional[UInt64](permille(squeeze, rd.value()))
        return Self(self.status.copy(), self.checked.copy(), mean, squeezed)


struct Shown(Copyable, Movable):
    """What a dimension logs: each field of its check, in the unit of the log,
    absent when the run was not checked or the profile had nothing to predict
    from."""

    var status: String
    """The part's status."""
    var runs: Optional[Int]
    """Runs the profile kept after the check."""
    var shaped: Optional[Bool]
    """Whether the profile was shaped after the check."""
    var mean: Optional[UInt64]
    """The run's mean."""
    var level: Optional[UInt64]
    """The level the profile predicted."""
    var peak: Optional[UInt64]
    """The run's peak."""
    var predicted_peak: Optional[UInt64]
    """The peak the profile predicted."""
    var curve_error: Optional[UInt64]
    """The curve's error."""
    var flat_error: Optional[UInt64]
    """The flat level's error."""
    var fit_permille: Optional[UInt64]
    """The curve's error per mille of flat's over the profile's window."""
    var recorded_mean: Optional[UInt64]
    """The mean of the series as the run recorded it."""
    var squeeze_permille: Optional[UInt64]
    """How far over its cores the run's host was."""

    def __init__(out self, part: Part, cpu: Bool):
        """`part` with each value in the unit the log gives: millicores for a
        CPU dimension (`cpu`), the profile's own unit (MiB) for memory."""
        self.status = part.status.copy()
        self.runs = Optional[Int]()
        self.shaped = Optional[Bool]()
        self.mean = Optional[UInt64]()
        self.level = Optional[UInt64]()
        self.peak = Optional[UInt64]()
        self.predicted_peak = Optional[UInt64]()
        self.curve_error = Optional[UInt64]()
        self.flat_error = Optional[UInt64]()
        self.fit_permille = Optional[UInt64]()
        self.recorded_mean = Optional[UInt64]()
        self.squeeze_permille = part.squeeze_permille.copy()
        if part.checked:
            ref checked = part.checked.value()
            self.runs = Optional[Int](checked.runs)
            self.shaped = Optional[Bool](checked.shaped)
            self.mean = Optional[UInt64](_scaled(cpu, UInt64(checked.actual_mean)))
            if checked.predicted_level:
                self.level = Optional[UInt64](_scaled(cpu, UInt64(checked.predicted_level.value())))
            self.peak = Optional[UInt64](_scaled(cpu, UInt64(checked.actual_peak)))
            if checked.predicted_peak:
                self.predicted_peak = Optional[UInt64](
                    _scaled(cpu, UInt64(checked.predicted_peak.value()))
                )
            if checked.curve_error:
                self.curve_error = Optional[UInt64](_scaled(cpu, checked.curve_error.value()))
            if checked.flat_error:
                self.flat_error = Optional[UInt64](_scaled(cpu, checked.flat_error.value()))
            self.fit_permille = checked.window.fit_permille()
        if part.recorded_mean:
            self.recorded_mean = Optional[UInt64](_scaled(cpu, UInt64(part.recorded_mean.value())))

    @staticmethod
    def of(part: Part, cpu: Bool) -> Self:
        """`part` with each value in the unit of its dimension (`Shown.__init__`)."""
        return Self(part, cpu)


def _scaled(cpu: Bool, value: UInt64) -> UInt64:
    """`value` in the unit the log gives: millicores for CPU, MiB for memory."""
    if cpu:
        return millicores(value)
    return mebibytes(value)


def millicores(sixteenths: UInt64) -> UInt64:
    """A CPU value in sixteenths of a core as millicores."""
    var product = UInt128(sixteenths) * 1000
    if product > UInt128(UInt64.MAX):
        return UInt64.MAX // 16
    return UInt64(product) // 16


def usable(status: String) -> Bool:
    """Whether a CPU series of the status `status` is usable (check 4): it was
    learned, or the profile chose not to learn it; not one that was missing,
    partial or disagreed with the run's CPU time, nor a run that was no
    success."""
    return status == "learned" or status == "not-learned"


def mebibytes(value: UInt64) -> UInt64:
    """A memory value, which the log gives in the profile's own unit (MiB)."""
    return value


def cpu_agrees(series: RunSeries, usage_usec: Optional[UInt64]) -> Bool:
    """Whether a CPU series agrees with the run's exact CPU time, in
    microseconds; a run with no usage has none to agree with."""
    if not usage_usec:
        return False
    return series_agrees(series, usage_usec.value())


def memory_agrees(series: RunSeries, usage_usec: Optional[UInt64]) -> Bool:
    """A memory series has no exact figure to agree with."""
    return True


def series_of(rd: Read) -> RunSeries:
    """The series `rd` holds, as the learner reads it."""
    return RunSeries(rd.granularity_secs, rd.points.copy(), rd.run_usec)


def part(
    mut profile: Profile,
    mut curves: RunCurves,
    rd: Optional[Read],
    ended_ms: UInt64,
    clean: Bool,
    usage_usec: Optional[UInt64],
    cpu: Bool,
    squeeze: Optional[Squeeze],
) -> Part:
    """Checks `rd` against `profile`, then learns it as `clean` or not
    (`ended_ms` is when the run ended), unless the series is missing, partial or
    disagrees with `usage_usec` (a CPU series, `cpu`; a memory series agrees
    with anything); a run `squeeze` says its host squeezed is checked and
    learned as it would have run with room for it (`Squeeze.demand`). A run the
    profile learns is learned by `curves` too, as the profile learned it (the
    same series, the same end), so that they keep the same runs."""
    if not rd:
        return Part.skipped("no-series")
    ref held = rd.value()
    if held.partial:
        return Part.skipped("partial")
    var agrees = memory_agrees(series_of(held), usage_usec)
    if cpu:
        agrees = cpu_agrees(series_of(held), usage_usec)
    if not agrees:
        return Part.skipped("disagrees")
    var demanded = Optional[Read]()
    if squeeze:
        demanded = squeeze.value().demand(held)
    var series = series_of(held)
    if demanded:
        series = series_of(demanded.value())
    var checked = profile.check_and_learn(series, ended_ms, clean)
    var status = String("not-learned")
    if checked.learned:
        _ = curves.learn(series, ended_ms)
        status = "learned"
    return Part(status^, Optional[Checked](checked^), Optional[UInt32](), Optional[UInt64]())
