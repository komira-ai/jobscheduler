"""`js_server_usage`: the server's side of usage, in Mojo (docs/design/mojo-jobscheduler.md, section 2.2, step J29).

The port of the usage files of crates/js-lease-server: `usage_map.rs`, `usage_hub.rs`, `usage_js.rs`, `usage_setup.rs`
and `usage_api.rs` (`usage.rs` only names `js_usage`'s seam for the server, and this package uses the names of
`js_usage` as they are). The hub, the recorder, the node series, the profile store and the history are `js_usage`'s;
this package is what the server adds on top: the wire load read as plain values (`map`), the hub's heartbeat hook and
its log lines (`hub`, `report`), the sink over a state store with its `usage-prune` duty (`node_usage`, `open`), the
settings and the usage side they build (`setup`), and the two read routes of the usage data (`query`, `routes`).
The placement poller of crates/js-lease-server is not part of it.

The modules: `map` (`Mapped`, `lease_of`, `load_in`, `limits_of`, `host_of`), `hub` (`Usage`, `beat_load`, `NoLeases`,
`wall_minute`), `report` (`Line`, `LineLevel`, `report`, `prune_line`), `node_usage` (`NodeUsage`, `fault_of`, the
constants), `open` (`StoreSetup`, `sink_over`, `open_file`, `recorded_line`, `NoNames`), `setup` (`UsageSetup`, `UsageKeys`,
`Built`, `InstanceCounter`, `usage_db`, `usage_setup`) and `query` and `routes` (`UsageRoutes`, `UsageReply`, `ApiError`,
`NodeRows`, `KeyBody` and what reads a request). The root re-exports them.

The public API takes and returns owned values and `ArcPointer` handles; it has no raw pointer types.
"""

from .hub import NS_PER_MINUTE, NoLeases, Usage, beat_load, wall_minute
from .map import Mapped, host_of, lease_of, limits_of, load_in
from .node_usage import (
    DEFAULT_HISTORY_RETENTION_DAYS,
    MILLIS_PER_DAY,
    MILLIS_PER_MINUTE,
    NodeUsage,
    USAGE_PRUNE,
    USAGE_PRUNE_PERIOD_NS,
    fault_of,
)
from .open import (
    NoNames,
    StoreSetup,
    USAGE_DB_FLAG,
    open_file,
    recorded_line,
    sink_over,
)
from .query import (
    ApiError,
    DEFAULT_MINUTES,
    KEYS,
    KeyBody,
    NODES,
    NodeRows,
    PAGE_PROBE,
    PAGE_ROWS,
    PointView,
    QueryRange,
    RowView,
    Window,
    host_id,
    key_body,
    key_id,
    number,
    page,
    parse_query,
    quote,
    tail,
    window,
)
from .report import Line, LineLevel, prune_line, report
from .routes import ALLOWED, JSON, UsageReply, UsageRoutes
from .setup import (
    Built,
    DEFAULT_PROFILE_STORE_BYTES,
    InstanceCounter,
    UsageKeys,
    UsageSetup,
    USAGE_DB_FILE,
    process_id,
    usage_db,
    usage_setup,
)
