"""`js_sizing`: the size estimator of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md, section 2.3).

The port of the Rust crate `js-sizing` (crates/js-sizing): it predicts the CPU and memory an action will use from what
earlier runs of similar actions used. Pure: it reads no clock, opens no socket and draws no random number; time
enters as a `Day` argument. This part of the package holds the keys, the runs the server feeds in, the per-key
`Summary` with its stored form, the `Summaries` map that answers `estimate`, the learned `Profile` of a class, its
CPU `Curve` and `MemoryCurve` with their checks, the `TailSpans` of its memory runs and the stored forms of a class, the series of its kept runs (`RunCurves`,
`StoredRunCurves`), its `ClassCurve` and the `JobCurve` of one job, and the `HostSum` that adds the jobs of a host and
answers whether a new job fits it.

The public API takes and returns owned values only (`String`, `List`, `Optional`, the integers, the structs); no
pointers. A refusal that Rust returns in an `Err` is a typed error (`Fallback`, `Binding`), raised.
"""

from .class_curve import ClassCurve
from .codec import (
    BOUNDS_LEN,
    SUMMARY_LEN,
    SUMMARY_LEN_V1,
    SUMMARY_LEN_V2,
    checksum,
    decode_summary,
    encode_bounds,
    encode_summary,
    with_bounds,
)
from .curve import (
    CURVE_SLOTS,
    Checks,
    Clamp,
    Curve,
    MAX_OVERRUNS,
    MIN_USABLE_SERIES,
    SeriesWindow,
    TAIL_SLOT,
    age_slot,
)
from .curve_runs import MAX_RUN_SECS, completed, converted, series_of_kept
from .host_sum import (
    Binding,
    FADE_STEPS,
    FADE_STEP_MS,
    HostSum,
    JobTerm,
    Peak,
    fade_permille,
    fade_table,
    faded,
)
from .job_curve import JobCurve, Step
from .key import Basis, Cfg, Day, Instance, Key, Level, PlatformClass, Shape
from .memory_checks import (
    HeldOutWindow,
    MAX_SPREAD,
    MIN_WHOLE_MEMORY_SERIES,
    MemoryChecks,
    spread_within,
)
from .memory_curve import HeldOut, MemoryCurve
from .profile_base import (
    BUCKETS,
    CHECK_RUNS,
    CPU_UNIT,
    FIT_PERMILLE,
    HALF_LIFE_MS,
    MAX_RUNS,
    MEMORY_UNIT,
    MIN_RUNS,
    MIN_SLOT_RUNS,
    OVERRUN_PERMILLE,
    SLOT_SECS,
    START_SLOTS,
    Checked,
    Combine,
    Kept,
    PointSpan,
    Remaining,
    RunSeries,
    SlotValues,
    Unit,
    Weighted,
    Window,
)
from .profile import (
    by_run_p90,
    edges,
    ratio,
    run_spans,
    series_agrees,
    shaped_by,
    slot_values,
    weight,
    Profile,
)
from .record import MAX_TEXT, RecordReader, RecordWriter, is_utf8, same_bytes
from .run import Bounds, CpuSample, Discard, Hint, Observed, Outcome, Run
from .run_curves import (
    EndedRun,
    MAX_CPU_POINT,
    MAX_GRANULARITY_SECS,
    MAX_POINTS,
    Pt,
    RunCurves,
    RunPoints,
    fold_points,
    period_of,
)
from .store import (
    CpuCounts,
    Estimate,
    Fallback,
    MAX_BYTES,
    MAX_BYTES_PER_INSTANCE,
    MAX_PINNED_BYTES,
    STALE_DAYS,
    Summaries,
)
from .summary import (
    COLD_CPU_MILLIS,
    CPU_MIN_MILLIS,
    CPU_PRESSURE_MAX_PERMILLE,
    DECAY_DAYS,
    DECAY_RUNS,
    KILL_WINDOW_RUNS,
    KillFloor,
    LIFE_HORIZON,
    LowerBounds,
    MAX_DAY,
    MIN_MEMORY,
    MIN_SAMPLES,
    MIN_WALL_US,
    MIXED_RATIO,
    N_MIN,
    RAISE_ONLY_DAYS,
    Summary,
    TAIL_MIN_PEAKS,
    TAIL_PERMILLE,
    TAIL_RATIO,
    floor_ceiling,
    kill_floor,
)
from .stored import StoredClass, StoredMemoryChecks, StoredRunCurves, StoredTailSpans
from .tail_spans import (
    HeldRun,
    MEMORY_SLOTS,
    SlotSpan,
    TAIL_SPAN_SECS,
    TAIL_SPANS,
    TailSpans,
    held_by_slot,
    in_curve_slots,
    memory_slot,
    memory_slot_ms,
    tail_spans_of,
)
from .units import GIB, MIB
