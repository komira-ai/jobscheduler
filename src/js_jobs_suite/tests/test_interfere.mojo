# =============================================================================
# test_interfere.mojo: the store wrapper that fails or races the next commit
# (`Interfere`).
#
# The port of the `tests` module of crates/js-jobs/src/interfere.rs (its eleven
# tests, and one more; `Interfere` is in js_jobs_suite/interfere.mojo).
#
# Differences from the Rust tests:
# - A `Result` that Rust compares whole (`Err(StoreError::Failed(..))`) is the
#   `StoreError` the call raised, compared with `==`.
# - The hook of `the_hook_runs_once_before_the_next_commit` is a `Hook.put`
#   (the hook set is closed): it puts the row `hook`, and the test reads the
#   feed to see that the row came before the commit it ran before, and the
#   version of the row to see that it did not run again.
# - The decider of `a_call_made_while_a_decision_runs_is_noted` holds an
#   `ArcPointer` to the wrapper, as Rust's closure borrows it, and reads the
#   store's clock from inside the decision.
# - `store.into_inner()` (the wrapper gives the store back when nothing else
#   holds it) has no counterpart: the wrapper holds its store in an
#   `ArcPointer`, which gives no store back, so the last assertion of
#   `every_other_call_reaches_the_wrapped_store` is not ported.
# - `a_failing_hook_fails_the_commit_it_ran_before` has no Rust twin (a Rust
#   hook panics); it shows a failed `Hook` failing the commit it ran before.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock

from js_state import (
    Claim,
    ClaimDecider,
    Cond,
    Fake,
    Flaw,
    Revision,
    ScanRange,
    Store,
    StoreError,
    TxnRead,
    Txn,
    Version,
)

from js_jobs_suite.fixtures import host
from js_jobs_suite.hooks import Hook
from js_jobs_suite.interfere import INJECTED, Interfere, Read

comptime _Wrapped = Interfere[Fake]


def _wrapped() -> ArcPointer[_Wrapped]:
    """A wrapper over a fresh in-memory fake."""
    return ArcPointer[_Wrapped](
        _Wrapped(Fake.with_flaw(ManualClock(), Flaw.NONE))
    )


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _put(store: ArcPointer[_Wrapped], key: String) raises StoreError:
    """Commits the row `key` with the value `v`; raises what the store
    raised."""
    var outcome = store[].txn(Txn().put(key.copy(), _bytes("v"), Cond.any()))
    if not outcome.is_ok():
        raise StoreError.failed("a put with no precondition conflicted")


def _put_error(store: ArcPointer[_Wrapped], key: String) -> Optional[StoreError]:
    """The error `_put` raised; none when it did not."""
    try:
        _put(store, key)
        return Optional[StoreError]()
    except e:
        return Optional[StoreError](e.copy())


def _is(got: Optional[StoreError], want: StoreError) -> Bool:
    """Whether `got` is `Some(want)`."""
    return got is not None and got.value() == want


def _injected() -> StoreError:
    """The error a failed call answers unless it was told another."""
    return StoreError.failed(String(INJECTED))


def _head_error(store: ArcPointer[_Wrapped]) -> Optional[StoreError]:
    """The error a read of the head raised; none when it did not."""
    try:
        _ = store[].head()
        return Optional[StoreError]()
    except e:
        return Optional[StoreError](e.copy())


def _get_error(store: ArcPointer[_Wrapped], key: String) -> Optional[StoreError]:
    """The error a get of `key` raised; none when it did not."""
    try:
        _ = store[].get(key)
        return Optional[StoreError]()
    except e:
        return Optional[StoreError](e.copy())


def _scan_error(store: ArcPointer[_Wrapped], prefix: String) -> Optional[StoreError]:
    """The error a prefix scan raised; none when it did not."""
    try:
        _ = store[].scan_prefix(prefix)
        return Optional[StoreError]()
    except e:
        return Optional[StoreError](e.copy())


def _range_error(store: ArcPointer[_Wrapped]) -> Optional[StoreError]:
    """The error a range scan of one row raised; none when it did not."""
    try:
        _ = store[].scan_range(ScanRange.new("", 1))
        return Optional[StoreError]()
    except e:
        return Optional[StoreError](e.copy())


