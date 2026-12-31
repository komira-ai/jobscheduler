# =============================================================================
# retention_support.mojo: the helpers that the checks of retention, retire and
# rows share.
#
# The port of the private helpers of crates/js-jobs/src/suite/retention.rs
# (`stored`, `now`, `injected`, `WEEK`, `SECOND`) and of what `assert_eq!` of a
# `Result` does there: a call that Rust compares as `Ok(..)` or `Err(..)` is
# run through a wrapper here that answers a `Tried` (the value or the
# `JobStoreError` the call raised), which the check compares.
#
# Differences from the Rust code:
# - A `Duration` is a `UInt64` of nanoseconds (`WEEK_NS`, `SECOND_NS`).
# - A Rust `Result<T, JobStoreError>` is a `Tried[T]`; the `.expect("..")` of a
#   call that must succeed is a function that raises an `Error` whose text is
#   `<check name>: <what>: <the error>`.
# - `now` and `injected` are the ones of common_marks.mojo and
#   common_whole.mojo; they are not repeated here.
# =============================================================================

from js_jobs.error import JobStoreError
from js_jobs.ids import IdSource
from js_jobs.node import NodeHello, NodeRow, Retire
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.result import JobEnd, Retention
from js_jobs.states import JobState
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import Inserted, JobPage, NewJob
from js_jobs.record import Booked, HostBooking
from js_state import ResumeToken, Store, StoreTime, Txn
from js_types import HostId, JobId

# Seven days, the window of design question 14, in nanoseconds.
comptime WEEK_NS: UInt64 = 604_800_000_000_000

# One second, in nanoseconds.
comptime SECOND_NS: UInt64 = 1_000_000_000


struct Tried[T: Copyable & Movable & Deinitable](Copyable, Movable):
    """What a job store call answered: the value, when it answered one, or the
    `JobStoreError` it raised (Rust's `Result<T, JobStoreError>`). A call that
    reads an optional row answers an ok `Tried` whose `value` is none when
    there is no row."""

    # The answer; none when the call raised, or when it answered no row.
    var value: Optional[Self.T]
    # The error the call raised.
    var error: Optional[JobStoreError]

    def __init__(
        out self, var value: Optional[Self.T], var error: Optional[JobStoreError]
    ):
        """A `Tried` of its two parts."""
        self.value = value^
        self.error = error^

    @staticmethod
    def of(var value: Self.T) -> Self:
        """The answer `value`."""
        return Self(Optional[Self.T](value^), Optional[JobStoreError]())

    @staticmethod
    def nothing() -> Self:
        """An answer of no row."""
        return Self(Optional[Self.T](), Optional[JobStoreError]())

    @staticmethod
    def failed(var error: JobStoreError) -> Self:
        """The call raised `error`."""
        return Self(Optional[Self.T](), Optional[JobStoreError](error^))

    def is_ok(self) -> Bool:
        """Whether the call did not raise."""
        return self.error is None

    def has_value(self) -> Bool:
        """Whether the call answered a value."""
        return self.error is None and self.value is not None

    def failed_with(self, want: JobStoreError) -> Bool:
        """Whether the call raised exactly `want`."""
        return err_is(self.error, want)

    def show(self) -> String:
        """`Ok` or `Err(<the error's text>)`, for a failure message."""
        return err_show(self.error)


def err_is(got: Optional[JobStoreError], want: JobStoreError) -> Bool:
    """Whether `got` holds the error `want`."""
    if got is None:
        return False
    return got.value() == want


def err_show(got: Optional[JobStoreError]) -> String:
    """`Ok` when `got` holds no error, else `Err(<its text>)`."""
    if got is None:
        return String("Ok")
    return String("Err(") + String(got.value()) + ")"


