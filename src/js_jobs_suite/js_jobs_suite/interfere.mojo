# =============================================================================
# interfere.mojo: a store that delegates to another and, when told, fails a
# commit or a read, lets a second writer commit first, holds a scan where a
# test can wait on it, and keeps the keys read through it.
#
# The port of crates/js-jobs/src/interfere.rs: `Interfere`, `Read` and
# `INJECTED`. The suite uses it to show that an operation writes nothing when
# its commit fails and that it pins the versions it read. It also notes every
# call made on it while a decision of `Store.claim_decide` runs, which is a call
# on the store from inside an open transaction.
#
# Differences from the Rust code:
# - Mojo has no trait objects: a hook is a `Hook` (hooks.mojo), a value that
#   names what runs and with which arguments, and `before_next` and
#   `before_next_scan` take one. A hook that fails makes the commit (or scan) it
#   ran before raise `StoreError.failed("hook failed: ..")`; `take_hook_failure`
#   reads the same text.
# - Every mutable field lives in one record behind an `ArcPointer` and a
#   komira `SpinMutex`, because `Store` methods take `self` immutably. The lock
#   is never held while the wrapped store runs, while a hook runs or while a
#   decision runs, and every path unlocks.
# - The wrapped store is an `ArcPointer[S]` (Rust's `Arc<S>`); `inner()` is a
#   copy of it. There is no `into_inner`: a restart takes the store out of a
#   `Shared` slot (shared.mojo).
# - The Rust trait provides `get_many` and `txn`; here they are the provided
#   forms over `get` and `apply_batch`, so each key of a `get_many` is a logged
#   `get` and a `txn` is a commit the hook and the failure countdown see.
# - `Read` is this module's (a get of a key or a scan of a prefix), not
#   `js_state.Read`; import one of them under another name where both are used.
# - `ManualClock` is not touched here; the clock a hook might move is the
#   check's.
# =============================================================================

from std.memory import ArcPointer, Pointer

from sync import SpinMutex

from js_jobs.record_rows import DispatchMessage
from js_state import (
    Changes,
    Claim,
    ClaimDecider,
    CommitStats,
    Entry,
    Notice,
    Outcome,
    Revision,
    ScanPage,
    ScanRange,
    Store,
    StoreError,
    StoreTime,
    Txn,
    TxnBuilder,
    TxnRead,
    Versioned,
)
from js_state.store import provided_get_many, provided_txn

from .hooks import Hook, HookOut, run_hook
from .say import debug_quoted

# The text of the `StoreError.failed` a failed commit answers.
comptime INJECTED: StaticString = "the commit failed (injected)"

# The tags of `Read`.
comptime _GET: UInt8 = 0
comptime _SCAN: UInt8 = 1


struct Read(Copyable, Movable, Equatable, Writable):
    """One read a store was asked for: the key of a get, or the prefix of a
    prefix or range scan."""

    var _tag: UInt8
    # The key of a get, or the prefix of a scan.
    var key: String

    def __init__(out self, tag: UInt8, var key: String):
        self._tag = tag
        self.key = key^

    @staticmethod
    def get(key: String) -> Read:
        """A get of `key`."""
        return Read(_GET, key.copy())

    @staticmethod
    def scan(prefix: String) -> Read:
        """A prefix or range scan under `prefix`."""
        return Read(_SCAN, prefix.copy())

    def is_get(self) -> Bool:
        """Whether this is a get."""
        return self._tag == _GET

    def is_scan(self) -> Bool:
        """Whether this is a scan."""
        return self._tag == _SCAN

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self.key == other.key

    def write_to(self, mut writer: Some[Writer]):
        """Writes Rust's `Debug` form: `Get("k")` or `Scan("p/")`."""
        if self._tag == _GET:
            writer.write("Get(", debug_quoted(self.key), ")")
        else:
            writer.write("Scan(", debug_quoted(self.key), ")")


struct _ScanHook(Copyable, Movable):
    """The hook of `before_next_scan` with the prefix it waits for."""

    var prefix: String
    var hook: Hook

    def __init__(out self, var prefix: String, var hook: Hook):
        self.prefix = prefix^
        self.hook = hook^


