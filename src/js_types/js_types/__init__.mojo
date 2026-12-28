"""`js_types`: the plain data of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md, section 2.3).

The port of the Rust crate `js-types` (crates/js-types), the provider slice's plain data: resources, resource
classes, host shapes, ids, labels, run requests, the job's container and requirements with the CPU and
accelerator vocabulary, retry decisions, callbacks, predictions and the start contract. Pure: it reads no
clock, opens no socket and draws no random number.

It re-exports at the root what the Rust crate re-exports at its root, and `TextMap`, the ordered text map
every `BTreeMap<String, String>` of the crate becomes. The modules the Rust crate makes public are reached by
their path: `js_types.cordon`, `js_types.env`, `js_types.path`, `js_types.text`, and `js_types.sched`, the
scheduler's own vocabulary, which shares names with the root (`LeaseId`, `Resources`) and is not re-exported
here. Time is an input: a `Timestamp` is a value; the clocks are komira's `clock` package.

The public API takes and returns owned values only (`String`, `List`, `Optional`, the integers, the structs);
no pointers.
"""

from ._debug import debug_quoted
from .accel import (
    ACCEL_COUNT_KEY,
    ACCEL_FORM_FACTOR_KEY,
    ACCEL_INTERCONNECT_KEY,
    ACCEL_KEYS_LEN,
    ACCEL_MEMORY_GIB_KEY,
    ACCEL_MODEL_KEY,
    ACCEL_VENDOR_KEY,
    Accelerator,
    AcceleratorMiss,
    AcceleratorNeed,
    CapEntry,
    MAX_MEMORY_GIB,
    accel_keys,
    accelerator_of,
)
from .accel_vocab import (
    APPLE_M,
    AccelError,
    Alias,
    Family,
    FormFactor,
    Interconnect,
    Model,
    NVIDIA_A10,
    NVIDIA_A100,
    NVIDIA_B200,
    NVIDIA_H100,
    NVIDIA_RTX_A6000,
    Resolved,
    Variant,
    Vendor,
    aliases,
    families,
    vendor_of,
)
from .booking import (
    Candidate,
    Held,
    HostCapacity,
)
from .callback import (
    CallbackAnswer,
    FailureClass,
    MAX_SIGNING_KEY_LEN,
    MIN_SIGNING_KEY_LEN,
    SigningKey,
    SigningKeyError,
)
from .class_ import (
    Admission,
    ClassError,
    ResourceClass,
)
from .cpu_ceiling import (
    CpuCeiling,
    CpuCeilingError,
)
from .cpu_series import (
    CPU_SERIES_MAX_POINTS,
    CpuSeries,
)
from .digest import (
    BundleRef,
    BundleRefError,
    DigestRef,
    DigestRefError,
)
from .history_key import (
    HistoryKey,
    HistoryKeyError,
    MAX_HISTORY_KEY_LEN,
)
from .host_mark import (
    HostMark,
)
from .host_state import (
    HostState,
)
from .ids import (
    ClassId,
    CordonHolder,
    HostId,
    IdError,
    LeaseId,
    ProviderId,
    RequestId,
    RequestIdError,
)
from .isa import (
    Arch,
    ArmVersion,
    IsaLevel,
    UnknownArch,
    UnknownIsaLevel,
    X86Level,
    normalise_arch,
)
from .job import (
    COMPRESSOR_KEY,
    EXEC_KEY,
    ExecMode,
    ImageDigestRef,
    ImageRefError,
    JobContainer,
    Os,
    Platform,
    PlatformConflict,
    Requirements,
    RequirementsError,
    SWAP_BYTES_KEY,
    UnknownExecMode,
    UnknownOs,
    ZSWAP_KEY,
)
from .job_id import (
    JobId,
    JobIdError,
    JobIdFault,
    MAX_JOB_ID_LEN,
)
from .labels import (
    LabelError,
    Labels,
    RESERVED_PREFIX,
    ReservedKey,
)
from .memory import (
    MEMORY_PERCENT_KEY,
    MemoryHeadroom,
    MemoryPercent,
    MemoryPercentError,
)
from .memory_series import (
    MEMORY_SERIES_BYTES_PER_POINT,
    MEMORY_SERIES_MAX_POINTS,
    MemorySeries,
)
from .network import (
    JobNetwork,
    PortMap,
    UnknownJobNetwork,
)
from .prediction import (
    CpuBasis,
    CpuPrediction,
    CurveChecks,
    CurveMode,
    HostProjection,
    MemoryBasis,
    MemoryPrediction,
    PREDICTION_SLOTS,
    Prediction,
    Slots,
)
from .queue import (
    JobEventKind,
    QueueCode,
    QueueNote,
)
from .request import (
    Request,
    RequestError,
)
from .resources import (
    Dim,
    Dims,
    MAX_OPEN_FILES,
    MIN_OPEN_FILES,
    Resources,
    TypeError,
)
from .retry import (
    AttemptEnd,
    Decision,
    RetryPolicy,
    decide,
)
from .shape import (
    Capabilities,
    DISK_GIB_KEY,
    OS_VERSION_KEY,
    Shape,
    os_major,
)
from .size_class import (
    SIZE_CLASS_LABEL,
    SIZE_FALLBACK_LABEL,
    SizeClass,
)
from .start import (
    RefusalCode,
    StartSpec,
)
from .text_map import (
    TextMap,
)
from .timestamp import (
    Timestamp,
)
from .version import (
    Supported,
    TooNew,
    VERSION_CAP,
    VERSION_COMMIT,
    VERSION_FAILED,
    VERSION_MAX_DEPTH,
    VERSION_OVERSIZE,
    VERSION_PROFILE,
    VERSION_UNREADABLE,
    Version,
    VersionFault,
    understood,
)
from .vm_image import (
    MAX_VM_IMAGE_NAME_LEN,
    MAX_VM_OUTPUTS,
    VmImage,
    VmImageError,
)