def opt_eq[
    T: Equatable & Copyable & Movable & Deinitable
](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether both optionals are none or both hold equal values."""
    if a is None and b is None:
        return True
    if a is None or b is None:
        return False
    return a.value() == b.value()


def ids_equal(a: List[JobId], b: List[JobId]) -> Bool:
    """Whether both lists hold the same ids in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def ids_ok(got: Tried[List[JobId]], want: List[JobId]) -> Bool:
    """Whether the call answered exactly the ids `want`."""
    return got.has_value() and ids_equal(got.value.value(), want)


def bytes_of(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def padded(n: Int, width: Int) -> String:
    """`n` in decimal, padded on the left with zeros to `width` digits
    (Rust's `{n:0width$}`)."""
    var text = String(n)
    while text.byte_length() < width:
        var joined = String("0") + text
        text = joined^
    return text^


def window(window_ns: UInt64, name: String) raises -> Retention:
    """The retention of `window_ns`; the check fails when it is refused."""
    try:
        return Retention.new(window_ns)
    except e:
        raise Error(name + ": a window: " + String(e))


def read_job[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId, name: String) raises -> Optional[JobRecord]:
    """The job `id` as stored, if there is one (Rust's
    `get_job(..).expect("reads")`)."""
    try:
        return jobs.get_job(id)
    except e:
        raise Error(name + ": reads: " + String(e))


def stored[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId, name: String) raises -> JobRecord:
    """The job `id` as stored; it must be present (Rust's `stored`)."""
    var job = read_job(jobs, id, name)
    if job is None:
        raise Error(name + ": present")
    return job.take()


def read_allocation[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId, name: String) raises -> Optional[AllocationRecord]:
    """The allocation of the job `id` as stored, if there is one."""
    try:
        return jobs.get_allocation(id)
    except e:
        raise Error(name + ": reads: " + String(e))


def ended_job[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId, end: JobEnd, name: String) raises -> JobRecord:
    """The job `id` after `end_job` with `end` (Rust's `.expect("ends")`)."""
    try:
        return jobs.end_job(id, end)
    except e:
        raise Error(name + ": ends: " + String(e))


def moved_job[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    id: JobId,
    expected: JobState,
    next: JobState,
    name: String,
) raises -> JobRecord:
    """The job `id` after `transition` from `expected` to `next`."""
    try:
        return jobs.transition(id, expected, next)
    except e:
        raise Error(name + ": moves: " + String(e))


def raise_txn[
    S: Store, I: IdSource
](jobs: JobStore[S, I], boot: StoreTime, name: String) raises -> Txn:
    """The transaction `raise_deadlines_at_boot` builds from an empty one
    (Rust's `.expect("reads every job")`)."""
    try:
        return jobs.raise_deadlines_at_boot(Txn(), boot)
    except e:
        raise Error(name + ": reads every job: " + String(e))


def try_end[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId, end: JobEnd) -> Tried[JobRecord]:
    """What `end_job` answered."""
    try:
        return Tried[JobRecord].of(jobs.end_job(id, end))
    except e:
        return Tried[JobRecord].failed(e.copy())


def try_transition[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], id: JobId, expected: JobState, next: JobState
) -> Tried[JobRecord]:
    """What `transition` answered."""
    try:
        return Tried[JobRecord].of(jobs.transition(id, expected, next))
    except e:
        return Tried[JobRecord].failed(e.copy())


def try_tick[S: Store, I: IdSource](jobs: JobStore[S, I]) -> Tried[List[JobId]]:
    """What `tick` answered."""
    try:
        return Tried[List[JobId]].of(jobs.tick())
    except e:
        return Tried[List[JobId]].failed(e.copy())


def try_swept[
    S: Store, I: IdSource
](jobs: JobStore[S, I], ids: List[JobId]) -> Tried[List[JobId]]:
    """What `delete_swept` answered."""
    try:
        return Tried[List[JobId]].of(jobs.delete_swept(ids))
    except e:
        return Tried[List[JobId]].failed(e.copy())


def try_boot[S: Store, I: IdSource](jobs: JobStore[S, I], boot: StoreTime) -> Tried[Int]:
    """What `raise_at_boot` answered."""
    try:
        return Tried[Int].of(jobs.raise_at_boot(boot))
    except e:
        return Tried[Int].failed(e.copy())


def try_raise[
    S: Store, I: IdSource
](jobs: JobStore[S, I], boot: StoreTime) -> Tried[Txn]:
    """What `raise_deadlines_at_boot` answered from an empty transaction."""
    try:
        return Tried[Txn].of(jobs.raise_deadlines_at_boot(Txn(), boot))
    except e:
        return Tried[Txn].failed(e.copy())


def try_get[S: Store, I: IdSource](jobs: JobStore[S, I], id: JobId) -> Tried[JobRecord]:
    """What `get_job` answered: no value when there is no such job."""
    try:
        var job = jobs.get_job(id)
        return Tried[JobRecord](job^, Optional[JobStoreError]())
    except e:
        return Tried[JobRecord].failed(e.copy())


def try_allocation[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) -> Tried[AllocationRecord]:
    """What `get_allocation` answered: no value when there is none."""
    try:
        var allocation = jobs.get_allocation(id)
        return Tried[AllocationRecord](allocation^, Optional[JobStoreError]())
    except e:
        return Tried[AllocationRecord].failed(e.copy())


def try_list[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    state: Optional[JobState],
    resume: Optional[ResumeToken],
    limit: Int,
) -> Tried[JobPage]:
    """What `list_jobs` answered."""
    try:
        return Tried[JobPage].of(jobs.list_jobs(state, resume, limit))
    except e:
        return Tried[JobPage].failed(e.copy())


def try_insert[
    S: Store, I: IdSource
](jobs: JobStore[S, I], job: NewJob) -> Tried[Inserted]:
    """What `insert_queued` answered."""
    try:
        return Tried[Inserted].of(jobs.insert_queued(job))
    except e:
        return Tried[Inserted].failed(e.copy())


def try_booked[
    S: Store, I: IdSource
](jobs: JobStore[S, I], host: HostId) -> Tried[HostBooking]:
    """What `booked_on` answered."""
    try:
        return Tried[HostBooking].of(jobs.booked_on(host))
    except e:
        return Tried[HostBooking].failed(e.copy())


def try_hello_in_pool[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    host: HostId,
    hello: NodeHello,
    cap: Int,
    grace_ns: UInt64,
) -> Tried[NodeRow]:
    """What `hello_node_in_pool` answered."""
    try:
        return Tried[NodeRow].of(jobs.hello_node_in_pool(host, hello, cap, grace_ns))
    except e:
        return Tried[NodeRow].failed(e.copy())


def try_retire[
    S: Store, I: IdSource
](jobs: JobStore[S, I], host: HostId, grace_ns: UInt64) -> Tried[Retire]:
    """What `retire_node` answered."""
    try:
        return Tried[Retire].of(jobs.retire_node(host, grace_ns))
    except e:
        return Tried[Retire].failed(e.copy())


def ask_cancel[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId, name: String) raises:
    """Records the request to cancel `id` (Rust's `.expect("an intent")`)."""
    try:
        _ = jobs.request_cancel(id)
    except e:
        raise Error(name + ": an intent: " + String(e))


def place_on[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], id: JobId, on: HostId, booked: Booked, name: String
) raises:
    """Places the queued job `id` on `on` (Rust's `.expect("placed")`)."""
    try:
        _ = jobs.place(id, on.copy(), booked)
    except e:
        raise Error(name + ": placed: " + String(e))
