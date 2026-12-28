# =============================================================================
# retry.mojo: a job's retry policy and the decision it gives at the end of
# each attempt (docs/design/job-retry-and-completion-callback.md, sections 3.1
# to 3.4).
#
# The port of `js_types::retry` (crates/js-types/src/retry.rs).
#
# An attempt is one placement of a job. When an attempt ends, `decide` is
# asked, with the job's `RetryPolicy`, how the attempt ended (`AttemptEnd`,
# one variant per row of the design's table in section 3.3), the attempt's
# number and the job's id, whether another attempt follows (`Decision.Retry`,
# with the wait before it) or the job ends (`Decision.End`). The decision is
# pure: it reads no clock and draws no random number, so a simulation replays
# it.
#
# Only a start failure for a cause of the host and a lost host retry: a lost
# host, a start timeout, an input the host could not read, and an agent's
# refusal with a code that is not the job's own fault. A refusal code this
# package does not know is the host's. Every other end (the job's own exit,
# limit or input failure, the pool's bound on waiting, the whole-host bound, a
# cancel) ends the job as far as the policy goes. A kill at the job's own
# memory limit (`AttemptEnd.Memory`) is one the server runs again outside the
# policy, with a larger booking and a bound of its own; the policy never
# retries it. A job the kernel ended for its host's memory
# (`AttemptEnd.HostMemory`) is run again outside the policy too, at once and
# however often; the policy never retries it either.
#
# The wait before attempt `n + 1` is
# `min(max, initial * 2^min(n - 1, 12) * (1 + j))`, with `initial` and `max`
# the policy's effective waits and the jitter `j` in `[0, 0.1)` taken from
# SHA-256 of the job's id and `n`, so one job's attempt always waits the same.
#
# Differences from the Rust code: waits are `UInt64` nanoseconds
# (`initial_backoff_ns`, `max_backoff_ns`, `Decision.wait_ns`), and a
# `Decision.Retry` is written `Retry { wait_ns: <n> }` where Rust's `Debug`
# writes the `Duration`.
# =============================================================================

from crypto import sha256

from ._debug import debug_quoted
from .job_id import JobId

# The initial wait when a policy gives none: 10 seconds.
comptime _DEFAULT_INITIAL_BACKOFF_NS: UInt64 = 10_000_000_000

# The least longest wait when a policy gives none: the default is the larger
# of this (300 seconds) and the effective initial wait.
comptime _DEFAULT_MAX_BACKOFF_FLOOR_NS: UInt64 = 300_000_000_000

# Each of the policy's waits is cut to this (an hour), and so is every wait
# `decide` gives.
comptime _BACKOFF_CEILING_NS: UInt64 = 3_600_000_000_000

# The most times the initial wait is doubled, so that the factor stays small.
comptime _MAX_DOUBLINGS: UInt32 = 12

# The tags of `AttemptEnd`, in the order of its variants.
comptime _SUCCEEDED: UInt8 = 0
comptime _EXITED: UInt8 = 1
comptime _WALL_LIMIT: UInt8 = 2
comptime _MEMORY: UInt8 = 3
comptime _HOST_MEMORY: UInt8 = 4
comptime _INPUT_FAILED: UInt8 = 5
comptime _HOST_LOST: UInt8 = 6
comptime _START_TIMEOUT: UInt8 = 7
comptime _INPUT_UNAVAILABLE: UInt8 = 8
comptime _AGENT_REFUSED: UInt8 = 9
comptime _NO_CAPACITY: UInt8 = 10
comptime _EXCLUSIVE_NOT_READY: UInt8 = 11
comptime _CANCELLED: UInt8 = 12

# The tags of `Decision`.
comptime _RETRY: UInt8 = 0
comptime _END: UInt8 = 1

# How many codes `_job_fault_refusals` lists.
comptime _JOB_FAULT_REFUSALS_LEN: Int = 18