struct _State(Movable):
    """What an `Interfere` changes as it runs, with the lock that guards it."""

    var mutex: SpinMutex
    # How many commits pass before one fails; none: none fails.
    var fail_at: Optional[Int]
    # How many reads pass before one fails; none: none fails.
    var fail_read_at: Optional[Int]
    # Whether the next head read fails.
    var fail_head: Bool
    # Whether every clock read fails.
    var clock_fails: Bool
    # What runs before the next commit.
    var before: Optional[Hook]
    # What runs before the next scan under a prefix, with that prefix.
    var before_scan: Optional[_ScanHook]
    # The error a failed commit or read answers.
    var error: StoreError
    # What each read that reached the wrapped store asked for.
    var reads: List[Read]
    # What the decisions of `claim_decide` read.
    var claim_reads: List[Read]
    # Whether the next get a decision makes fails.
    var fail_decision_get: Bool
    # Whether a decision of `claim_decide` is running.
    var deciding: Bool
    # The calls made while a decision ran, by name.
    var while_deciding: List[String]
    # The most puts and deletes one batch sent.
    var widest: UInt64
    # What the steps of the hooks left for the check.
    var hook_out: HookOut
    # The text of the last failed hook.
    var hook_failure: Optional[String]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.fail_at = Optional[Int]()
        self.fail_read_at = Optional[Int]()
        self.fail_head = False
        self.clock_fails = False
        self.before = Optional[Hook]()
        self.before_scan = Optional[_ScanHook]()
        self.error = StoreError.failed(String(INJECTED))
        self.reads = List[Read]()
        self.claim_reads = List[Read]()
        self.fail_decision_get = False
        self.deciding = False
        self.while_deciding = List[String]()
        self.widest = 0
        self.hook_out = HookOut()
        self.hook_failure = Optional[String]()


struct _LoggedRead[R: TxnRead, o: Origin[mut=True]](TxnRead):
    """The reads of a claimed decision, logged as they are made; a get fails
    instead when the state says so, which clears it. Holds a pointer to the
    view it wraps, which outlives it."""

    var _view: Pointer[Self.R, Self.o]
    var _state: ArcPointer[_State]

    def __init__(
        out self, view: Pointer[Self.R, Self.o], state: ArcPointer[_State]
    ):
        self._view = view
        self._state = state.copy()

    def get(mut self, key: String) raises StoreError -> Optional[Versioned]:
        """Fails when the next decision get is to fail; else logs the get and
        passes it on."""
        ref s = self._state[]
        s.mutex.lock()
        var fail = s.fail_decision_get
        s.fail_decision_get = False
        var error = s.error.copy()
        if not fail:
            s.claim_reads.append(Read.get(key))
        s.mutex.unlock()
        if fail:
            raise error^
        return self._view[].get(key)

    def scan_prefix(
        mut self, prefix: String
    ) raises StoreError -> List[Entry]:
        """Logs the scan and passes it on."""
        ref s = self._state[]
        s.mutex.lock()
        s.claim_reads.append(Read.scan(prefix))
        s.mutex.unlock()
        return self._view[].scan_prefix(prefix)


struct _LoggedDecider[D: ClaimDecider, o: Origin[mut=True]](ClaimDecider):
    """A decider that marks a decision as running, gives the caller's decider
    a logging view, and marks the decision done. Holds a pointer to the
    caller's decider, which outlives it."""

    var _inner: Pointer[Self.D, Self.o]
    var _state: ArcPointer[_State]

    def __init__(
        out self, inner: Pointer[Self.D, Self.o], state: ArcPointer[_State]
    ):
        self._inner = inner
        self._state = state.copy()

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        ref s = self._state[]
        s.mutex.lock()
        s.deciding = True
        s.mutex.unlock()
        var logged = _LoggedRead(Pointer(to=view), self._state)
        var decided = self._inner[].decide(logged)
        s.mutex.lock()
        s.deciding = False
        s.mutex.unlock()
        return decided^


