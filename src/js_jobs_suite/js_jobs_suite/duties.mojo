# =============================================================================
# duties.mojo: the periodic duties of the servers over one store
# (`JobStore.claim_duty`): one server runs a duty for a period, and a duty that
# no server is due for is not run.
#
# The port of crates/js-jobs/src/suite/duties.rs.
#
# Differences from the Rust code:
# - Rust's `claim` closure over `&dyn Fn` is `_claim_at`, generic over the job
#   store that claims (the rig's, or the second writer's of `Rig.other`).
# - The racing server of the last case is the hook `Hook.claim_duty`, run
#   before the first server's commit; the hook asserts that it claimed.
# - Durations are `UInt64` nanoseconds; a store time is `StoreTime(ns)`, and the
#   due time the store writes is the big-endian microseconds of the time, as in
#   Rust.
# - A store error where Rust unwraps raises an `Error`; where Rust asserts
#   `is_err` the assertion's message tells whether the call answered.
# =============================================================================

from clock import ManualClock
from js_jobs.ids import IdSource
from js_jobs.store.job_store import JobStore
from js_state import Store
from js_state_conformance import Backend

from .fixtures import secs
from .harness import rig as make_rig
from .hooks import Hook
from .say import check


def _to(clock: ManualClock, second: UInt64):
    """Moves `clock` on to its `second`-th second (a clock never goes back, so
    a later call names a later second)."""
    var target = secs(second)
    var at = clock.now_ns()
    if target > at:
        clock.advance_ns(target - at)


def _claim[
    S: Store, I: IdSource
](jobs: JobStore[S, I], duty: String, period_ns: UInt64) raises -> Bool:
    """Whether `jobs` claimed `duty` for `period_ns`; a store error is a
    failure."""
    try:
        return jobs.claim_duty(duty, period_ns)
    except e:
        raise Error("answers: " + String(e))


def _claim_at[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    clock: ManualClock,
    duty: String,
    second: UInt64,
    period_ns: UInt64,
) raises -> Bool:
    """Moves `clock` to `second`, then claims `duty` through `jobs`."""
    _to(clock, second)
    return _claim(jobs, duty, period_ns)


def a_duty_is_claimed_by_one_server_for_each_period[
    B: Backend
](backend: B) raises:
    """A duty is claimed by the one server that finds it due and advances its
    row: a second server at the same moment, or any time before the period is
    out, is refused; at the period's end a server claims it again; another duty
    is its own row; a period of zero claims every call; a row that is not a
    time is as good as due. Catches a claim that two servers both win, one that
    does not wait out its period, and one that lets a duty's claim stand for
    another's."""
    var name = String("a_duty_is_claimed_by_one_server_for_each_period")
    var rig = make_rig(backend)
    var other = rig.other()
    var period = secs(5)

    check(
        _claim_at(rig.jobs, rig.clock, "expire", 100, period),
        name,
        "nobody claimed a duty never run",
    )
    check(
        not _claim_at(other, rig.clock, "expire", 100, period),
        name,
        "two servers claimed one period",
    )
    check(
        not _claim_at(other, rig.clock, "expire", 104, period),
        name,
        "a duty was claimed before its period was out",
    )
    check(
        _claim_at(other, rig.clock, "expire", 105, period),
        name,
        "a duty due at the end of its period was refused",
    )
    check(
        not _claim_at(rig.jobs, rig.clock, "expire", 105, period),
        name,
        "the period just claimed was claimed again",
    )
    check(
        _claim_at(rig.jobs, rig.clock, "trim", 105, period),
        name,
        "one duty's claim stood for another's",
    )

    check(
        _claim(rig.jobs, "every", 0),
        name,
        "a period of zero did not claim",
    )
    check(
        _claim(other, "every", 0),
        name,
        "a period of zero did not claim every call",
    )

    var odd = List[UInt8]()
    odd.append(1)
    odd.append(2)
    odd.append(3)
    rig.put_raw("periodic/odd", odd^)
    check(
        _claim_at(rig.jobs, rig.clock, "odd", 105, period),
        name,
        "a row that is not a time held the duty",
    )

    # The row is read due by one server and claimed by another before the
    # first commits: the first loses.
    rig.store[].before_next(Hook.claim_duty("race", secs(5)))
    check(
        not _claim_at(rig.jobs, rig.clock, "race", 200, period),
        name,
        "a claim that lost the race to another server won",
    )


def a_failed_claim_is_an_error_and_claims_nothing[B: Backend](backend: B) raises:
    """A claim the store fails is an error and claims nothing: the duty is run
    by no one, and the next call finds it due. So is a claim whose store cannot
    read its clock: it writes no row (a due time stamped from no reading would
    hold the duty from every server). Catches a failed claim taken for a won
    one, and a claim that judges or stamps the row without the store's time."""
    var name = String("a_failed_claim_is_an_error_and_claims_nothing")
    var rig = make_rig(backend)
    _to(rig.clock, 100)
    rig.store[].fail_next()
    var failed = False
    try:
        _ = rig.jobs.claim_duty("expire", secs(5))
    except:
        failed = True
    check(failed, name, "a claim the store failed did not answer an error")
    rig.store[].fail_clock(True)
    var unclocked = False
    try:
        _ = rig.jobs.claim_duty("expire", secs(5))
    except:
        unclocked = True
    check(
        unclocked,
        name,
        "a claim without the store's clock did not answer an error",
    )
    check(
        rig.raw("periodic/expire") is None,
        name,
        "a claim without the store's time wrote the duty's row",
    )
    rig.store[].fail_clock(False)
    check(
        _claim(rig.jobs, "expire", secs(5)),
        name,
        "a failed claim held the duty",
    )


def a_duty_is_due_by_the_store_clock[B: Backend](backend: B) raises:
    """The duty's due time is the store's clock plus the period, and it is
    judged by the store's clock: a claim made when the store's clock reads 100 s
    holds the duty until it reads 105 s, whatever any server's own clock says
    (the claim takes no time from its caller). Catches a due time stamped or
    compared with another clock than the store's."""
    var name = String("a_duty_is_due_by_the_store_clock")
    var rig = make_rig(backend)
    _to(rig.clock, 100)
    var period = secs(5)
    check(
        _claim(rig.jobs, "expire", period),
        name,
        "the first claim of a duty was refused",
    )
    var row = rig.raw("periodic/expire")
    check(row is not None, name, "the claim wrote the row")
    var micros = UInt64(105) * 1_000_000
    var want = List[UInt8]()
    for i in range(8):
        want.append(UInt8((micros >> UInt64(8 * (7 - i))) & 0xFF))
    check(
        row.value().value == want,
        name,
        "the due time is not the store's clock plus the period",
    )
    _to(rig.clock, 104)
    check(
        not _claim(rig.jobs, "expire", period),
        name,
        "claimed before the store's clock reached the due time",
    )
    _to(rig.clock, 105)
    check(
        _claim(rig.jobs, "expire", period),
        name,
        "refused once the store's clock reached the due time",
    )