def _now_error(store: ArcPointer[_Wrapped]) -> Optional[StoreError]:
    """The error a read of the clock raised; none when it did not."""
    try:
        _ = store[].now()
        return Optional[StoreError]()
    except e:
        return Optional[StoreError](e.copy())


def test_a_feed_trim_reaches_the_wrapped_store() raises:
    """A feed trim goes to the store the wrapper wraps: the rows go from the
    wrapped store, and the count is the store's. Catches a wrapper that does
    not pass a feed trim to the store it wraps."""
    var store = _wrapped()
    _put(store, "a")
    _put(store, "b")
    var trimmed = store[].trim_feed(Revision(1))
    if trimmed != 1:
        raise Error("the trim did not delete one row")
    var stale = Optional[StoreError]()
    try:
        _ = store[].changes(Revision.ZERO, 10)
    except e:
        stale = Optional[StoreError](e.copy())
    if not _is(stale, StoreError.stale_cursor(Revision.ZERO, Revision(1))):
        raise Error("the feed read below the floor was not a stale cursor")
    var left = store[].changes(Revision(1), 10)
    if len(left.rows) != 1:
        raise Error("the feed does not hold the one row past the floor")


def test_the_named_commit_fails_and_only_it() raises:
    """The commit `fail_after` names fails, and only it. Catches a wrapper that
    fails the wrong commit, fails more than one, or lets the failed one reach
    the store."""
    var store = _wrapped()
    store[].fail_after(1)
    _put(store, "a")
    if not _is(_put_error(store, "b"), _injected()):
        raise Error("the named commit did not fail with the injected error")
    _put(store, "c")
    var rows = store[].scan_prefix("")
    if not (len(rows) == 2 and rows[0].key == "a" and rows[1].key == "c"):
        raise Error("the rows are not the two commits that passed")


def test_the_next_head_read_fails_and_only_it() raises:
    """The next head read fails, and only it. Catches a head failure that is
    not the error set, fails more than the next head read, or reaches the
    wrapped store's head anyway."""
    var store = _wrapped()
    _put(store, "a")
    var head = store[].head()
    if head is None or head.value() != Revision(1):
        raise Error("the head is not the first revision")
    store[].fail_next_head()
    if not _is(_head_error(store), _injected()):
        raise Error("the next head read did not fail with the injected error")
    var after = store[].head()
    if after is None or after.value() != Revision(1):
        raise Error("only the next head read fails")
    if len(store[].take_reads()) != 0:
        raise Error("a head read is not a logged read")


def test_the_named_read_fails_and_only_it() raises:
    """The read `fail_read_after` names fails, and only it. Catches a read
    failure that hits the wrong read, more than one, or a commit."""
    var store = _wrapped()
    _put(store, "a")
    store[].fail_read_after(1)
    if store[].get("a") is None:
        raise Error("the first read passes")
    if not _is(_scan_error(store, ""), _injected()):
        raise Error("the second read did not fail with the injected error")
    if len(store[].scan_prefix("")) != 1:
        raise Error("the next read passes")
    store[].fail_read_after(0)
    if not _is(_range_error(store), _injected()):
        raise Error("a range scan did not fail")
    store[].fail_read_after(0)
    if not _is(_get_error(store, "a"), _injected()):
        raise Error("a get did not fail")
    _put(store, "b")


def test_each_read_that_reaches_the_store_is_logged_once() raises:
    """Each read is logged once, in order, and taken. Catches a read log that
    misses a kind of read, logs a read that failed before it reached the store,
    or answers a read twice."""
    var store = _wrapped()
    _put(store, "a")
    if len(store[].take_reads()) != 0:
        raise Error("a commit is no read")
    _ = store[].get("a")
    _ = store[].scan_prefix("p/")
    _ = store[].scan_range(ScanRange.new("r/", 1))
    store[].fail_read_after(0)
    if _get_error(store, "b") is None:
        raise Error("the failed read did not fail")
    var logged = store[].take_reads()
    var want = List[Read]()
    want.append(Read.get("a"))
    want.append(Read.scan("p/"))
    want.append(Read.scan("r/"))
    if len(logged) != 3:
        raise Error("the log does not hold the three reads that reached the store")
    for i in range(3):
        if not (logged[i] == want[i]):
            raise Error("a logged read is not the read that was made")
    if len(store[].take_reads()) != 0:
        raise Error("the log was not emptied by taking it")


