# =============================================================================
# testing_store.mojo: the store the placer's tests run the job tables on: the
# in-memory `Fake` that delegates every call, and, when told, fails the next
# commit or a later read, lets a second writer put a row before each of the next
# commits, arms a read to fail before the next commit, and keeps the keys read
# through it.
#
# The port of the part of crates/js-jobs/src/interfere.rs that the tests of
# crates/js-sched-placer use: `fail_next`, `fail_read_after`, `take_reads`,
# `inner`, `Read`, and the two `before_next` hooks of `sizes_stored_tests.rs`
# (the second writer that moves the head again, and the failing read).
#
# Differences from the Rust code:
# - It wraps `Fake` alone (an `ArcPointer[Fake]`, Rust's `Arc<S>`), not any
#   store, and does not depend on `js_jobs_suite`; `Interfere` there is the
#   model, cut down to what the placer's tests call. `fail_after`, the clock and
#   head failures, `fail_with`, the scan hook, the claim logs and `widest` are
#   left out, as no test of the placer calls them.
# - A `before_next` hook is a value in Mojo (no closure that re-arms itself), so
#   the two hooks the tests need are two counted arms: `put_before_commits`
#   (before each of the next `commits` commits another writer puts `value` under
#   `key`, straight to the wrapped store) and `fail_reads_before_next_commit`
#   (before the next commit, the read after `reads` more reads is failed).
# - The scan hook is one arm, `submit_before_next_scan`: before the next scan of
#   a prefix another job store over the wrapped store records a queued job (a
#   value the test gives, not a closure), and `take_submitted` answers what that
#   store answered. The pass whose read the hook interrupts goes on to read the
#   rows with the job in them.
# - Every mutable field lives in one record behind an `ArcPointer` and a komira
#   `SpinMutex`, because `Store` methods take `self` immutably. The lock is never
#   held while the wrapped store runs.
# - `Read` is this module's (a get of a key or a scan of a prefix), not
#   `js_state.Read`; its text is `Get("k")` or `Scan("p")` without Rust's
#   escaping of the key.
# - The Rust trait provides `get_many` and `txn`; here they are the provided
#   forms over `get` and `apply_batch`, so each key of a `get_many` is a logged
#   `get` and a `txn` is a commit the arms and the failure see.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from clock import ManualClock

from js_jobs import JobStore, NewJob, RandomIds
from js_jobs.store.jobs import Inserted
from js_state import (
    Changes,
    Claim,
    ClaimDecider,
    Cond,
    CommitStats,
    Entry,
    Fake,
    Flaw,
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
    Versioned,
)
from js_state.store import provided_get_many, provided_txn

# The text of the `StoreError.failed` a failed commit or read answers.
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
        """Writes `Get("k")` or `Scan("p")`."""
        if self._tag == _GET:
            writer.write("Get(\"", self.key, "\")")
        else:
            writer.write("Scan(\"", self.key, "\")")


struct _State(Movable):
    """What a `TestStore` changes as it runs, with the lock that guards it."""

    var mutex: SpinMutex
    # How many commits pass before one fails; none: none fails.
    var fail_at: Optional[Int]
    # How many reads pass before one fails; none: none fails.
    var fail_read_at: Optional[Int]
    # The error a failed commit or read answers.
    var error: StoreError
    # What each read that reached the wrapped store asked for.
    var reads: List[Read]
    # How many of the next commits a second writer puts a row before.
    var puts_left: Int
    # The row that writer puts.
    var put_key: String
    var put_value: List[UInt8]
    # Before the next commit, fail the read after this many more reads.
    var read_arm: Optional[Int]
    # The prefix whose next scan records `scan_job` first, when armed.
    var scan_prefix_armed: Optional[String]
    var scan_job: Optional[NewJob]
    # What the store answered for the job `scan_job` recorded.
    var submitted: Optional[Inserted]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.fail_at = Optional[Int]()
        self.fail_read_at = Optional[Int]()
        self.error = StoreError.failed(String(INJECTED))
        self.reads = List[Read]()
        self.puts_left = 0
        self.put_key = String()
        self.put_value = List[UInt8]()
        self.read_arm = Optional[Int]()
        self.scan_prefix_armed = Optional[String]()
        self.scan_job = Optional[NewJob]()
        self.submitted = Optional[Inserted]()


