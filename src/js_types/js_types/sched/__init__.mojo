"""`js_types.sched`: the generic scheduling vocabulary, the port of `js_types::sched`
(crates/js-types/src/sched.rs): QoS levels, lease identifiers and kinds, node phases, farm time, the
vocabulary of scheduled work (operations, workers, request vectors, control-log records), the
`StateMachine` trait and `Effect`, and the version a binary reports and the numbers an installer
understands (also at the package root). `fence` and `usage` are reached by their path, as in Rust.
Its `LeaseId` and `Resources` are not the root's.
"""

from .lease import (
    LeaseId,
    LeaseKind,
)
from .phase import (
    NodePhase,
)
from .qos import (
    Qos,
    QosError,
)
from .state import (
    Effect,
    StateMachine,
)
from .time import (
    FarmTime,
)
from .work import (
    Answer,
    ControlRecord,
    Failure,
    FarmFault,
    FarmRun,
    FencePolicy,
    LeaseGrant,
    LostWhy,
    MemoryKill,
    MemoryRun,
    OperationId,
    Outcome,
    Refusal,
    RefusalRecord,
    Resources,
    ResultRecord,
    ResultRef,
    StartLease,
    WaiterId,
    Waiting,
    WorkKey,
    WorkerId,
)
from ..version import (
    Supported,
    TooNew,
    VERSION_CAP,
    Version,
    VersionFault,
    understood,
)
