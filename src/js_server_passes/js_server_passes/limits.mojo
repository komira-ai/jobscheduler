# =============================================================================
# limits.mojo: the time rules the job pass enforces (design sections 3.2 and
# 6.1), as one value.
#
# The port of `JobLimits` and `DEFAULT_SILENCE_LIMIT` of
# crates/js-lease-server/src/job_expiry.rs: how long a queued job waits for a
# host, how long a placed or starting job has to start, how often a start a
# host refused for capacity sends a job back to the queue and how long the job
# is kept off that host, the limit a silent host's jobs end as lost at, and how
# long an orphan is listed before the server ends it.
#
# Differences from the Rust code:
# - A `Duration` is a `UInt64` of nanoseconds (`_ns` fields); `capacity_requeues`
#   is an `Int`.
# - `JobLimits.of` takes the farm's `js_config.config.JobLimits` (milliseconds)
#   where Rust's takes a pool's `PoolSettings`: the config port holds these
#   limits in one record, silence limit and orphan wait included, so `of` is
#   their conversion to nanoseconds, saturating.
# - `Default` is `JobLimits.default()`; the default orphan wait is
#   `js_config.duration.DEFAULT_MAX_JOB_WALL_MS` (30 days), the value of
#   Rust's `DEFAULT_MAX_JOB_WALL`.
# - The rules that read the limits (`deadline`, `due`, `expire` of
#   `job_expiry.rs`) are in `expiry.mojo`.
# =============================================================================

from js_config.config import JobLimits as ConfigJobLimits
from js_config.duration import DEFAULT_MAX_JOB_WALL_MS

comptime DEFAULT_SILENCE_LIMIT_NS: UInt64 = 30 * 60 * 1_000_000_000
"""The `silence_limit` of a server that sets none: 30 minutes, in nanoseconds.
The server sends it in the welcome of a host whose agent reports
`silence-bound`."""

comptime _NS_PER_MS: UInt64 = 1_000_000


def _ns_of_ms(ms: UInt64) -> UInt64:
    """`ms` milliseconds in nanoseconds, saturating at `UInt64.MAX`."""
    if ms > UInt64.MAX // _NS_PER_MS:
        return UInt64.MAX
    return ms * _NS_PER_MS


struct JobLimits(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How long a pool's jobs may wait: its `max_queue_wait` and its
    `start_timeout`; how a start a host refused for capacity is answered: its
    `capacity_requeues` and `capacity_refusal_bar`; the server's
    `silence_limit`, the limit it sends in the welcome of a host whose agent
    reports `silence-bound`; and `orphan_after`."""

    # How long a queued job waits for a host before it ends as `no-capacity`.
    var max_queue_wait_ns: UInt64
    # How long a placed or starting job has to start before it ends as
    # `start-timeout`.
    var start_timeout_ns: UInt64
    # How many times a start a host refused for capacity sends a job back to
    # the queue; the refusal after that ends it.
    var capacity_requeues: Int
    # How long a job is kept off a host that refused its start for capacity.
    var capacity_refusal_bar_ns: UInt64
    # How long such a host may go unheard before its placed, starting and
    # running jobs end as lost.
    var silence_limit_ns: UInt64
    # How long a host lists a job the store holds no record of before the
    # server ends it: the most any job may run (`--max-job-wall`).
    var orphan_after_ns: UInt64

    def __init__(
        out self,
        *,
        max_queue_wait_ns: UInt64,
        start_timeout_ns: UInt64,
        capacity_requeues: Int,
        capacity_refusal_bar_ns: UInt64,
        silence_limit_ns: UInt64,
        orphan_after_ns: UInt64,
    ):
        """Limits of every field."""
        self.max_queue_wait_ns = max_queue_wait_ns
        self.start_timeout_ns = start_timeout_ns
        self.capacity_requeues = capacity_requeues
        self.capacity_refusal_bar_ns = capacity_refusal_bar_ns
        self.silence_limit_ns = silence_limit_ns
        self.orphan_after_ns = orphan_after_ns

    @staticmethod
    def default() -> Self:
        """The limits of a pool that sets none, on a server that sets no
        `silence_limit`: a queue wait of one hour, a start timeout of fifteen
        minutes, eight capacity requeues, a capacity bar of sixty seconds and
        a silence limit of 30 minutes; an orphan is ended after the default
        `--max-job-wall`."""
        return Self(
            max_queue_wait_ns=3600 * 1_000_000_000,
            start_timeout_ns=900 * 1_000_000_000,
            capacity_requeues=8,
            capacity_refusal_bar_ns=60 * 1_000_000_000,
            silence_limit_ns=DEFAULT_SILENCE_LIMIT_NS,
            orphan_after_ns=_ns_of_ms(DEFAULT_MAX_JOB_WALL_MS),
        )

    @staticmethod
    def of(config: ConfigJobLimits) -> Self:
        """The limits `config` gives, its milliseconds in nanoseconds
        (saturating) and its requeue count capped at `Int.MAX`."""
        var requeues = Int.MAX
        if config.capacity_requeues <= UInt64(Int.MAX):
            requeues = Int(config.capacity_requeues)
        return Self(
            max_queue_wait_ns=_ns_of_ms(config.max_queue_wait_ms),
            start_timeout_ns=_ns_of_ms(config.start_timeout_ms),
            capacity_requeues=requeues,
            capacity_refusal_bar_ns=_ns_of_ms(config.capacity_refusal_bar_ms),
            silence_limit_ns=_ns_of_ms(config.silence_limit_ms),
            orphan_after_ns=_ns_of_ms(config.orphan_after_ms),
        )

    def with_silence_limit(self, silence_limit_ns: UInt64) -> Self:
        """These limits with the server's `silence_limit`."""
        var out = self
        out.silence_limit_ns = silence_limit_ns
        return out

    def with_orphan_after(self, max_job_wall_ns: UInt64) -> Self:
        """The same limits, an orphan ended after `max_job_wall_ns`, the
        server's `--max-job-wall`."""
        var out = self
        out.orphan_after_ns = max_job_wall_ns
        return out

    def __eq__(self, other: Self) -> Bool:
        return (
            self.max_queue_wait_ns == other.max_queue_wait_ns
            and self.start_timeout_ns == other.start_timeout_ns
            and self.capacity_requeues == other.capacity_requeues
            and self.capacity_refusal_bar_ns == other.capacity_refusal_bar_ns
            and self.silence_limit_ns == other.silence_limit_ns
            and self.orphan_after_ns == other.orphan_after_ns
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the limits as `JobLimits { max_queue_wait_ns: .., .. }`."""
        writer.write(
            "JobLimits { max_queue_wait_ns: ",
            self.max_queue_wait_ns,
            ", start_timeout_ns: ",
            self.start_timeout_ns,
            ", capacity_requeues: ",
            self.capacity_requeues,
            ", capacity_refusal_bar_ns: ",
            self.capacity_refusal_bar_ns,
            ", silence_limit_ns: ",
            self.silence_limit_ns,
            ", orphan_after_ns: ",
            self.orphan_after_ns,
            " }",
        )