struct TestStore(Store):
    """A store that passes every call to the `Fake` it wraps, except that the
    commit `fail_next` names, and the read `fail_read_after` names, fail
    without reaching it, and the arms `put_before_commits` and
    `fail_reads_before_next_commit` act just before a commit reaches it. Every
    read that reaches the wrapped store is logged (`take_reads`)."""

    var _inner: ArcPointer[Fake]
    var _state: ArcPointer[_State]

    def __init__(out self, var inner: Fake):
        """A wrapper of `inner` that interferes with nothing yet."""
        self._inner = ArcPointer[Fake](inner^)
        self._state = ArcPointer[_State](_State())

    @staticmethod
    def new(clock: ManualClock) -> Self:
        """A wrapper of a flawless `Fake` that reads `clock`."""
        return Self(Fake.with_flaw(clock.copy(), Flaw.NONE))

    def inner(self) -> ArcPointer[Fake]:
        """The wrapped store, for a second writer that commits past the
        interference."""
        return self._inner.copy()

    # ---- what to do to the next calls --------------------------------------

    def fail_next(self):
        """Fails the next commit with `StoreError.failed` before it reaches
        the wrapped store."""
        ref s = self._state[]
        s.mutex.lock()
        s.fail_at = Optional[Int](0)
        s.mutex.unlock()

    def fail_read_after(self, reads: Int):
        """Lets `reads` reads (a get, a prefix scan or a range scan each)
        through, then fails the next one before it reaches the wrapped
        store."""
        ref s = self._state[]
        s.mutex.lock()
        s.fail_read_at = Optional[Int](reads)
        s.mutex.unlock()

    def put_before_commits(self, key: String, value: List[UInt8], commits: Int):
        """Before each of the next `commits` commits, puts `value` under `key`
        straight to the wrapped store, as another writer's commit would."""
        ref s = self._state[]
        s.mutex.lock()
        s.puts_left = commits
        s.put_key = key.copy()
        s.put_value = value.copy()
        s.mutex.unlock()

    def fail_reads_before_next_commit(self, reads: Int):
        """Before the next commit reaches the wrapped store, arms
        `fail_read_after(reads)`."""
        ref s = self._state[]
        s.mutex.lock()
        s.read_arm = Optional[Int](reads)
        s.mutex.unlock()

    def submit_before_next_scan(self, prefix: String, var job: NewJob):
        """Before the next scan of `prefix` reaches the wrapped store, records
        the queued `job` through another job store over it, as another server's
        submit that lands while a pass reads the tables."""
        ref s = self._state[]
        s.mutex.lock()
        s.scan_prefix_armed = Optional[String](prefix.copy())
        s.scan_job = Optional[NewJob](job^)
        s.mutex.unlock()

    # ---- what was seen -----------------------------------------------------

    def take_submitted(self) -> Optional[Inserted]:
        """What the store answered for the job `submit_before_next_scan` recorded,
        taken; none until the scan came."""
        ref s = self._state[]
        s.mutex.lock()
        var out = s.submitted.copy()
        s.submitted = Optional[Inserted]()
        s.mutex.unlock()
        return out^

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

    # ---- internals ---------------------------------------------------------

    def _before_commit(self) raises StoreError:
        """Puts the row of `put_before_commits` while it has commits left, and
        arms the read of `fail_reads_before_next_commit`, each with no lock
        held while the wrapped store runs."""
        ref s = self._state[]
        s.mutex.lock()
        var put = s.puts_left > 0
        if put:
            s.puts_left -= 1
        var key = s.put_key.copy()
        var value = s.put_value.copy()
        var arm = s.read_arm.copy()
        s.read_arm = Optional[Int]()
        s.mutex.unlock()
        if put:
            _ = self._inner[].txn(Txn().put(key^, value^, Cond.any()))
        if arm:
            self.fail_read_after(arm.value())

    def _countdown(self, reads: Bool) -> Optional[StoreError]:
        """The error of a failure when this call is the one the countdown of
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
        """Logs `read_` once it passed `fail_read_after`."""
        var error = self._countdown(True)
        if error:
            raise error.value().copy()
        ref s = self._state[]
        s.mutex.lock()
        var job = Optional[NewJob]()
        if read_.is_scan() and s.scan_prefix_armed and s.scan_prefix_armed.value() == read_.key:
            job = s.scan_job.copy()
            s.scan_prefix_armed = Optional[String]()
            s.scan_job = Optional[NewJob]()
        s.reads.append(read_^)
        s.mutex.unlock()
        if job:
            try:
                var jobs = JobStore[Fake, RandomIds].new(self._inner.copy(), RandomIds())
                var inserted = jobs.insert_queued(job.value())
                s.mutex.lock()
                s.submitted = Optional[Inserted](inserted^)
                s.mutex.unlock()
            except e:
                raise StoreError.failed(String(e))

    # ---- Store -------------------------------------------------------------

    def apply_batch(
        self, var batch: List[Txn]
    ) raises StoreError -> List[Outcome]:
        """Runs the arms, counts the commit down (a failed one does not reach
        the wrapped store) and passes the batch on."""
        self._before_commit()
        self._fail_commit()
        return self._inner[].apply_batch(batch^)

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        """Logs the read (or fails it) and passes it on."""
        self._log(Read.get(key))
        return self._inner[].get(key)

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        """The rows under `keys`, each read as a get through this store, so
        each is logged."""
        return provided_get_many(self, keys)

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        """Logs the read (or fails it) and passes it on."""
        self._log(Read.scan(prefix))
        return self._inner[].scan_prefix(prefix)

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        """As `scan_prefix`, under the scan's prefix."""
        self._log(Read.scan(scan.prefix))
        return self._inner[].scan_range(scan)

    def changes(
        self, after: Revision, limit: Int
    ) raises StoreError -> Changes:
        """The wrapped store's feed."""
        return self._inner[].changes(after, limit)

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        """The wrapped store's trim."""
        return self._inner[].trim_feed(before)

    def reap_expired(self) raises StoreError -> Int:
        """The wrapped store's reap."""
        return self._inner[].reap_expired()

    def commit_stats(self) -> CommitStats:
        """The wrapped store's counts."""
        return self._inner[].commit_stats()

    def now(self) raises StoreError -> StoreTime:
        """The wrapped store's clock."""
        return self._inner[].now()

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        """A transaction as a batch of one, so the arms and the countdown see
        it."""
        return provided_txn(self, txn^)

    def txn_stamped[
        B: TxnBuilder
    ](self, mut build: B) raises StoreError -> Optional[Outcome]:
        """A stamped transaction is a commit: the arms and the failure
        countdown of commits apply as they do to `apply_batch`; the wrapped
        store's own `txn_stamped` runs it."""
        self._before_commit()
        self._fail_commit()
        return self._inner[].txn_stamped(build)

    def head(self) raises StoreError -> Optional[Revision]:
        """The wrapped store's head."""
        return self._inner[].head()

    def claim_decide[
        D: ClaimDecider
    ](
        self, claim: List[String], mut decide: D
    ) raises StoreError -> Claim:
        """A decided commit is a commit: the arms and the failure countdown of
        commits apply."""
        self._before_commit()
        self._fail_commit()
        return self._inner[].claim_decide(claim, decide)

    def notify(self, notices: List[Notice]):
        """The wrapped store's notify."""
        self._inner[].notify(notices)
