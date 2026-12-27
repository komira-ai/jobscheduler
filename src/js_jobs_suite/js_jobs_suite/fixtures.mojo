# =============================================================================
# fixtures.mojo: the records and ids the checks of the job store suite build
# their cases from.
#
# The port of the helpers of crates/js-jobs/src/suite/mod.rs: `job_id`, `host`,
# `digest`, `full_spec`, `attempt_end`, `first_ended`, `policy`, `CALLBACK_URL`,
# `signing_key`, `callback_spec`, `host_spec`, `whole_host_spec`, `output`,
# `series`, `exited`, `cancelled`, `start_body` and `share`; and, of
# crates/js-jobs/src/suite/rows.rs, the golden bytes `BEFORE_NETWORK`.
#
# Differences from the Rust code:
# - `full_spec`, `whole_host_spec`, `digest` and `policy` are the ones of
#   `js_jobs.codec.fixtures` (the codec tests share them); the functions here
#   call them.
# - A fixture that Rust builds with `.expect(..)` aborts here when its input is
#   refused (every input is a literal this file owns), so the fixtures do not
#   raise, except `start_body` and the golden readers, which raise `Error`.
# - A `Duration` is a `UInt64` of nanoseconds; `secs` makes one from seconds.
# - The golden file of Rust is `include_bytes!`; here `golden` reads the file
#   `golden/<name>` of the working directory of the test, which the test's
#   `test_data` maps from crates/js-jobs/tests/golden.
# =============================================================================

from std.os import abort
from std.pathlib import Path

from js_jobs.attempt import Attempt, AttemptRecord, AttemptTrail
from js_jobs.callback import CallbackKey, JobCallback
from js_jobs.codec.core import Carried
from js_jobs.codec.fixtures import digest as _digest
from js_jobs.codec.fixtures import full_spec as _full_spec
from js_jobs.codec.fixtures import policy as _policy
from js_jobs.codec.fixtures import whole_host_spec as _whole_host_spec
from js_jobs._ordered import OrderedSet
from js_jobs.record import Booked, JobSpec
from js_jobs.record_rows import JobRecord
from js_jobs.result import JobEnd, Output, ResourceUsage
from js_jobs.states import (
    AttemptOutcome,
    Isolation,
    ResultReason,
    StartFailure,
)
from js_state import StoreTime
from js_types import CpuSeries, HostId, JobId, RetryPolicy, SigningKey
from js_wire import JobStartSpec
from js_wire.codec import parse_document

# The URL of `callback_spec`'s callback: a reference of the receiver's in its
# path and query.
comptime CALLBACK_URL: StaticString = "https://hooks.example/js-done/ref-1?token=t"


def secs(n: UInt64) -> UInt64:
    """`n` seconds in nanoseconds (Rust's `Duration::from_secs(n)`),
    saturating."""
    if n > UInt64.MAX // 1_000_000_000:
        return UInt64.MAX
    return n * 1_000_000_000


def job_id(text: String) -> JobId:
    """The job id `text`; aborts when it is not one."""
    try:
        return JobId.parse(text)
    except:
        abort("fixtures: a valid job id")


def host(text: String) -> HostId:
    """The host id `text`; aborts when it is not one."""
    try:
        return HostId.new(text)
    except:
        abort("fixtures: a valid host id")


def digest(digit: String) -> String:
    """A digest of 64 hex digits that repeat `digit` (one character)."""
    return _digest(digit)


def full_spec() -> JobSpec:
    """A spec with every field but the callback set to something other than its
    default: a job with a callback writes a `callback/` row and mints its
    `webhook-id`, which the checks of rows and ids that use this spec do not
    count (`callback_spec` is this spec with one)."""
    return _full_spec()


def whole_host_spec() -> JobSpec:
    """`full_spec` asking for the whole host."""
    return _whole_host_spec()


def policy(max_attempts: UInt32) -> RetryPolicy:
    """A retry policy of `max_attempts` attempts, a 5-second first wait and a
    1-minute longest."""
    return _policy(max_attempts)


def attempt_end(
    outcome: AttemptOutcome,
    exit_code: Optional[Int32],
    reason: Optional[ResultReason],
    start_failure: Optional[StartFailure],
) -> AttemptRecord:
    """How an attempt ended, spelled out: `outcome`, with the exit code, the
    result's reason and the start failure given, and no agent's code."""
    return AttemptRecord(
        outcome=outcome,
        exit_code=exit_code.copy(),
        reason=reason.copy(),
        start_failure=start_failure.copy(),
        start_failure_detail=Optional[String](),
        usage=None,
    )


