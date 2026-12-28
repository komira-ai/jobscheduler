# =============================================================================
# curve_runs.mojo: a profile's kept runs as series (`completed`): what a
# class's curve reads.
#
# The port of `crates/js-sizing/src/profile/curve_runs.rs`, and of
# `RunCurves::completed` of `run_curves.rs` (a free function here, because
# this module reads `RunCurves` and `RunCurves` cannot import it).
#
# The profile keeps its runs coarser than the agent sent them, as 2 s slots and
# a tail. A run of the profile with no series kept for it is converted: its 2 s
# start slots are points of 2 s; what follows 128 s is, for memory, the run's
# tail spans (one per 32 s of age, the last holding to the end of the run) or
# else its peak after 128 s, and for CPU its mean after 128 s, each held over
# every 2 s point it covers; the run lasts the seconds the profile kept of it;
# and points are folded in pairs, as the agent folds them (CPU rounded half
# up), until at most 128 remain. `Profile.combine` of Rust is
# `profile.unit.combine`.
# =============================================================================

from ._arith import U64_MAX, div_ceil, sat_sub
from .profile import Profile, ratio
from .profile_base import Combine, Kept, START_SLOTS
from .run_curves import (
    EndedRun,
    MAX_GRANULARITY_SECS,
    MAX_POINTS,
    RunCurves,
    RunPoints,
    fold_points,
)
from .tail_spans import TAIL_SPAN_SECS, TailSpans

# The seconds a profile slot covers.
comptime _SLOT: UInt64 = 2
# The longest a converted run is taken to have lasted, in seconds: what 128
# points of `MAX_GRANULARITY_SECS` cover.
comptime MAX_RUN_SECS: UInt64 = UInt64(MAX_POINTS) * UInt64(MAX_GRANULARITY_SECS)


def _next_power_of_two(value: UInt64) -> UInt64:
    """The smallest power of two that is at least `value` (1 for 0)."""
    var power = UInt64(1)
    while power < value:
        power <<= 1
    return power


def converted(run: Kept, combine: Combine, spans: Optional[List[UInt32]]) -> RunPoints:
    """The series of a kept run, from the profile's record of it (the
    conversion the module docs describe); `spans` are its memory tail spans,
    when it has them."""
    var secs = run.secs()
    if secs < 1:
        secs = 1
    if secs > MAX_RUN_SECS:
        secs = MAX_RUN_SECS
    var fine = Int(div_ceil(secs, _SLOT))
    var tail_mean = UInt32(0)
    var found = ratio(UInt128(run.tail_sum), UInt128(run.tail_secs))
    if found:
        tail_mean = found.value()
    var values = List[UInt32](capacity=fine)
    for point in range(fine):
        if point < len(run.slots):
            values.append(run.slots[point])
        elif combine == Combine.Mean:
            values.append(tail_mean)
        else:
            var span = Int(sat_sub(UInt64(point), UInt64(START_SLOTS)) * _SLOT // TAIL_SPAN_SECS)
            var value = run.tail_peak
            if spans:
                ref held = spans.value()
                if span < len(held):
                    value = held[span]
                elif len(held) > 0:
                    value = held[len(held) - 1]
            values.append(value)
    var fold = _next_power_of_two(div_ceil(UInt64(fine), UInt64(MAX_POINTS)))
    var run_ms = secs * 1000
    var folded = fold_points(fine, UInt32(_SLOT), run_ms, Int(fold), combine, values)
    var points = List[UInt32](capacity=len(folded))
    for i in range(len(folded)):
        points.append(folded[i].rounded())
    return RunPoints(UInt32(_SLOT) * UInt32(fold), run_ms, points^)


def series_of_kept(profile: Profile, have: RunCurves, spans: TailSpans) -> List[EndedRun]:
    """Each kept run's end time and series, the oldest first: the series `have`
    keeps for the run ended at the same time (the first not yet taken), or, for
    a run with none, the run converted from its record here (`completed`); a
    memory run's `spans` are the ones `TailSpans.spans_of_run` holds for it."""
    var kept = len(profile.kept)
    var taken = List[Bool]()
    for _ in range(have.len()):
        taken.append(False)
    var out = List[EndedRun]()
    for at in range(kept):
        ref run = profile.kept[at]
        var series = have.take(run.ended_ms, taken)
        if series:
            out.append(EndedRun(run.ended_ms, series.take()))
        else:
            out.append(EndedRun(
                run.ended_ms,
                converted(run, profile.unit.combine, spans.spans_of_run(kept - 1 - at, run.ended_ms)),
            ))
    return out^


def completed(runs: RunCurves, profile: Profile, spans: TailSpans) -> RunCurves:
    """`runs` completed from `profile`, which keeps the same runs of the same
    resource: one series for each run the profile keeps, the oldest first, each
    as kept in `runs` for the run ended at the same time (the first not yet
    taken, when several ended together) or, for a run with none, converted from
    the profile's record of it (the module docs). Runs kept in `runs` that the
    profile no longer keeps are dropped. A server that stores the result stores
    the conversion once."""
    var out = RunCurves()
    out.runs = series_of_kept(profile, runs, spans)
    return out^
