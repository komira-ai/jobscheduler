# =============================================================================
# callback_record.mojo: the row `callback/<job id>`: the delivery of one job's
# callback, and how a claim, an answer and a boot move it.
#
# The port of `CallbackRecord` and `wait_after` of
# crates/js-jobs/src/callback.rs. The types it uses are in callback.mojo.
#
# Differences from the Rust code:
#   - `claimed` returns a `ClaimedRow` (the row and the claim it made, if any)
#     where Rust returns a tuple.
#   - Rust's by-value methods (`claimed`, `answered`, and the private
#     `finished`) take `var self` (`finished` is the free function
#     `_finished`); struct update is written as a change of fields.
#   - Times are `StoreTime`; spans are `UInt64` nanoseconds (`wait_after_ns`).
#   - `pub(crate)` items are public, for the store and the codec.
# =============================================================================

from js_state import StoreTime
from js_types import CallbackAnswer, FailureClass, JobId, SigningKey

from ._eq import _opt_eq
from ._time import sat_mul
from .callback import (
    CALLBACK_CLAIM_LEASE_NS,
    FIRST_CALLBACK_WAIT_NS,
    LONGEST_CALLBACK_WAIT_NS,
    CallbackClaim,
    CallbackState,
    CallbackStatus,
    Held,
    JobCallback,
    deadline_of_ns,
)
from .codec.core import Carried
from .ids import InstanceId


def wait_after_ns(tries: UInt32) -> UInt64:
    """The wait before the try after the `tries`-th failed one, in nanoseconds:
    `FIRST_CALLBACK_WAIT_NS`, doubling with each try, never above
    `LONGEST_CALLBACK_WAIT_NS`. The exponent is capped, so no count of tries
    overflows it."""
    var doublings = UInt64(0)
    if tries > 1:
        doublings = UInt64(tries - 1)
    if doublings > 16:
        doublings = 16
    var wait = sat_mul(FIRST_CALLBACK_WAIT_NS, UInt64(1) << doublings)
    if wait > LONGEST_CALLBACK_WAIT_NS:
        return LONGEST_CALLBACK_WAIT_NS
    return wait


