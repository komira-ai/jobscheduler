"""`js_server_metrics`: what the server's `/metrics` counts, in Mojo (docs/design/mojo-jobscheduler.md, step J32).

The port of the `Recorder` and the `MetricsSink` calls of `crates/js-lease-server/src/metrics.rs` and of the
text helpers, the histograms, the process figures, the server's own work and the build of its `metrics/`
directory. The package sits low (`js_types` and komira only), so the job service, the agent service, the
scaler's shell, the callback delivery and the server's passes can each count into a `Recorder` without
depending on the server. The snapshot of the scrape, the families written from it and the route are in
`js_server`.
"""

from .build import Build, UNKNOWN_COMMIT, write_build
from .histogram import (
    Bound,
    Histogram,
    job_pass_bounds,
    job_start_bounds,
    queue_wait_bounds,
    request_bounds,
    submit_phase_bounds,
)
from .kinds import (
    AgentRoute,
    MemoryEnd,
    PlacedClass,
    PlacementPass,
    RetryOutcome,
    StreakChange,
    SubmitPhase,
    TablesFrom,
)
from .process import PROCFS, Process, Reading, Span, USER_HZ, parse_u64, same_reading, write_process
from .recorder import CODE_LABEL_MAX, Recorder, code_label
from .tally import TALLY_KEYS, Tally
from .text import counter, decimal, family, label, pair, sample, seconds_ns, seconds_parts, seconds_us
from .work import HeadHoldBucket, HeadHolds, StoreTally, Work, write_work