@fieldwise_init
struct _Place(ClaimDecider, Copyable, Movable):
    """A decision that puts the row `p` where there is none."""

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        """The put of `p`, `v`, `Cond.absent()`."""
        var value = List[UInt8]()
        value.append(UInt8(ord("1")))
        return Optional[Txn](Txn().put(String("p"), value^, Cond.absent()))


@fieldwise_init
struct _Decline(ClaimDecider, Copyable, Movable):
    """A decision that writes nothing."""

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        """No transaction."""
        return Optional[Txn]()


struct _Reads(ClaimDecider, Copyable, Movable):
    """A decision that reads the store's clock through the wrapper, from inside
    the decision, and then puts the row `p`."""

    # The wrapper the decision calls.
    var store: ArcPointer[_Wrapped]

    def __init__(out self, store: ArcPointer[_Wrapped]):
        """A decision over `store`."""
        self.store = store.copy()

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        """Reads the clock through the wrapper, then puts `p`."""
        try:
            _ = self.store[].now()
        except:
            pass
        var value = List[UInt8]()
        value.append(UInt8(ord("2")))
        return Optional[Txn](Txn().put(String("p"), value^, Cond.any()))


def _claim_error[
    D: ClaimDecider
](store: ArcPointer[_Wrapped], claim: List[String], mut decider: D) -> Optional[StoreError]:
    """The error `claim_decide` raised; none when it did not."""
    try:
        _ = store[].claim_decide(claim, decider)
        return Optional[StoreError]()
    except e:
        return Optional[StoreError](e.copy())


def test_the_head_and_a_claimed_decision_are_the_inner_stores() raises:
    """The head moves with a commit, and a decision made through the wrapper
    (which counts as a commit for the hook and the failure countdown) is the
    inner store's. Catches a head that is not the inner store's."""
    var store = _wrapped()
    var before = store[].head()
    _put(store, "q")
    var after = store[].head()
    var moved = (before is None and after is not None) or (
        before is not None
        and after is not None
        and before.value() != after.value()
    )
    if not moved:
        raise Error("a commit moves the head")
    var claim = List[String]()
    claim.append("q")
    var place = _Place()
    var placed = store[].claim_decide(claim, place)
    if not placed.is_committed():
        raise Error("the decision was not committed: " + String(placed))
    store[].fail_next()
    var decline = _Decline()
    if not _is(_claim_error(store, claim, decline), _injected()):
        raise Error("a failed decision did not answer the injected error")


def test_a_call_made_while_a_decision_runs_is_noted() raises:
    """Only the call made inside a decision is noted, by name, and taking the
    notes empties them. Catches a wrapper that does not see a call made on it
    from inside a claimed decision (the suite counts on it to show a placement
    makes none), and one that counts calls made outside a decision."""
    var store = _wrapped()
    _put(store, "p")
    var claim = List[String]()
    claim.append("p")
    var reads = _Reads(store)
    var decided = store[].claim_decide(claim, reads)
    if not decided.is_committed():
        raise Error("the decision was not committed: " + String(decided))
    _ = store[].now()
    var noted = store[].take_calls_while_deciding()
    if not (len(noted) == 1 and noted[0] == "now"):
        raise Error("the call made inside the decision is not the one noted")
    if len(store[].take_calls_while_deciding()) != 0:
        raise Error("taking the notes did not empty them")


def test_a_failed_call_answers_the_error_it_was_told() raises:
    """A failed commit and a failed read each answer the error `fail_with` set,
    and the default stays `Failed` until then. Catches an injected error that
    is not the one told."""
    var store = _wrapped()
    store[].fail_with(StoreError.disconnected("gone"))
    store[].fail_next()
    if not _is(_put_error(store, "a"), StoreError.disconnected("gone")):
        raise Error("a failed commit did not answer the error it was told")
    store[].fail_read_after(0)
    if not _is(_get_error(store, "a"), StoreError.disconnected("gone")):
        raise Error("a failed read did not answer the error it was told")
    _put(store, "b")


