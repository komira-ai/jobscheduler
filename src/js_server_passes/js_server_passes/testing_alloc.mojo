# =============================================================================
# testing_alloc.mojo: what the tests of the usage history row of a freed
# allocation share (`alloc_history`).
#
# The port of the helpers of crates/js-lease-server/src/job_alloc_tests.rs:
# `history_rows`, `predicted` and the builders of the output a host reports
# with a job's end (`usage`, `output`), and the `labels` of a job.
#
# Differences from the Rust code:
# - `history_rows` reads the rows of the store the rig wraps through
#   `EndedHistory` over the rig's own store, at most 100 of them, as Rust does.
# - A `Duration` is a `UInt64` of nanoseconds.
# =============================================================================

from js_jobs import Output, ResourceUsage
from js_jobs_suite.interfere import Interfere
from js_jobs_suite.shared import Shared
from js_state_conformance import FakeBackend
from js_types import (
    CpuBasis,
    CpuPrediction,
    CpuSeries,
    CurveMode,
    HostProjection,
    Labels,
    MemoryBasis,
    MemoryPrediction,
    MemorySeries,
    PREDICTION_SLOTS,
    Prediction,
    Slots,
    TextMap,
)
from js_usage import EndedHistory, EndedRow

from .testing import Tables


def history_rows(r: Tables) raises -> List[EndedRow]:
    """Every usage history row the rig's store holds, oldest end first."""
    var history = EndedHistory[Interfere[Shared[FakeBackend.S]]](
        r.store.copy()
    )
    var page = history.range(0, UInt64.MAX, 100)
    return page.rows.copy()


def usage_keys(r: Tables) raises -> Int:
    """How many keys under `usage/` the rig's store holds."""
    return len(r.store[].scan_prefix("usage/"))


def usage(cpu_secs: UInt64, peak_memory_bytes: UInt64) -> ResourceUsage:
    """What a host reports a job used: `cpu_secs` seconds of CPU and a peak of
    `peak_memory_bytes`, and nothing else."""
    return ResourceUsage(
        cpu_time_ns=cpu_secs * 1_000_000_000,
        peak_memory_bytes=peak_memory_bytes,
        cpu_throttle=None,
        cpu_pressure_some_ns=None,
        cpu_peak=None,
        peak_swap_bytes=None,
        peak_open_files=None,
    )


def output(
    usage: Optional[ResourceUsage],
    cpu_series: Optional[CpuSeries],
    memory_series: Optional[MemorySeries],
) -> Output:
    """What a host reports of a job that stopped: no output text, `usage` and
    the series."""
    var out = Output()
    out.usage = usage.copy()
    out.cpu_series = cpu_series.copy()
    out.memory_series = memory_series.copy()
    return out^


def labels(name: String, value: String) raises -> Labels:
    """The labels of a job that sets the one label `name` to `value`."""
    var caller = TextMap()
    _ = caller.insert(name.copy(), value.copy())
    return Labels.from_caller(caller)


def slots(value: UInt64) -> Slots:
    """A curve of `value` at every slot."""
    var values = List[UInt64]()
    for _ in range(PREDICTION_SLOTS):
        values.append(value)
    return Slots.new(values^).value().copy()


def predicted() -> Prediction:
    """A prediction with every part present, for the tests of what a free
    copies."""
    return Prediction(
        1_234,
        CurveMode.On,
        CpuPrediction(
            1_500,
            CpuBasis.Curve(slots(900)),
            True,
            Optional[Slots](),
        ),
        MemoryPrediction(1_024, MemoryBasis.Unscored()),
        Optional[HostProjection](HostProjection(slots(2_000), 100, 8_000)),
        Optional[HostProjection](),
    )
