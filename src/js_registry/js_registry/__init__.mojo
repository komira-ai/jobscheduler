"""`js_registry`: the registry of hosts that register themselves, in Mojo (docs/design/mojo-jobscheduler.md, section 2.3).

The port of the Rust crate `js-registry` (crates/js-registry), in several steps. It holds the sessions and
credentials, the refusals, the pool settings, a host's load, the whole-host prepare rules, the placer trait, the
records and the host view, and the `Registry` with the admission of a hello, the taking of a heartbeat, the node
rows (`adopt`, `renumber`, `abandon`), the cordons, the marks of scale-down, the taints and the forgetting of a
host, and `StaticCapacity`, the registry's host table as a `js_elastic.CapacityProvider`.

The registry reads time through komira's `clock.Clock` (a reading in nanoseconds taken as milliseconds since the
epoch), draws sessions from a `SessionSource`, tells a `Placer` of its hosts, and keeps its tables behind one
`SpinMutex`. A `Registry` is a handle: its copies are the same registry. A Rust `Duration` is `UInt64` nanoseconds;
a Rust `Option` is an `Optional`.

`js_registry.testing` is test support (a deterministic fixture); the rest is the package.

The public API takes and returns owned values only; no pointers.
"""

from .adopt import Adopted, NodeSession
from .admit import Admission
from .capacity import StaticCapacity
from .beat import HeartbeatCheck
from .config import (
    ConfigError,
    DEFAULT_LOST_RETENTION_MS,
    MAX_LOST_RETENTION_MS,
    MIN_LOST_RETENTION_MS,
    PoolConfig,
)
from .config_shape import placement_shape, quota_default
from .cordon import Cordoned, NotHeld, OwnHost, Uncordoned
from .credential import Binding, Credential
from .host_view import HostView
from .load import BadLease, LoadKept, LoadSeconds, node_load
from .marks import Busy
from .ordered import OrderedMap
from .placer import NullPlacer, Placer
from .refusal import Refusal, ShapeFault
from .registry import Registry, os_registry
from .session import OsSessions, SequentialSessions, SessionSource, session_digest
from .whole import Exclusion, prepare_exclusion
from js_types import HostMark, HostState
from js_whole import (
    DEFAULT_PREPARE_TIMEOUT_MS,
    DEFAULT_REGAIN_GRACE_MS,
    DEFAULT_RESERVE_BACKOFF_MS,
    WholeNodeConfig,
)
