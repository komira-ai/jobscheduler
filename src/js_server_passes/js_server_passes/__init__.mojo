"""`js_server_passes`: the passes of the job tables that the job-service
conformance suite needs, in Mojo (docs/design/mojo-jobscheduler.md, steps J28 and J29).

The port of crates/js-lease-server's `job_retry.rs` (whether an attempt that
ended is followed by another, and the commit that settles it: `end_or_retry`),
the first way of `job_loss.rs` (`lose_absent`, a host the provider reads absent,
with the brake on mass absence) and `job_alloc.rs` (`free_allocation`, the one
way an allocation is freed, with `answer_retired` and `cancel_and_free`, and the usage
history row it writes beside the free), each pass telling its counts to a `PassMetrics`.

The modules: `alloc_history` (`history`, `HistoryBeside`: the usage history row a free
writes), `retry` (`Next`, `Settled`, `attempt_end`, `host_refused`, `next`,
`retry`, `end_or_retry`), `alloc` (`Freed`, `free_allocation`, `answer_retired`,
`cancel_and_free`, `lose_on_absent`, `reason_of`) and `loss` (`Seen`, `RowRead`, `HostObserver`, `AbsentPass`,
`brakes`, `lose_absent`, `lose_each`) and `loss_more` (`lose_unlisted`, `lose_silent`,
`settle_absent`, `Settlement`), `metrics` (`PassMetrics`, the sink the passes count into,
with `RetryOutcome` and `StreakChange`), `limits` (`JobLimits`), `expiry` (`deadline`, `due`, `expire`, `Deadline`, `Expired`), `history_trim` (`HistoryTrim`, the prune of the usage history) and `start` (`start_of`, the
start a host is sent for a placement, with `Unsendable`, `StartClasses` and `BeatContext`). The root
re-exports them. `testing` holds the rigs the tests of the passes share and is not
re-exported.

The modules `caps` (what a host's hello says its agent can do: `reports_*`, `reported_*`, `state_of`),
`host_starts` (the start streak of a host and when it may be offered: `after`, `admit`, `wait`, `tell`),
`orphans` (the jobs a host lists that the store holds no record of, and the guard: `held`, `judge`), `rank` (the
machine provider a host is of and where its platform lists it: `order_of`, `rank`, `static_then`), `sizes` (the
teaching of the ended jobs a start begins: `begin`, `Sizes`, `Taught`) and `taint_skips` (the line said once for a
tainted host a pass skips: `TaintSkips`) are re-exported alike.

`admission` (`JobAdmission`, `PoolAdmit`, `Launching`, `provider_view`, `registered`, `row_host`: whether anything could ever serve a
submitted job, over the registry's hosts, the `node/` rows and the launching providers), `catalogs` (`Catalogs`, `Cached`: the providers'
catalogs, read from a cache) and `node_rows` (`Seen`, `read`: the hosts the job store knows by their rows; the root has them as `RowSeen` and `read_rows`, as `Seen` is the name
of `loss`) are re-exported alike.

`job_pass` (`run_pass`, `Passed`, `SilenceFloor`, `RowsObserver`, `PassServer`: the job pass of the tick, with its duty names `JOB_PASS` and
`FEED_TRIM`) and `store_health` (`Pass`, `FailureKind`: how the pass went, as far as the store is concerned) are re-exported alike; `beat` (a host's hello and heartbeat over the job
tables) is used by its module path.

`held_refusal` (`held_or_end`, `named`, `requeues_by_design`: a start a host refused as held, for capacity, for a bundle or for an
input provider's wait sends the job back to the queue) and `whole_host` (`serve`, `expire_prepares`, `Beat`: the prepare of a
whole-host job on its host; the root re-exports `expire_prepares` and `HostTaints`, `serve` and `Beat` are used by their module path).

`per_job` (`serve`, here re-exported as `serve_jobs`, `commands_now`, `stops_for`, `starts_for`, `exclusive_of`, `JobReply`,
`RowState`: the per-job half of a heartbeat: the listing committed, the retired ids answered, confirmed containers freed, then the stops and
starts), `per_job_listing` (`commit_listing`, `unknown_of`, `Reported`: how a listing is read and judged) and `per_job_result` (`end_of`,
`commit_result`, `NO_EXIT_CODE`: the end a listed result records) are re-exported alike.

The public API takes and returns owned values only; no pointers.
"""