def test_the_hook_runs_once_before_the_next_commit() raises:
    """The hook runs once, before the next commit. Catches a hook that runs
    after the commit, or more than once."""
    var store = _wrapped()
    store[].before_next(Hook.put("hook", _bytes("ran")))
    _put(store, "a")
    var feed = store[].changes(Revision.ZERO, 10)
    if not (
        len(feed.rows) == 2
        and feed.rows[0].key == "hook"
        and feed.rows[1].key == "a"
    ):
        raise Error("the hook did not run once, before the commit")
    var ran = store[].get("hook")
    _put(store, "b")
    var later = store[].get("hook")
    if ran is None or later is None or ran.value().version != later.value().version:
        raise Error("the hook ran again before a later commit")
    if store[].take_hook_failure() is not None:
        raise Error("the hook failed")


def test_a_failing_hook_fails_the_commit_it_ran_before() raises:
    """A hook whose step fails (here the forget of a host with no row, which
    answers false where the step wants true) raises its failure, prefixed
    `hook failed: `, out of the commit it ran before; that commit writes
    nothing, `take_hook_failure` answers the same text once, and the next
    commit runs as usual. Catches a failed hook that lets the check go on as
    if the race had happened, or a failure kept for a later call."""
    var store = _wrapped()
    store[].before_next(Hook.forget_node(host("absent"), Version(1)))
    var failed = _put_error(store, "a")
    if failed is None:
        raise Error("the commit after a failing hook did not fail")
    var text = String(failed.value())
    if "hook failed: " not in text:
        raise Error("the failure does not name the hook: " + text)
    if store[].get("a") is not None:
        raise Error("the commit after a failing hook wrote its row")
    var kept = store[].take_hook_failure()
    if kept is None or kept.value() != text:
        raise Error("take_hook_failure did not answer the hook's failure")
    if store[].take_hook_failure() is not None:
        raise Error("take_hook_failure answered the failure twice")
    _put(store, "b")
    if store[].get("b") is None:
        raise Error("the commit after the failed one did not write")


def test_every_other_call_reaches_the_wrapped_store() raises:
    """A read, the feed, the reaper and the counters are the wrapped store's.
    Catches a wrapper that answers one of them itself instead of passing it
    on."""
    var store = _wrapped()
    _put(store, "a")
    var row = store[].get("a")
    if row is None or row.value().value != _bytes("v"):
        raise Error("a read did not answer the row the store holds")
    var feed = store[].changes(Revision.ZERO, 10)
    if len(feed.rows) != 1:
        raise Error("the feed does not hold the one commit")
    if store[].reap_expired() != 0:
        raise Error("the reaper reaped a row that has no expiry")
    if store[].commit_stats().txns != 1:
        raise Error("the counters do not hold the one commit")
    var inner = store[].inner()
    if store[].now() != inner[].now():
        raise Error("the clock is not the wrapped store's")


def test_a_failed_clock_answers_its_error_and_nothing_else_fails() raises:
    """While the clock switch is on the clock answers the error told and a read
    and a commit still pass; off, the clock reads the wrapped store's again.
    Catches a clock switch that fails other calls too, answers a reading while
    it is on, or stays on once turned off."""
    var store = _wrapped()
    store[].fail_with(StoreError.disconnected("gone"))
    store[].fail_clock(True)
    if not _is(_now_error(store), StoreError.disconnected("gone")):
        raise Error("a failed clock did not answer the error it was told")
    _put(store, "a")
    if store[].get("a") is None:
        raise Error("a read did not pass")
    store[].fail_clock(False)
    var inner = store[].inner()
    if store[].now() != inner[].now():
        raise Error("the clock did not read the wrapped store's again")


def main() raises:
    test_a_feed_trim_reaches_the_wrapped_store()
    test_the_named_commit_fails_and_only_it()
    test_the_next_head_read_fails_and_only_it()
    test_the_named_read_fails_and_only_it()
    test_each_read_that_reaches_the_store_is_logged_once()
    test_the_head_and_a_claimed_decision_are_the_inner_stores()
    test_a_call_made_while_a_decision_runs_is_noted()
    test_a_failed_call_answers_the_error_it_was_told()
    test_the_hook_runs_once_before_the_next_commit()
    test_a_failing_hook_fails_the_commit_it_ran_before()
    test_every_other_call_reaches_the_wrapped_store()
    test_a_failed_clock_answers_its_error_and_nothing_else_fails()
    print("test_interfere: PASS")