@fieldwise_init
struct RetryPolicy(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """A job's retry policy: how many attempts it may have, and how long it
    waits between two. Each attempt runs the work again."""

    # The most attempts, the first included. 0 or 1: no retry.
    var max_attempts: UInt32
    # The wait before the second attempt, in nanoseconds. Absent: 10
    # seconds. Cut to an hour.
    var initial_backoff_ns: Optional[UInt64]
    # The longest wait, jitter included, in nanoseconds. Absent: the larger
    # of 5 minutes and the initial wait. Cut to an hour.
    var max_backoff_ns: Optional[UInt64]

    def initial_wait(self) -> UInt64:
        """The effective wait before the second attempt, in nanoseconds: the
        policy's initial wait, 10 seconds when it gives none, cut to an hour.
        A longest wait given below it is not valid: the job service refuses
        such a policy at submit."""
        var wait = _DEFAULT_INITIAL_BACKOFF_NS
        if self.initial_backoff_ns:
            wait = self.initial_backoff_ns.value()
        if wait > _BACKOFF_CEILING_NS:
            return _BACKOFF_CEILING_NS
        return wait

    def __eq__(self, other: Self) -> Bool:
        return (
            self.max_attempts == other.max_attempts
            and self.initial_backoff_ns == other.initial_backoff_ns
            and self.max_backoff_ns == other.max_backoff_ns
        )


struct AttemptEnd(Copyable, Movable, Equatable, Writable):
    """How one attempt of a job ended: one variant per row of the table in
    section 3.3 of the design, the two rows of an agent's refusal (a code of
    the host and a code of the job) sharing `AttemptEnd.AgentRefused`, whose
    code tells them apart. Build a variant with the static method of its
    name; ask with its `is_` method."""

    var _tag: UInt8
    # The agent's code, as its refusal gave it; meaningful only for
    # `AgentRefused`, empty otherwise.
    var code: String

    def __init__(out self, tag: UInt8, var code: String):
        self._tag = tag
        self.code = code^

    @staticmethod
    def Succeeded() -> Self:
        """The job exited with code 0."""
        return Self(_SUCCEEDED, String())

    @staticmethod
    def Exited() -> Self:
        """The job exited with a code other than 0."""
        return Self(_EXITED, String())

    @staticmethod
    def WallLimit() -> Self:
        """The job was stopped at its wall limit."""
        return Self(_WALL_LIMIT, String())

    @staticmethod
    def Memory() -> Self:
        """The job was stopped because it passed its memory."""
        return Self(_MEMORY, String())

    @staticmethod
    def HostMemory() -> Self:
        """The kernel ended the job because its host ran short of memory, not
        for a limit of the job's own. The policy never retries it: the job
        service requeues such an attempt outside the policy, a bounded number
        of times."""
        return Self(_HOST_MEMORY, String())

    @staticmethod
    def InputFailed() -> Self:
        """A host path or host port the job named failed while it ran."""
        return Self(_INPUT_FAILED, String())

    @staticmethod
    def HostLost() -> Self:
        """The attempt's host was lost: the provider read it absent, or it
        did not list the job after a hello. The job was placed, starting or
        running."""
        return Self(_HOST_LOST, String())

    @staticmethod
    def StartTimeout() -> Self:
        """The start did not complete within the pool's start timeout."""
        return Self(_START_TIMEOUT, String())

    @staticmethod
    def InputUnavailable() -> Self:
        """An input the job named could not be read on its host."""
        return Self(_INPUT_UNAVAILABLE, String())

    @staticmethod
    def AgentRefused(code: String) -> Self:
        """The host's agent refused the start with `code`, its own code for
        why."""
        return Self(_AGENT_REFUSED, code)

    @staticmethod
    def NoCapacity() -> Self:
        """No capacity came within the pool's maximum queue wait."""
        return Self(_NO_CAPACITY, String())

    @staticmethod
    def ExclusiveNotReady() -> Self:
        """The whole-host prepare failed as many times as the pool allows."""
        return Self(_EXCLUSIVE_NOT_READY, String())

    @staticmethod
    def Cancelled() -> Self:
        """The client cancelled the job."""
        return Self(_CANCELLED, String())

    def is_succeeded(self) -> Bool:
        """Whether this is `Succeeded`."""
        return self._tag == _SUCCEEDED

    def is_exited(self) -> Bool:
        """Whether this is `Exited`."""
        return self._tag == _EXITED

    def is_wall_limit(self) -> Bool:
        """Whether this is `WallLimit`."""
        return self._tag == _WALL_LIMIT

    def is_memory(self) -> Bool:
        """Whether this is `Memory`."""
        return self._tag == _MEMORY

    def is_host_memory(self) -> Bool:
        """Whether this is `HostMemory`."""
        return self._tag == _HOST_MEMORY

    def is_input_failed(self) -> Bool:
        """Whether this is `InputFailed`."""
        return self._tag == _INPUT_FAILED

    def is_host_lost(self) -> Bool:
        """Whether this is `HostLost`."""
        return self._tag == _HOST_LOST

    def is_start_timeout(self) -> Bool:
        """Whether this is `StartTimeout`."""
        return self._tag == _START_TIMEOUT

    def is_input_unavailable(self) -> Bool:
        """Whether this is `InputUnavailable`."""
        return self._tag == _INPUT_UNAVAILABLE

    def is_agent_refused(self) -> Bool:
        """Whether this is `AgentRefused`."""
        return self._tag == _AGENT_REFUSED

    def is_no_capacity(self) -> Bool:
        """Whether this is `NoCapacity`."""
        return self._tag == _NO_CAPACITY

    def is_exclusive_not_ready(self) -> Bool:
        """Whether this is `ExclusiveNotReady`."""
        return self._tag == _EXCLUSIVE_NOT_READY

    def is_cancelled(self) -> Bool:
        """Whether this is `Cancelled`."""
        return self._tag == _CANCELLED

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _AGENT_REFUSED:
            return self.code == other.code
        return True

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name; an agent's refusal also its code, as
        Rust's `Debug` writes it."""
        if self._tag == _SUCCEEDED:
            writer.write("Succeeded")
        elif self._tag == _EXITED:
            writer.write("Exited")
        elif self._tag == _WALL_LIMIT:
            writer.write("WallLimit")
        elif self._tag == _MEMORY:
            writer.write("Memory")
        elif self._tag == _HOST_MEMORY:
            writer.write("HostMemory")
        elif self._tag == _INPUT_FAILED:
            writer.write("InputFailed")
        elif self._tag == _HOST_LOST:
            writer.write("HostLost")
        elif self._tag == _START_TIMEOUT:
            writer.write("StartTimeout")
        elif self._tag == _INPUT_UNAVAILABLE:
            writer.write("InputUnavailable")
        elif self._tag == _AGENT_REFUSED:
            writer.write("AgentRefused { code: ", debug_quoted(self.code), " }")
        elif self._tag == _NO_CAPACITY:
            writer.write("NoCapacity")
        elif self._tag == _EXCLUSIVE_NOT_READY:
            writer.write("ExclusiveNotReady")
        else:
            writer.write("Cancelled")


struct Decision(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What follows an attempt: `Decision.Retry(wait_ns)`, another attempt,
    or `Decision.End()`, the job ends with this attempt."""

    var _tag: UInt8
    # The wait before the next attempt may be placed, in nanoseconds, counted
    # from the end of this one; meaningful only for `Retry`, 0 for `End`.
    var wait_ns: UInt64

    def __init__(out self, tag: UInt8, wait_ns: UInt64):
        self._tag = tag
        self.wait_ns = wait_ns

    @staticmethod
    def Retry(wait_ns: UInt64) -> Self:
        """Another attempt, placeable once `wait_ns` nanoseconds have passed
        from the end of this one."""
        return Self(_RETRY, wait_ns)

    @staticmethod
    def End() -> Self:
        """The job ends with this attempt."""
        return Self(_END, 0)

    def is_retry(self) -> Bool:
        """Whether this is `Retry`."""
        return self._tag == _RETRY

    def is_end(self) -> Bool:
        """Whether this is `End`."""
        return self._tag == _END

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _RETRY:
            return self.wait_ns == other.wait_ns
        return True

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Retry { wait_ns: <n> }` or `End`."""
        if self._tag == _RETRY:
            writer.write("Retry { wait_ns: ", self.wait_ns, " }")
        else:
            writer.write("End")


def _job_fault_refusals() -> List[StaticString]:
    """The agent refusal codes that name the job's own fault: a start refused
    with one of them is refused on every host, so it never retries. They are
    the codes of the agent's refusal list that a bad job gets (its spec,
    image, bundle, program, environment, mounts, files, platform or labels; a
    mount provider's refusal of a request wrong in itself, `provider-refused`,
    but not `provider-failed`, a provider's own state), and those of a host's
    image and bundle trust policy, which refuse the job's own choice of image
    or bundle. Every other code, one this package does not know included, is
    the host's. Kept sorted."""
    return [
        "bundle-denied",
        "bundle-digest-required",
        "bundle-index",
        "bundle-not-allowed",
        "bundle-registry-not-allowed",
        "image-digest-required",
        "image-not-allowed",
        "invalid-bundle",
        "invalid-env",
        "invalid-file",
        "invalid-image",
        "invalid-job",
        "invalid-mount",
        "invalid-program",
        "platform-mismatch",
        "provider-refused",
        "reserved-label",
        "wall-time-not-positive",
    ]


def _is_job_fault(code: String) -> Bool:
    """Whether `code` is one of the job's own fault."""
    var faults = _job_fault_refusals()
    for i in range(len(faults)):
        if String(faults[i]) == code:
            return True
    return False


def _retries(end: AttemptEnd) -> Bool:
    """Whether an attempt that ended as `end` may be followed by another: the
    "Retries?" column of the table in section 3.3 of the design."""
    if (
        end.is_host_lost()
        or end.is_start_timeout()
        or end.is_input_unavailable()
    ):
        return True
    if end.is_agent_refused():
        return not _is_job_fault(end.code)
    return False


def decide(
    policy: RetryPolicy, end: AttemptEnd, attempt: UInt32, job: JobId
) -> Decision:
    """What follows attempt `attempt` (counted from 1; 0 is read as 1, as an
    older record's attempt is) of the job `job`, which ended as `end`, under
    `policy`.

    `Decision.Retry` when `end` is one that retries (see the module header)
    and `attempt` is below `policy.max_attempts`; `Decision.End` otherwise, so
    a `max_attempts` of 0 or 1 allows one attempt. The wait is that of the
    module header: the same for the same job and attempt, and never above an
    hour."""
    var n = attempt
    if n < 1:
        n = 1
    if not _retries(end) or n >= policy.max_attempts:
        return Decision.End()
    return Decision.Retry(_backoff(policy, n, job))


def _backoff(policy: RetryPolicy, attempt: UInt32, job: JobId) -> UInt64:
    """The wait after attempt `attempt` (at least 1) of `job`, under
    `policy`'s effective waits, in nanoseconds. Computed in whole nanoseconds,
    so it is the same on every platform."""
    var initial = policy.initial_wait()
    var max_wait: UInt64
    if policy.max_backoff_ns:
        max_wait = policy.max_backoff_ns.value()
    elif initial > _DEFAULT_MAX_BACKOFF_FLOOR_NS:
        max_wait = initial
    else:
        max_wait = _DEFAULT_MAX_BACKOFF_FLOOR_NS
    if max_wait > _BACKOFF_CEILING_NS:
        max_wait = _BACKOFF_CEILING_NS
    var doublings = attempt - 1
    if doublings > _MAX_DOUBLINGS:
        doublings = _MAX_DOUBLINGS
    # At most 3.6e12 ns times 2^12: about 1.5e16, so neither the factor nor
    # the product with a 64-bit fraction (below 2^64) overflows 128 bits.
    var base = initial.cast[DType.uint128]() * UInt128(1 << Int(doublings))
    var two_to_64 = UInt128(0xFFFFFFFFFFFFFFFF) + UInt128(1)
    var jitter = (
        base
        * _jitter_fraction(job, attempt).cast[DType.uint128]()
        // (UInt128(10) * two_to_64)
    )
    var wait = base + jitter
    var cap = max_wait.cast[DType.uint128]()
    if wait > cap:
        wait = cap
    return wait.cast[DType.uint64]()


def _jitter_fraction(job: JobId, attempt: UInt32) -> UInt64:
    """The jitter's fraction of 2^64: the first 8 bytes, big-endian, of
    SHA-256 of the job id's bytes followed by the attempt as 4 big-endian
    bytes. The fixed width keeps `job-1` with attempt 12 apart from `job-11`
    with attempt 2."""
    var input = List[UInt8]()
    var id = String(job.as_str())
    input.extend(Span(id.as_bytes()))
    input.append(UInt8((attempt >> 24) & 0xFF))
    input.append(UInt8((attempt >> 16) & 0xFF))
    input.append(UInt8((attempt >> 8) & 0xFF))
    input.append(UInt8(attempt & 0xFF))
    var digest = sha256(Span(input))
    var word = UInt64(0)
    for i in range(8):
        word = (word << 8) | UInt64(digest[i])
    return word