struct Interfere[S: Store](Store):
    """A store that passes every call to the store it wraps, except that the
    commit `fail_after` names, and the read `fail_read_after` names, fail
    without reaching it, and a hook `before_next` sets runs just before the next
    commit does. Every read that reaches the wrapped store is logged
    (`take_reads`)."""

    var _inner: ArcPointer[Self.S]
    var _state: ArcPointer[_State]

    def __init__(out self, var inner: Self.S):
        """A wrapper of `inner` that interferes with nothing yet."""
        self._inner = ArcPointer[Self.S](inner^)
        self._state = ArcPointer[_State](_State())

    def inner(self) -> ArcPointer[Self.S]:
        """The wrapped store, for a second writer that commits past the
        interference."""
        return self._inner.copy()

    # ---- what to do to the next calls --------------------------------------

    def fail_after(self, commits: Int):
        """Lets `commits` commits through, then fails the next one with
        `StoreError.failed` before it reaches the wrapped store."""
        ref s = self._state[]
        s.mutex.lock()
        s.fail_at = Optional[Int](commits)
        s.mutex.unlock()

    def fail_read_after(self, reads: Int):
        """Lets `reads` reads (a get, a prefix scan or a range scan each)
        through, then fails the next one before it reaches the wrapped
        store."""
        ref s = self._state[]
        s.mutex.lock()
        s.fail_read_at = Optional[Int](reads)
        s.mutex.unlock()

    def fail_next_head(self):
        """Fails the next read of the store's head with the injected error (or
        the one `fail_with` set), before it reaches the wrapped store; the head
        reads after it pass. Head reads are not counted by
        `fail_read_after`."""
        ref s = self._state[]
        s.mutex.lock()
        s.fail_head = True
        s.mutex.unlock()

    def fail_clock(self, failing: Bool):
        """Fails every read of the store's clock (`now`) while `failing`, with
        the injected error (or the one `fail_with` set), before it reaches the
        wrapped store: a store whose database cannot be read. The other calls
        are not failed by it, so a test shows what a caller does with the
        clock alone gone."""
        ref s = self._state[]
        s.mutex.lock()
        s.clock_fails = failing
        s.mutex.unlock()

    def fail_next_decision_get(self):
        """Fails the next get that a decision of `claim_decide` makes through
        the view it is given: a database that fails inside a claimed
        transaction. Such gets are not counted by `fail_read_after`, and the
        gets after it pass."""
        ref s = self._state[]
        s.mutex.lock()
        s.fail_decision_get = True
        s.mutex.unlock()

    def fail_next(self):
        """Fails the next commit (`fail_after` of 0)."""
        self.fail_after(0)

    def fail_with(self, var error: StoreError):
        """Makes every commit or read that fails from now on, as `fail_after`
        and `fail_read_after` say, answer `error` instead of the injected
        one: a test of how a caller reacts to a particular failure, such as
        `StoreError.disconnected`."""
        ref s = self._state[]
        s.mutex.lock()
        s.error = error^
        s.mutex.unlock()

    def before_next(self, var hook: Hook):
        """Runs `hook` just before the next commit reaches the wrapped store:
        after the operation's reads, before its transaction."""
        ref s = self._state[]
        s.mutex.lock()
        s.before = Optional[Hook](hook^)
        s.mutex.unlock()

    def before_next_scan(self, prefix: String, var hook: Hook):
        """Runs `hook` just before the next scan (a prefix or a range scan)
        under exactly `prefix` reaches the wrapped store, on the thread that
        scans. Scans under other prefixes pass by it."""
        ref s = self._state[]
        s.mutex.lock()
        s.before_scan = Optional[_ScanHook](_ScanHook(prefix.copy(), hook^))
        s.mutex.unlock()

    # ---- what was seen -----------------------------------------------------

    def take_reads(self) -> List[Read]:
        """The reads that reached the wrapped store since the last call, in the
        order they came, taken: the next call answers only the reads made after
        this one. A read failed by `fail_read_after` never reached it and is
        not logged."""
        ref s = self._state[]
        s.mutex.lock()
        var out = s.reads.copy()
        s.reads = List[Read]()
        s.mutex.unlock()
        return out^

    def take_widest_batch(self) -> UInt64:
        """The most puts and deletes one store batch (`apply_batch`, which a
        single transaction goes through too) sent to the wrapped store since
        the last call, taken: what bounds the rows one commit of the backend
        locks and writes."""
        ref s = self._state[]
        s.mutex.lock()
        var out = s.widest
        s.widest = 0
        s.mutex.unlock()
        return out

    def take_claim_reads(self) -> List[Read]:
        """What the decisions of claimed commits read since the last call, in
        order."""
        ref s = self._state[]
        s.mutex.lock()
        var out = s.claim_reads.copy()
        s.claim_reads = List[Read]()
        s.mutex.unlock()
        return out^

    def take_calls_while_deciding(self) -> List[String]:
        """The calls made on this store (by the name of the `Store` method)
        while a decision of `claim_decide` ran, since the last call, taken.
        A decision reads through the `TxnRead` it is given; a call on the
        store itself from inside it needs a second connection while the
        decision's transaction holds the first."""
        ref s = self._state[]
        s.mutex.lock()
        var out = s.while_deciding.copy()
        s.while_deciding = List[String]()
        s.mutex.unlock()
        return out^

    def take_hook_dispatched(self) -> List[DispatchMessage]:
        """The messages the last `Hook.claim_dispatch` step handed out, taken
        (empty when none ran since the last call)."""
        ref s = self._state[]
        s.mutex.lock()
        var out = s.hook_out.dispatched.copy()
        s.hook_out = HookOut()
        s.mutex.unlock()
        return out^

    def take_hook_failure(self) -> Optional[String]:
        """The text of the last hook that failed, taken; none when none
        failed since the last call."""
        ref s = self._state[]
        s.mutex.lock()
        var out = s.hook_failure.copy()
        s.hook_failure = Optional[String]()
        s.mutex.unlock()
        return out^

    # ---- internals ---------------------------------------------------------

    def _called(self, name: String):
        """Notes the call `name` when a decision is running."""
        ref s = self._state[]
        s.mutex.lock()
        if s.deciding:
            s.while_deciding.append(name.copy())
        s.mutex.unlock()

    def _run_hook(self, var hook: Hook) raises StoreError:
        """Runs `hook` against the wrapped store with no lock held, keeps what
        it leaves, and raises its failure."""
        var out = HookOut()
        var failure = Optional[StoreError]()
        try:
            run_hook(hook, self._inner, out)
        except e:
            failure = Optional[StoreError](e^)
        ref s = self._state[]
        s.mutex.lock()
        if out.has_dispatched:
            s.hook_out.has_dispatched = True
            s.hook_out.dispatched = out.dispatched.copy()
        if failure is not None:
            s.hook_failure = Optional[String](String(failure.value()))
        s.mutex.unlock()
        if failure is not None:
            raise failure.value().copy()

    def _before_commit(self) raises StoreError:
        """Runs the hook of `before_next`, taken out before it runs, so the
        hook's own commits (which go to the wrapped store) never find it."""
        ref s = self._state[]
        s.mutex.lock()
        var hook = Optional[Hook]()
        if s.before is not None:
            hook = Optional[Hook](s.before.take())
        s.mutex.unlock()
        if hook is not None:
            self._run_hook(hook.take())

    def _scanning(self, prefix: String) raises StoreError:
        """Runs the hook of `before_next_scan` when it waits for a scan under
        `prefix`; another prefix leaves it armed."""
        ref s = self._state[]
        s.mutex.lock()
        var hook = Optional[Hook]()
        if s.before_scan is not None:
            if s.before_scan.value().prefix == prefix:
                var armed = s.before_scan.take()
                hook = Optional[Hook](armed.hook.copy())
        s.mutex.unlock()
        if hook is not None:
            self._run_hook(hook.take())

    def _countdown(self, reads: Bool) -> Optional[StoreError]:
        """The error of `fail_with` when this call is the one the countdown of
        commits (or of reads, with `reads`) comes to; else count it down."""
        ref s = self._state[]
        s.mutex.lock()
        var answer = Optional[StoreError]()
        var slot = s.fail_at.copy()
        if reads:
            slot = s.fail_read_at.copy()
        if slot:
            var left = slot.value()
            if left == 0:
                slot = Optional[Int]()
                answer = Optional[StoreError](s.error.copy())
            else:
                slot = Optional[Int](left - 1)
        if reads:
            s.fail_read_at = slot.copy()
        else:
            s.fail_at = slot.copy()
        s.mutex.unlock()
        return answer^

    def _fail_commit(self) raises StoreError:
        """Raises the injected error when this commit is the one that fails."""
        var error = self._countdown(False)
        if error:
            raise error.value().copy()

    def _log(self, var read_: Read) raises StoreError:
        """Logs `read` once it passed `fail_read_after`."""
        var error = self._countdown(True)
        if error:
            raise error.value().copy()
        ref s = self._state[]
        s.mutex.lock()
        s.reads.append(read_^)
        s.mutex.unlock()

    def _injected(self) -> StoreError:
        """A copy of the error a failure answers."""
        ref s = self._state[]
        s.mutex.lock()
        var error = s.error.copy()
        s.mutex.unlock()
        return error^

    # ---- Store -------------------------------------------------------------

    def apply_batch(
        self, var batch: List[Txn]
    ) raises StoreError -> List[Outcome]:
        """Runs the hook, counts the commit down (a failed one does not reach
        the wrapped store), notes the widest batch and passes the batch on."""
        self._called("apply_batch")
        self._before_commit()
        self._fail_commit()
        var changes = UInt64(0)
        for i in range(len(batch)):
            changes += batch[i].change_count()
        ref s = self._state[]
        s.mutex.lock()
        if changes > s.widest:
            s.widest = changes
        s.mutex.unlock()
        return self._inner[].apply_batch(batch^)

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        """Logs the read (or fails it) and passes it on."""
        self._called("get")
        self._log(Read.get(key))
        return self._inner[].get(key)

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        """The rows under `keys`, each read as a get through this store, so
        each is logged."""
        return provided_get_many(self, keys)

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        """Runs the hook waiting for this prefix, logs the read (or fails it)
        and passes it on."""
        self._called("scan_prefix")
        self._scanning(prefix)
        self._log(Read.scan(prefix))
        return self._inner[].scan_prefix(prefix)

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        """As `scan_prefix`, under the scan's prefix."""
        self._called("scan_range")
        self._scanning(scan.prefix)
        self._log(Read.scan(scan.prefix))
        return self._inner[].scan_range(scan)

    def changes(
        self, after: Revision, limit: Int
    ) raises StoreError -> Changes:
        """The wrapped store's feed."""
        self._called("changes")
        return self._inner[].changes(after, limit)

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        """The wrapped store's trim."""
        self._called("trim_feed")
        return self._inner[].trim_feed(before)

    def reap_expired(self) raises StoreError -> Int:
        """The wrapped store's reap."""
        self._called("reap_expired")
        return self._inner[].reap_expired()

    def commit_stats(self) -> CommitStats:
        """The wrapped store's counts."""
        self._called("commit_stats")
        return self._inner[].commit_stats()

    def now(self) raises StoreError -> StoreTime:
        """Fails while `fail_clock` is on; else the wrapped store's clock."""
        self._called("now")
        ref s = self._state[]
        s.mutex.lock()
        var fails = s.clock_fails
        s.mutex.unlock()
        if fails:
            raise self._injected()
        return self._inner[].now()

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        """A transaction as a batch of one, so the hook and the countdown see
        it."""
        return provided_txn(self, txn^)

    def txn_stamped[
        B: TxnBuilder
    ](self, mut build: B) raises StoreError -> Optional[Outcome]:
        """A stamped transaction is a commit that reads the clock: a clock
        failed by `fail_clock` fails it before it reaches the wrapped store,
        and the hook and the failure countdown of commits apply as they do to
        `apply_batch`. The wrapped store's own `txn_stamped` runs it, so a
        store that reads its clock inside the transaction does so here
        too."""
        self._called("txn_stamped")
        ref s = self._state[]
        s.mutex.lock()
        var fails = s.clock_fails
        s.mutex.unlock()
        if fails:
            raise self._injected()
        self._before_commit()
        self._fail_commit()
        return self._inner[].txn_stamped(build)

    def head(self) raises StoreError -> Optional[Revision]:
        """Fails once after `fail_next_head`; else the wrapped store's
        head."""
        self._called("head")
        ref s = self._state[]
        s.mutex.lock()
        var fails = s.fail_head
        s.fail_head = False
        s.mutex.unlock()
        if fails:
            raise self._injected()
        return self._inner[].head()

    def claim_decide[
        D: ClaimDecider
    ](
        self, claim: List[String], mut decide: D
    ) raises StoreError -> Claim:
        """A decided commit is a commit: the hook and the failure countdown of
        commits apply. The decision reads through a view that logs its reads
        (`take_claim_reads`), can fail its next get, and marks the decision as
        running while it does (`take_calls_while_deciding`)."""
        self._called("claim_decide")
        self._before_commit()
        self._fail_commit()
        var logged = _LoggedDecider(Pointer(to=decide), self._state)
        return self._inner[].claim_decide(claim, logged)

    def notify(self, notices: List[Notice]):
        """The wrapped store's notify."""
        self._called("notify")
        self._inner[].notify(notices)