def first_ended(
    before: JobRecord, at: StoreTime, end: AttemptRecord, retried: Bool
) -> AttemptTrail:
    """The attempts of `before`, a job on its first attempt, once that attempt
    ended at `at` as `end` says, `retried` or not: the attempt in the history
    with `before`'s host and times, and the host among those that held one; the
    first attempt with nothing ended when `before` holds no host (it ran
    nowhere)."""
    if before.host is None:
        return AttemptTrail()
    var held = before.host.value().copy()
    if before.placed_at is None:
        abort("first_ended: a job with a host was placed")
    var history = List[Attempt]()
    history.append(
        Attempt(
            number=1,
            host=held.copy(),
            queued_at=before.submitted_at,
            placed_at=before.placed_at.value(),
            started_at=before.started_at.copy(),
            ended_at=at,
            end=end.copy(),
            retried=retried,
            carried=Carried(),
        )
    )
    var hosts = OrderedSet[HostId]()
    _ = hosts.insert(held^)
    return AttemptTrail.from_parts(1, history^, 0, Optional[StoreTime](), hosts^)


def signing_key() -> SigningKey:
    """The signing key of `callback_spec`'s callback."""
    var bytes = List[UInt8]()
    bytes.extend(Span(String("0123456789abcdef0123456789abcdef").as_bytes()))
    try:
        return SigningKey.new(bytes^)
    except:
        abort("fixtures: a signing key")


def callback_spec() -> JobSpec:
    """`full_spec` with a callback to `CALLBACK_URL`, signed with
    `signing_key`, tried for a minute after the job's end."""
    var spec = full_spec()
    spec.callback = Optional[JobCallback](
        JobCallback(
            url=String(CALLBACK_URL),
            key=CallbackKey.Key(signing_key()),
            deadline_seconds=Optional[UInt32](60),
        )
    )
    return spec^


def host_spec() -> JobSpec:
    """`full_spec`, run on the host itself: placing it taints the host."""
    var spec = full_spec()
    spec.constraints.isolation = Isolation.Host
    return spec^


def series() -> CpuSeries:
    """The CPU series `output` carries: two points at 2 s a point."""
    var points = List[UInt16]()
    points.append(16)
    points.append(40)
    var made = CpuSeries.new(2, points^, 3_000_000, False)
    if made is None:
        abort("fixtures: a well-formed series")
    return made.value().copy()


def output() -> Output:
    """What a host reports of a job that stopped: short tails, the resources it
    used and its CPU series."""
    return Output(
        stdout=String("done\n"),
        stderr=String("warning: slow disk\n"),
        truncated=False,
        usage=Optional[ResourceUsage](
            ResourceUsage(
                cpu_time_ns=2_500_000_000,
                peak_memory_bytes=UInt64(64) << 20,
                cpu_throttle=None,
                cpu_pressure_some_ns=None,
                cpu_peak=None,
                peak_swap_bytes=None,
                peak_open_files=None,
            )
        ),
        logs=None,
        cpu_series=Optional[CpuSeries](series()),
        memory_series=None,
    )


def exited(exit_code: Int32) -> JobEnd:
    """An exit with `exit_code` and `output`."""
    return JobEnd.exited(exit_code, output())


def cancelled() -> JobEnd:
    """A cancel with no exit code and no output, as of a job that never ran."""
    return JobEnd.cancelled(Optional[Int32](), Output())


def start_body(job: String, allocation: String) raises -> JobStartSpec:
    """A start body for the job `job` and the allocation `allocation`, as the
    agent protocol reads one: the fields it requires, and every other at its
    default."""
    var text = (
        String('{"job_id":"')
        + job
        + '","allocation_id":"'
        + allocation
        + '","image":"'
        + digest("a")
        + '","booked":{"cpu_millis":2000,"memory_bytes":1073741824},'
        + '"wall_ms":600000}'
    )
    try:
        return JobStartSpec.from_json(parse_document(text))
    except e:
        raise Error("a start body: " + String(e))


def share() -> Booked:
    """The share of a host `Rig.placed` books."""
    return Booked.shape(
        2000, UInt64(1) << 30, UInt64(1) << 32, 1, 0
    )


def golden(name: String) raises -> List[UInt8]:
    """The bytes of the golden file `name` (crates/js-jobs/tests/golden), read
    from `golden/<name>` of the test's working directory, where the test's
    `test_data` puts it. Raises, naming the file, when it is not there."""
    try:
        return Path(String("golden/") + name).read_bytes()
    except e:
        raise Error("golden file golden/" + name + " is not there: " + String(e))


def before_network() raises -> List[UInt8]:
    """A queued job row of format 1 that has none of the network, ports or
    files fields (`BEFORE_NETWORK` of rows.rs): the bytes of
    `job-before-network.bin`."""
    return golden("job-before-network.bin")