from .admission import (
    JobAdmission,
    Launching,
    PoolAdmit,
    provider_view,
    registered,
    row_host,
)
from .alloc import (
    Freed,
    answer_retired,
    attempt_over,
    cancel_and_free,
    free_allocation,
    lose_on_absent,
    reason_of,
)
from .alloc_history import HistoryBeside, booked_of, history
from .caps import (
    reported_mount_providers,
    reported_os,
    reported_vm_images,
    reported_xcodes,
    reports_dispatch_poll,
    reports_egress_target,
    reports_held_beat,
    reports_host_jobs,
    reports_layered_rootfs,
    reports_load_admission,
    reports_silence_bound,
    reports_start_fence,
    reports_vm_mounts,
    state_of,
)
from .held_refusal import (
    BUNDLE_PENDING_BAR_NS,
    HELD_BAR_NS,
    INPUT_BAR_NS,
    MAX_HELD_REQUEUES,
    MAX_INPUT_REQUEUES,
    held_or_end,
    named,
    provider_wait,
    requeues_by_design,
)
from .catalogs import Cached, Catalogs
from .history_trim import HISTORY_PAGE, HISTORY_PAGES, HistoryTrim
from .job_pass import FEED_TRIM, JOB_PASS, PassServer, Passed, RowsObserver, SilenceFloor
from .job_pass import run as run_pass
from .host_starts import (
    Admit,
    FIRST_PROBE_NS,
    HELD_BACK_AFTER,
    LONGEST_PROBE_NS,
    StartSign,
    admit,
    after,
    tell,
    wait,
)
from .limits import DEFAULT_SILENCE_LIMIT_NS, JobLimits
from .expiry import Deadline, Expired, deadline, due, expire
from .loss import (
    AbsentPass,
    HostObserver,
    RowRead,
    Seen,
    brakes,
    lose_absent,
    lose_each,
)
from .loss_more import Settlement, live, lose_silent, lose_unlisted, settle_absent
from .metrics import (
    OrphanTold,
    PassMetrics,
    RefusedStart,
    RetryOutcome,
    StartedJob,
    StreakChange,
    StreakTold,
)
from .node_rows import Seen as RowSeen
from .node_rows import read as read_rows
from .orphans import HeldOrphans, Judged, Listing, held, judge
from .per_job import (
    JobReply,
    RowState,
    commands_now,
    exclusive_of,
    starts_for,
    stops_for,
)
from .per_job import serve as serve_jobs
from .per_job_listing import Reported, commit_listing, unknown_of
from .per_job_result import NO_EXIT_CODE, commit_result, end_of
from .place import (
    PassJobs,
    PlaceServer,
    PlacementPass,
    PlacerSeen,
    PassSink,
    Tainted,
    note_inserted,
    pass_over_queue,
    place_jobs,
    place_jobs_if_changed,
    whole_rules,
)
from .rank import (
    RankConfig,
    RankPlatform,
    RankPool,
    RankProvider,
    order_of,
    rank,
    static_provider,
    static_then,
)
from .retry import (
    Next,
    Settled,
    attempt_end,
    end_or_retry,
    host_refused,
    next,
    retry,
)
from .sizes import FIRST_PAUSE, LOAD_TRIES, Pause, Sizes, Stopper, Taught, begin
from .rows import (
    HostSeen,
    Offered,
    Offerer,
    RowsError,
    RowsRead,
    booked_capacity,
    capacity_of,
    open_to_jobs,
)
from .store_health import FailureKind, Pass
from .start import (
    BeatContext,
    LogGrants,
    NoLogs,
    StartClasses,
    Unsendable,
    runs_natively,
    sizing_of,
    start_of,
)
from .taint_skips import TaintSkips
from .whole_host import HostTaints, expire_prepares
