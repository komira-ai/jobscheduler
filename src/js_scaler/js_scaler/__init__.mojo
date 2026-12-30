"""`js_scaler`: the scaler of jobscheduler's elastic pools, in Mojo (docs/design/mojo-jobscheduler.md, step J12).

The port of the Rust crate `js-scaler`. It holds the data the step reads and writes and the rules of the scaler: the
scaler's records and their file (`record`, `records`, `records_json`, with the file's version and its refusals), the
pool's settings and the reasons a launch is held back (`settings`), what a step reads (`input`) and returns (`state`),
the caps and the billed time (`caps`), the server-wide totals (`budget`, `budget_check`), the end of a reserved block
(`block`) and the rule that judges a launched machine's hello against its offer (`verify`, `hello`). The step itself is
`step`, with `launchable`: the pass over the pools is split across `passes`, `reconcile`, `hosts`, `brake`, `go`,
`cover`, `launch` and `finish`, and pass 2's pick of an offer is `pick`; they build on `js_sched.acquire` and
`js_sched.failover`.

It is pure: it reads no clock, sleeps nowhere and opens no socket. Every time is a `Millis` the caller passes in,
and every duration is `UInt64` nanoseconds. A Rust `Option` is an `Optional`. The records file is the file the Rust
scaler writes and reads (`crates/js-scaler/tests/golden`), byte for byte: the Mojo writer writes no field the Rust
reader does not know.

The public API takes and returns owned values only; no pointers.
"""

from .block import end_of
from .budget import Budgets, Totals, overrun
from .budget_check import check as check_budget
from .brake import backoff
from .caps import (
    DAY,
    MONTH,
    billed_until,
    cents,
    check as check_caps,
    holding,
    least_cost,
    nearest_miss,
    spent_since,
)
from .hello import HelloDimension
from .input import (
    AcquireResult,
    HostFacts,
    HostMark,
    HostState,
    Input,
    PoolInput,
    ReleaseResult,
    Waiting,
)
from .millis import (
    DAY_NS,
    HOUR_NS,
    MINUTE_NS,
    Millis,
    NS_PER_MS,
    SECOND_NS,
    saturating_add,
)
from .ordered import OrderedMap, map_eq, set_contains, set_insert, set_remove
from .record import Phase, Record, StoredExec, StoredOffer
from .records import (
    Brake,
    Cooldown,
    CooldownReason,
    Go,
    OLDEST,
    OfferCooldown,
    Records,
    TIMES_FROM,
    VERSION,
)
from .records_json import RecordsError, decode_records, encode_records
from .settings import (
    ACQUIRE_RETRY,
    BOOT_FAIL_COOLDOWN_MAX,
    BOOT_FAIL_RESET_AFTER,
    BOOT_FAIL_TRIP_AFTER,
    BOOT_TIMEOUT,
    Blocked,
    Health,
    LaunchMode,
    OFFER_COOLDOWN,
    ProviderSettings,
    QUOTA_BACKOFF,
    SIZE_TOLERANCE_PERCENT,
    Settings,
    unnamed_provider,
)
from .state import AcquirePlan, Action, PlanLine, State
from .finish import Stepped
from .step import launchable, step
from .verify import Verdict, verify_hello
