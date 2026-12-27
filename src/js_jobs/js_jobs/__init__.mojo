"""`js_jobs`: the job tables of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md, step J11).

The port of the Rust crate `js-jobs` (crates/js-jobs) without its test support (`interfere` and `suite` are the
package js_jobs_suite). A job is what a client submitted and where it is now (`JobRecord`); an allocation is the
scheduler's private record that resources on one host are booked for one placement of one job (`AllocationRecord`);
marks, taints, cordons, nodes, attempts, callbacks and the dispatch queue are the other rows. `JobStore` reads and
writes them through a `js_state` store, byte for byte as the Rust store does: a reader keeps every tag it does not
know and the next write of the row carries it forward.

The modules: `ids` (job, allocation and instance ids, client names, `IdSource`, `RandomIds`, `ScriptedIds`),
`error` (`JobStoreError`), `states` (the small enums: `JobState`, `AllocationStep`, `EndReason`, ...), `files`,
`record` (`JobSpec`, `Needs`, `Booked`, `HostBooking`, ...) and `record_rows` (`JobRecord`, `AllocationRecord`,
`MarkRecord`, `DispatchMessage`), `result` and `result_ops` (`JobResult`, `JobEnd`, `Retention`, `sweep`), `attempt`,
`callback`, `class_` and `queue_key` (the queue order), `memory_retry`, `node`, `queue` (`QueueTrail`), `wake`,
`keys` (the key of every row and index entry), `rows` (the bytes of a stored row, read and written outside the
store), `codec` (the row codec, one module per group of fields), and `store`, whose `job_store` holds `JobStore`
and whose other modules port one file of the Rust `store` directory each. The root re-exports the public names of
the Rust crate root; `keys` and `rows` are imported as modules (`from js_jobs import keys, rows`). Durations are
`UInt64` nanoseconds and carry the suffix `_ns` (`MAX_AGE_NS`, `BOOT_GRACE_NS`, `RETRY_HOST_BAR_NS`); Rust's
`JOB_CLASSES`, `CHANNELS` and `EndTold` are `job_classes()`, `channels()` and `EndRecorder`.

The public API takes and returns owned values only; no pointers.
"""

from .attempt import (
    Attempt,
    AttemptRecord,
    AttemptRow,
    AttemptTrail,
    AttemptUsage,
    FARM_REQUEUES,
    MAX_ATTEMPT_HISTORY,
    RETRY_HOST_BAR_NS,
)
from .callback import (
    CallbackClaim,
    CallbackKey,
    CallbackState,
    CallbackStatus,
    JobCallback,
    KeyDigest,
)
from .class_ import (
    CLASS_STEP,
    CLASS_STEP_NS,
    JobClass,
    MAX_AGE,
    MAX_AGE_NS,
    job_classes,
)
from .codec.error import DecodeError
from .error import JobStoreError
from .files import FileDigest, JobFiles
from .ids import (
    AllocationId,
    ClientName,
    ClientNameError,
    DEFAULT_CLIENT_NAME,
    IdSource,
    InstanceId,
    JobId,
    JobIdError,
    MAX_CLIENT_NAME_LEN,
    MAX_JOB_ID_LEN,
    MintError,
    RandomIds,
    ScriptedIds,
)
from .memory_retry import (
    HostMemoryRetry,
    MemoryEnd,
    MemoryRetry,
    after_kill,
    host_memory_retry,
    memory_retry,
)
from .node import (
    AppliedBeat,
    Beat,
    Kept,
    LoadReading,
    NodeBeat,
    NodeHello,
    NodeRecord,
    NodeRow,
    NodeState,
    Orphan,
    Retire,
    SessionDigest,
    StartStreak,
)
from .queue import JobEvent, MAX_JOB_EVENTS, QueueTrail
from .queue_key import queue_order_at
from .record import (
    Booked,
    Capacity,
    Constraints,
    DeclaredPort,
    HostBooking,
    HostTaint,
    JobSpec,
    Needs,
    VmJob,
)
from .record_rows import (
    AllocationRecord,
    DispatchMessage,
    HOST_JOB_TAINT,
    JobRecord,
    MarkRecord,
)
from .result import (
    BOOT_GRACE_NS,
    CpuPeak,
    CpuThrottle,
    JobEnd,
    JobResult,
    JobTiming,
    LogLengths,
    Output,
    ResourceUsage,
    Retention,
    RetentionError,
    SWEEP_BATCH,
)
from .result_ops import sweep
from .states import (
    AllocationStep,
    AttemptOutcome,
    DispatchKind,
    EndReason,
    Exclusion,
    Isolation,
    JobState,
    LostCause,
    NetworkPolicy,
    ResultReason,
    ScaleMark,
    SizedFrom,
    StartFailure,
)
from .store.core import (
    EndRecorder,
    MAX_PAGE,
    MINT_TRIES,
    MOST_TABLE_CHANGES,
    SCHEMA_VERSION,
)
from .store.cordons import CordonWrite, UncordonWrite
from .store.freed import FreedPage
from .store.held import HeldRequeue, RequeuedFor
from .store.hosts import JobRows
from .store.index import Backfill
from .store.job_store import JobStore
from .store.jobs import Beside, Inserted, JobPage, NewJob, Row
from .store.live import LiveFilter
from .store.queue import queue_order
from .store.sizes import SizesHead, SizesPage, SizesWrite, StoredHead
from .store.table_changes import TableChanges
from .store.whole import Placement
from .store.whole_prepare import FailedPrepare
from .store.written import Step, Written
from .wake import HOST_CHANNEL, QUEUE_CHANNEL, Wake, channels