@fieldwise_init
struct CallbackRecord(Copyable, Equatable, Movable):
    """The row `callback/<job id>`: the delivery of one job's callback."""

    # The job the callback is for.
    var job: JobId
    # Where the call goes.
    var url: String
    # The key each call is signed with, until the delivery reaches a final
    # state.
    var key: Optional[SigningKey]
    # The call's `webhook-id`, minted at submit.
    var webhook_id: String
    # The deadline the job asked for, in seconds from its end.
    var deadline_seconds: Optional[UInt32]
    # Where the delivery stands.
    var state: CallbackState
    # How many calls were tried (claimed).
    var tries: UInt32
    # When the next call is due, while it is pending.
    var next_try_at: Optional[StoreTime]
    # Until when the server keeps trying, once the job has ended.
    var deadline_at: Optional[StoreTime]
    # When the last call was tried.
    var last_try_at: Optional[StoreTime]
    # The class of the last failed try.
    var last_failure: Optional[FailureClass]
    # When the receiver answered 2xx.
    var delivered_at: Optional[StoreTime]
    # The instance whose claim holds the row, while one does.
    var claimed_by: Optional[InstanceId]
    # Until when that claim holds it.
    var claim_until: Optional[StoreTime]
    # The fields of a later build, carried into the next write.
    var carried: Carried

    @staticmethod
    def armed(
        var job: JobId,
        callback: JobCallback,
        var key: SigningKey,
        var webhook_id: String,
    ) -> CallbackRecord:
        """The armed row of `callback`, for the job `job`, whose key is `key`,
        with the minted `webhook_id`: nothing is due until the job ends."""
        return CallbackRecord(
            job=job^,
            url=callback.url,
            key=Optional[SigningKey](key^),
            webhook_id=webhook_id^,
            deadline_seconds=callback.deadline_seconds.copy(),
            state=CallbackState.Armed,
            tries=0,
            next_try_at=Optional[StoreTime](),
            deadline_at=Optional[StoreTime](),
            last_try_at=Optional[StoreTime](),
            last_failure=Optional[FailureClass](),
            delivered_at=Optional[StoreTime](),
            claimed_by=Optional[InstanceId](),
            claim_until=Optional[StoreTime](),
            carried=Carried(),
        )

    def due(
        self, now: StoreTime, retention_ends: StoreTime
    ) -> Optional[CallbackRecord]:
        """This row made due by its job's end at `now`: the first call due at
        once, and the deadline the job's end plus the one asked for, cut to
        `retention_ends`. Nothing when it is not armed: a job ends once, so only
        its first end makes the row due."""
        var deadline = now.saturating_add(deadline_of_ns(self.deadline_seconds))
        if retention_ends < deadline:
            deadline = retention_ends
        if self.state != CallbackState.Armed:
            return Optional[CallbackRecord]()
        var row = self.copy()
        row.state = CallbackState.Pending
        row.next_try_at = Optional[StoreTime](now)
        row.deadline_at = Optional[StoreTime](deadline)
        return Optional[CallbackRecord](row^)

    def due_at(self) -> Optional[StoreTime]:
        """When the row may next be claimed: the end of the claim that holds
        it, else its next try. Nothing when it is not pending."""
        if self.state != CallbackState.Pending:
            return Optional[StoreTime]()
        if self.claim_until:
            return Optional[StoreTime](self.claim_until.value())
        if self.next_try_at:
            return Optional[StoreTime](self.next_try_at.value())
        return Optional[StoreTime](StoreTime.ZERO)

    def claimable(self, now: StoreTime) -> Bool:
        """Whether a claim at `now` may take the row: it is pending and due,
        and no claim holds it."""
        var at = self.due_at()
        if not at:
            return False
        return at.value() <= now

    def _past_deadline(self, now: StoreTime) -> Bool:
        """Whether the row's deadline is at or before `now`."""
        if not self.deadline_at:
            return False
        return self.deadline_at.value() <= now

    def claimed(var self, by: InstanceId, now: StoreTime) -> ClaimedRow:
        """What a claim by `by` at `now` makes of this claimable row: expired
        when its deadline has passed (nothing is sent), else held by `by` for
        `CALLBACK_CLAIM_LEASE_NS`, with one more try counted at `now`. The claim
        it makes, when it makes one, is returned beside."""
        if self._past_deadline(now):
            return ClaimedRow(
                record=_finished(self^, CallbackState.Expired),
                claim=Optional[CallbackClaim](),
            )
        if not self.key:
            # A pending row always holds its key; one without it has nothing
            # to sign with.
            return ClaimedRow(
                record=_finished(self^, CallbackState.Expired),
                claim=Optional[CallbackClaim](),
            )
        var tries = self.tries
        if tries < UInt32.MAX:
            tries += 1
        var claim = CallbackClaim(
            job=self.job.copy(),
            url=self.url,
            key=self.key.value().copy(),
            webhook_id=self.webhook_id,
            held=Held(by=by.copy(), tries=tries),
        )
        self.tries = tries
        self.last_try_at = Optional[StoreTime](now)
        self.claimed_by = Optional[InstanceId](by.copy())
        self.claim_until = Optional[StoreTime](
            now.saturating_add(CALLBACK_CLAIM_LEASE_NS)
        )
        return ClaimedRow(record=self^, claim=Optional[CallbackClaim](claim^))

    def holds(self, held: Held) -> Bool:
        """Whether `held` is the claim this row holds now."""
        if self.state != CallbackState.Pending:
            return False
        if not self.claimed_by:
            return False
        return self.claimed_by.value() == held.by and self.tries == held.tries

    def answered(var self, answer: CallbackAnswer, now: StoreTime) -> CallbackRecord:
        """This row with `answer` to the try its claim made, recorded at `now`:
        delivered on a 2xx, abandoned on a 410, and on a failure its class kept
        and the next try due after `wait_after_ns` the tries so far, but no
        later than the deadline. A failure at or past the deadline expires it."""
        if answer.is_delivered():
            var row = _finished(self^, CallbackState.Delivered)
            row.delivered_at = Optional[StoreTime](now)
            return row^
        if answer.is_abandoned():
            return _finished(self^, CallbackState.Abandoned)
        self.last_failure = Optional[FailureClass](answer.value)
        if self._past_deadline(now):
            return _finished(self^, CallbackState.Expired)
        var next = now.saturating_add(wait_after_ns(self.tries))
        if self.deadline_at is not None and self.deadline_at.value() < next:
            next = self.deadline_at.value()
        self.next_try_at = Optional[StoreTime](next)
        self.claimed_by = Optional[InstanceId]()
        self.claim_until = Optional[StoreTime]()
        return self^

    def raised_at_boot(self, floor: StoreTime) -> Optional[CallbackRecord]:
        """This row with its deadline raised to `floor` (a boot plus its
        grace), when it is pending and its deadline is earlier: an outage of the
        server expires no callback. Nothing when nothing changes."""
        if self.state != CallbackState.Pending:
            return Optional[CallbackRecord]()
        if not self.deadline_at or not (self.deadline_at.value() < floor):
            return Optional[CallbackRecord]()
        var row = self.copy()
        row.deadline_at = Optional[StoreTime](floor)
        return Optional[CallbackRecord](row^)

    def status(self) -> CallbackStatus:
        """Where the delivery stands, as `CallbackStatus` tells it."""
        return CallbackStatus(
            state=self.state,
            tries=self.tries,
            last_try_at=self.last_try_at.copy(),
            last_failure=self.last_failure.copy(),
            delivered_at=self.delivered_at.copy(),
            deadline_at=self.deadline_at.copy(),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.job == other.job
            and self.url == other.url
            and _opt_eq(self.key, other.key)
            and self.webhook_id == other.webhook_id
            and _opt_eq(self.deadline_seconds, other.deadline_seconds)
            and self.state == other.state
            and self.tries == other.tries
            and _opt_eq(self.next_try_at, other.next_try_at)
            and _opt_eq(self.deadline_at, other.deadline_at)
            and _opt_eq(self.last_try_at, other.last_try_at)
            and _opt_eq(self.last_failure, other.last_failure)
            and _opt_eq(self.delivered_at, other.delivered_at)
            and _opt_eq(self.claimed_by, other.claimed_by)
            and _opt_eq(self.claim_until, other.claim_until)
            and self.carried == other.carried
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct ClaimedRow(Copyable, Movable):
    """What `CallbackRecord.claimed` makes: the row after the claim, and the
    claim when one was made (none when the row expired instead)."""

    # The row after the claim.
    var record: CallbackRecord
    # The claim it made, if any.
    var claim: Optional[CallbackClaim]


def _finished(var row: CallbackRecord, state: CallbackState) -> CallbackRecord:
    """`row` with the delivery at the final state `state`: its key erased,
    nothing more due and no claim held."""
    row.state = state
    row.key = Optional[SigningKey]()
    row.next_try_at = Optional[StoreTime]()
    row.claimed_by = Optional[InstanceId]()
    row.claim_until = Optional[StoreTime]()
    return row^
