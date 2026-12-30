"""`js_usage`: measured usage of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md, section 2.3, step J12).

The port of the Rust crate `js-usage` (crates/js-usage): what nodes and leases used, minute by minute, kept for
admission to learn from. A node reports a reading of its actions cgroup on its heartbeat; this package turns the
plain input types of a reading into minute series, stores them through a `js_state` `Store`, prunes them, and fits a
per-action cost curve from the runs of each action key. So far it holds the node series (`NodeSeries`,
`NodeBuffer`, the hour row of `js_usage.minute`, the keys of `js_usage.node_keys`, `prune_rows`), the plain input
types, the profile key, the ring of runs with its stored form (`js_usage.codec`) and its fit, the curves in memory
(`ProfileCurves`, `MappedCurves`), the conversions to and from `js_types.sched.usage`, the recorder
(`Recorder`: what a reading of a node is worth), the sink seam (`UsageSink`, `KeySource`), the tail counters
(`TailSink`, `StoreTailSink`), the profile store (`ProfileStore`), the ended-allocation history (`EndedRow`,
`EndedHistory`, `AllocationLog`) and the hub that feeds the sink (`UsageHub`). The x2 export of the Rust crate is
not ported.

Time is an input: the state machines take a wall minute or a day as an argument and read no clock. The test
support (`js_usage.testkit`) is part of the package.

The public API takes and returns owned values and `ArcPointer` handles (the stores and sinks a hub or a store is built over); it has no raw pointer types.
"""

from .codec import ROW_VERSION, Row, RowError
from .convert import (
    clock_in_of,
    curve_of,
    input_lease,
    lease_clock_of,
    lease_minute_of,
    load_in_of,
    minute_in_of,
    node_load_of,
    sched_lease,
)
from .curves import KeyMap, MappedCurves, ProfileCurves, STALE_DAYS
from .error import CodecError, MinuteTooLarge, UsageError
from .curve_fit import DILATE_MINUTES, Fit, MIN_RUNS_FOR_CURVE, fit, p90
from .ended_history import EndedHistory
from .history import (
    AllocationId,
    AllocationLog,
    BadAllocationId,
    Booked,
    DrainOutcome,
    ENDED_ID_PREFIX,
    ENDED_PREFIX,
    EndedKey,
    EndedPage,
    EndedQuery,
    EndedRead,
    EndedReason,
    EndedRow,
    JobOutcome,
    MAX_ALLOCATION_ID_LEN,
    NoLog,
    OutcomeReason,
    OutcomeState,
    Pruned,
    Used,
    ended_id_key,
    ended_key,
)
from .history_row import (
    ENDED_ROW_VERSION,
    EndedRowError,
    KeyedBytes,
    ended_writes,
)
from .hub import HubLog, UsageHub
from .hub_types import (
    AcceptedResult,
    Beat,
    BeatLoad,
    DroppedReadings,
    FLUSH_EVERY_MINUTES,
    Finish,
    Flushed,
    GRACE_BEATS,
    HistoryWritten,
    LeaseHolds,
    MAX_PENDING_ENDED,
    MAX_TRACKS,
    PruneRan,
    TRACK_IDLE_MINUTES,
    Ticked,
    UsageCounters,
)
from .hours import MINUTES_PER_HOUR, hour_of, hours_spanned
from .input import ClockIn, LoadIn, MinuteIn, TAIL_MINUTE
from .key import BadKey, MAX_KEY_LEN, ProfileKey
from .minute import NodeMinute
from .ring import (
    Admitted,
    BUCKETS,
    Bucket,
    RING_RUNS,
    Ring,
    Run,
    RunMinute,
    RunSeries,
)
from .node_keys import (
    InstanceTag,
    MAX_BUFFERED_PER_HOST,
    MAX_NODE_HOUR,
    MAX_NODE_MINUTE,
    NODE_PREFIX,
    hour_of_key,
    instance_key,
    node_key,
)
from .prune import NODE_RETENTION_MINUTES, PruneStats, prune_rows
from .store import NodeBuffer, NodeSeries, fold
from .profile_store import (
    KEY_PREFIX,
    KeyProfile,
    ProfileError,
    ProfileStore,
)
from .recorder import Recorder
from .recorder_types import (
    Counters,
    DropReason,
    HostMinute,
    IMPLAUSIBLE_FACTOR,
    Limits,
    MAX_CLOCKS_PER_HOST,
    MAX_ENDED_LEASES,
    MAX_SEEN_PER_HOST,
    MINUTE_USEC,
    Observation,
    Observed,
    SEEN_RETENTION_MINUTES,
)
from .sink import (
    KeySource,
    NoKeys,
    NoUsage,
    RunEnd,
    SinkCounters,
    UsageFault,
    UsageSink,
    drop_name,
)
from .tail import (
    NoTail,
    TAIL_BUCKETS,
    TAIL_PREFIX,
    TAIL_ROW_VERSION,
    TAIL_WRITE_TRIES,
    TailDelta,
    TailFlush,
    TailRowError,
    TailSink,
    TailSinkCounters,
    TailSinkError,
    TailTotals,
)
from .tail_sink import StoreTailSink
