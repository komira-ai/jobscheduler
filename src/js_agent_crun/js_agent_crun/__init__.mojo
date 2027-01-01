"""The crun runtime of the host agent (step J17 of docs/design/mojo-jobscheduler.md).

`CrunRuntime` makes a job's container with `crun` in a lease of its own, starts,
reads, stops and removes it, and implements js_agent_core's `Runtime`. Its
sidecar ledger (`Ledger`, `Entry` and the values it reads and writes) records
each lease before it is made; when the runtime opens, `Adopter` takes over the
leases of an earlier process of the agent that still stand and removes the
rest, and the runtime keeps what it did (`CrunRuntime.swept`). What the runtime
asks of the host is behind `Processes`, `LeaseContainers`, `WallClock` and the
js_contain seams, each with its system implementation. The name of a lease and
the tag of an agent in it are in `container_name` and `agent_tag`.
"""

from .adopt import (
    Adopter,
    Adoption,
    Failure,
    Totals,
    UnreadLease,
    lease_prefix,
    report_lines,
    unread_leases,
)
from .adopted_spec import Conclusion
from .layout import Layout
from .hosts import (
    LeaseContainers,
    PidAnswer,
    Processes,
    SystemContainers,
    SystemProcesses,
)
from .net_labels import (
    HostPort,
    LabelError,
    NetLevel,
    PortMap,
    RecordedNetwork,
    lost_ports,
    recorded_host_ports,
    recorded_network,
)
from .adopt_teardown import tear_down_entry

from .labels import (
    LABEL_AGENT,
    LABEL_CREATED_MS,
    LABEL_HOST_PORTS,
    LABEL_NETWORK,
    LABEL_NETWORK_PORTS,
)
from .names import NAME_MAX, NAME_PREFIX, TAG_LEN, NameError, NameErrorKind, agent_tag, container_name
from .ledger import Ledger
from .ledger_types import (
    LEDGER_DIR,
    MAX_BYTES,
    OLDEST,
    SUFFIX,
    TORN,
    VERSION,
    Booked,
    Entry,
    Failed,
    IoErrorKind,
    LedgerError,
    LedgerIoError,
    Left,
    LeftKind,
    Phase,
    Read,
    ReadKind,
    Reason,
    ReasonKind,
    Removed,
    Supervisor,
    Survey,
    SweepHost,
    SweepReport,
)

from .runtime import CrunRuntime
from .seams import SystemWallClock, WallClock
from .settings import CrunOpenError, CrunSettings, KILL_WAIT_MS
