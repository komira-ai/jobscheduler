"""`js_server_passes`: the passes of the job tables that the job-service
conformance suite needs, in Mojo (docs/design/mojo-jobscheduler.md, step J28).

The port of crates/js-lease-server's `job_retry.rs` (whether an attempt that
ended is followed by another, and the commit that settles it: `end_or_retry`),
the first way of `job_loss.rs` (`lose_absent`, a host the provider reads absent,
with the brake on mass absence) and `job_alloc.rs` (`free_allocation`, the one
way an allocation is freed), without the metrics (step J32) and without the usage
history rows a free writes beside it. The other passes come with step J29.

The modules: `retry` (`Next`, `Settled`, `attempt_end`, `host_refused`, `next`,
`retry`, `end_or_retry`), `alloc` (`Freed`, `free_allocation`, `lose_on_absent`,
`reason_of`) and `loss` (`Seen`, `RowRead`, `HostObserver`, `AbsentPass`,
`brakes`, `lose_absent`). The root re-exports them.

The public API takes and returns owned values only; no pointers.
"""

from .alloc import Freed, free_allocation, lose_on_absent, reason_of
from .loss import AbsentPass, HostObserver, RowRead, Seen, brakes, lose_absent
from .retry import (
    Next,
    Settled,
    attempt_end,
    end_or_retry,
    host_refused,
    next,
    retry,
)
