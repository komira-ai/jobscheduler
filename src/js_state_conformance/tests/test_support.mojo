# =============================================================================
# test_support.mojo: the helpers the clauses share, on stores that answer as
# the helpers' failure branches need: a store that is down, a store whose range
# scan never ends, and a backend whose out-of-order commits conflict.
#
# There is no Rust test this ports: Rust's helpers are `.expect(...)` calls and
# `assert!`s inside the clauses. Every expected message is the exact text the
# Rust assertion carries (with the store's own error text appended where the
# helper appends it).
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_state import (
    Change,
    Changes,
    Claim,
    ClaimDecider,
    Commit,
    CommitStats,
    Cond,
    Conflict,
    Entry,
    Event,
    Fake,
    Flaw,
    Notice,
    Outcome,
    ResumeToken,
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
from js_state.store import (
    provided_claim_decide,
    provided_get_many,
    provided_txn,
    provided_txn_stamped,
)
from js_state_conformance import (
    Backend,
    Between,
    FakeBackend,
    c1_linearizable_cas,
    c4_store_clock_expiry,
    c5_ordered_feed,
)
from js_state_conformance._support import (
    assert_pages,
    apply_txn,
    batch,
    bytes_of,
    c8_keys,
    c8_scan,
    changes,
    commit_of,
    conflict_of,
    conflict_text,
    get_many_rows,
    must_value,
    page,
    reap,
    same_changes,
    same_row,
    same_strs,
    scan_all,
    scan_entries,
    text_of,
    trim,
    value,
)
from js_state_conformance.c5_prefix import _sorted_distinct
from js_state_conformance.stamped import _show, _stamped

# What an `_Unwell` store does.
comptime _WELL = 0
comptime _DOWN = 1
comptime _ENDLESS = 2

# What a helper says of a store call that failed.
comptime _DOWN_TEXT = "the store is reachable: state store failure: down"


# A store that wraps a fake and misbehaves as it is told to: `_DOWN` fails
# every call but `commit_stats` and `head`, `_ENDLESS` answers every range scan
# with an empty page and a token (the same one, whatever the request).
struct _Unwell(Store, Movable):
    var inner: Fake
    var mode: Int

    def __init__(out self, var inner: Fake, mode: Int):
        self.inner = inner^
        self.mode = mode

    def _check_up(self) raises StoreError:
        if self.mode == _DOWN:
            raise StoreError.failed("down")

    def apply_batch(
        self, var batch: List[Txn]
    ) raises StoreError -> List[Outcome]:
        self._check_up()
        return self.inner.apply_batch(batch^)

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        self._check_up()
        return self.inner.get(key)

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        self._check_up()
        return provided_get_many(self, keys)

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        self._check_up()
        return self.inner.scan_prefix(prefix)

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        self._check_up()
        if self.mode == _ENDLESS:
            return ScanPage(
                List[Entry](), Optional[ResumeToken](ResumeToken.after("c8/a"))
            )
        return self.inner.scan_range(scan)

    def changes(
        self, after: Revision, limit: Int
    ) raises StoreError -> Changes:
        self._check_up()
        return self.inner.changes(after, limit)

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        self._check_up()
        return self.inner.trim_feed(before)

    def reap_expired(self) raises StoreError -> Int:
        self._check_up()
        return self.inner.reap_expired()

    def commit_stats(self) -> CommitStats:
        return self.inner.commit_stats()

    def now(self) raises StoreError -> StoreTime:
        self._check_up()
        return self.inner.now()

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        return provided_txn(self, txn^)

    def txn_stamped[
        B: TxnBuilder
    ](self, mut build: B) raises StoreError -> Optional[Outcome]:
        self._check_up()
        return provided_txn_stamped(self, build)

    def head(self) raises StoreError -> Optional[Revision]:
        return None

    def claim_decide[
        D: ClaimDecider
    ](self, claim: List[String], mut decide: D) raises StoreError -> Claim:
        return provided_claim_decide(self, claim, decide)

    def notify(self, notices: List[Notice]):
        pass


struct _UnwellBackend(Backend):
    """A backend of `_Unwell` stores of one mode."""

    comptime S = _Unwell

    var mode: Int

    def __init__(out self, mode: Int):
        self.mode = mode

    def open(self, clock: ManualClock) raises -> _Unwell:
        return _Unwell(Fake.with_flaw(clock.copy(), Flaw.NONE), self.mode)

    def restart(self, var store: _Unwell) raises -> _Unwell:
        return store^

    def commit_out_of_order[
        F: Between
    ](
        self,
        store: _Unwell,
        var first: Txn,
        var second: Txn,
        mut between: F,
    ) raises -> Optional[Conflict]:
        between.run()
        return None


struct _ConflictingBackend(Backend):
    """A backend of correct fakes whose out-of-order commit answers that the
    first transaction conflicted, without running either."""

    comptime S = Fake

    def __init__(out self):
        pass

    def open(self, clock: ManualClock) raises -> Fake:
        return Fake.with_flaw(clock.copy(), Flaw.NONE)

    def restart(self, var store: Fake) raises -> Fake:
        return store^.restart()

    def commit_out_of_order[
        F: Between
    ](
        self,
        store: Fake,
        var first: Txn,
        var second: Txn,
        mut between: F,
    ) raises -> Optional[Conflict]:
        return Optional[Conflict](Conflict(0, "c5/first"))


struct _Counting(Between):
    """A `Between` that counts how often it ran."""

    var runs: Int

    def __init__(out self):
        self.runs = 0

    def run(mut self) raises:
        self.runs += 1


def _fake() -> Fake:
    return Fake.with_flaw(ManualClock(), Flaw.NONE)


def _down() -> _Unwell:
    return _Unwell(_fake(), _DOWN)


def test_text_of_writes_a_question_mark_for_each_byte_past_ascii() raises:
    """A byte below 0x80 is kept and each byte from 0x80 up is a `?`. Catches
    a stored value past ASCII that reaches a message as invalid UTF-8."""
    var raw = List[UInt8]()
    raw.append(UInt8(0x61))
    raw.append(UInt8(0xC3))
    raw.append(UInt8(0xA9))
    raw.append(UInt8(0x62))
    assert_equal(text_of(raw), String("a??b"))
    assert_equal(text_of(List[UInt8]()), String())


def test_same_strs_and_same_changes_compare_length_content_and_order() raises:
    """Two lists are the same when they hold equal items in the same order.
    Catches a comparison that ignores a missing item, an extra one or the
    order."""
    var ab = List[String]()
    ab.append("a")
    ab.append("b")
    var ba = List[String]()
    ba.append("b")
    ba.append("a")
    var a = List[String]()
    a.append("a")
    assert_true(same_strs(ab, ab), "equal lists")
    assert_true(not same_strs(ab, a), "a shorter list")
    assert_true(not same_strs(a, ab), "a longer list")
    assert_true(not same_strs(ab, ba), "the same items in another order")

    var put_a = Change(Revision(1), "a", Event.put(bytes_of("1")))
    var put_b = Change(Revision(2), "b", Event.put(bytes_of("2")))
    var rows = List[Change]()
    rows.append(put_a.copy())
    rows.append(put_b.copy())
    var swapped = List[Change]()
    swapped.append(put_b.copy())
    swapped.append(put_a.copy())
    var first = List[Change]()
    first.append(put_a.copy())
    assert_true(same_changes(rows, rows), "equal rows")
    assert_true(not same_changes(rows, first), "fewer rows")
    assert_true(not same_changes(rows, swapped), "other rows")


def test_same_row_holds_for_two_absent_rows_and_two_equal_rows_only() raises:
    """Two absent rows are the same, an absent and a present one are not, and
    two present rows are the same when they are equal. Catches an absent row
    taken for a present one."""
    var store = _fake()
    _ = commit_of(store, Txn().put("k", "v", Cond.any()), "put")
    _ = commit_of(store, Txn().put("j", "w", Cond.any()), "put")
    var k = value(store, "k")
    var j = value(store, "j")
    assert_true(same_row(None, None), "both absent")
    assert_true(not same_row(k.copy(), None), "the second absent")
    assert_true(not same_row(None, k.copy()), "the first absent")
    assert_true(same_row(k.copy(), k.copy()), "equal rows")
    assert_true(not same_row(k.copy(), j.copy()), "different rows")


def test_conflict_text_is_the_conflicts_text_and_empty_for_a_commit() raises:
    """A conflicting outcome's text is the conflict's, and a committed one's
    is empty. Catches a message built from a commit that aborts."""
    assert_equal(
        conflict_text(Outcome.err(Conflict(1, "st/a"))),
        String('operation 1 on "st/a" failed its precondition'),
    )
    assert_equal(
        conflict_text(Outcome.ok(Commit(Revision(3), List[UInt64]()))),
        String(),
    )


def test_commit_of_raises_its_description_and_the_conflict_when_a_transaction_conflicts() raises:
    """A transaction that conflicts raises `<what>: <the conflict>`, and one
    that commits answers its commit. Catches a conflict taken for a commit."""
    var store = _fake()
    var commit = commit_of(store, Txn().put("k", "v", Cond.absent()), "create")
    assert_true(commit.revision.n > 0, "the commit has a revision")
    var raised = String()
    try:
        _ = commit_of(store, Txn().put("k", "w", Cond.absent()), "create again")
    except e:
        raised = String(e)
    assert_equal(
        raised,
        String('create again: operation 0 on "k" failed its precondition'),
    )


def test_conflict_of_raises_its_description_when_a_transaction_commits() raises:
    """A transaction that commits raises the description alone, and one that
    conflicts answers its conflict. Catches a commit taken for a conflict."""
    var store = _fake()
    _ = commit_of(store, Txn().put("k", "v", Cond.absent()), "create")
    var conflict = conflict_of(
        store, Txn().put("k", "w", Cond.absent()), "must conflict"
    )
    assert_equal(conflict, Conflict(0, "k"))
    var raised = String()
    try:
        _ = conflict_of(store, Txn().put("j", "w", Cond.absent()), "must conflict")
    except e:
        raised = String(e)
    assert_equal(raised, String("must conflict"))


def test_must_value_raises_its_description_for_an_absent_key() raises:
    """A key with a live row answers it and one without raises the
    description. Catches an absent key answered with an empty row."""
    var store = _fake()
    _ = commit_of(store, Txn().put("k", "v", Cond.any()), "put")
    assert_equal(must_value(store, "k", "k exists").value, bytes_of("v"))
    var raised = String()
    try:
        _ = must_value(store, "j", "j exists")
    except e:
        raised = String(e)
    assert_equal(raised, String("j exists"))


def test_every_store_call_of_the_suite_says_the_store_is_unreachable() raises:
    """Each helper that calls the store answers a store error as `the store is
    reachable: <the store's error>`, whichever call failed. Catches a store
    failure that reaches a clause as a different message, or that a clause
    mistakes for a defect of the store's behaviour."""
    var store = _down()
    var texts = List[String]()
    try:
        _ = apply_txn(store, Txn().put("k", "v", Cond.any()))
    except e:
        texts.append(String(e))
    try:
        _ = value(store, "k")
    except e:
        texts.append(String(e))
    try:
        _ = changes(store, Revision.ZERO, 1)
    except e:
        texts.append(String(e))
    try:
        _ = scan_entries(store, "k")
    except e:
        texts.append(String(e))
    try:
        _ = reap(store)
    except e:
        texts.append(String(e))
    try:
        _ = page(store, c8_scan(1))
    except e:
        texts.append(String(e))
    try:
        _ = trim(store, UInt64(1))
    except e:
        texts.append(String(e))
    try:
        _ = batch(store, List[Txn]())
    except e:
        texts.append(String(e))
    try:
        _ = get_many_rows(store, List[String]())
    except e:
        texts.append(String(e))
    try:
        _ = _stamped(store, 0)
    except e:
        texts.append(String(e))
    assert_equal(len(texts), 10)
    for i in range(len(texts)):
        assert_equal(texts[i], String(_DOWN_TEXT))


def test_a_clause_on_a_store_that_is_down_raises_the_store_error() raises:
    """C1 on a store that is down fails with the unreachable message rather
    than a defect message. Catches a clause that reads a store error as the
    store breaking its contract."""
    var raised = String()
    try:
        c1_linearizable_cas(_UnwellBackend(_DOWN))
    except e:
        raised = String(e)
    assert_equal(raised, String(_DOWN_TEXT))


def test_c4_on_a_store_that_cannot_read_its_clock_says_so() raises:
    """C4 on a store whose clock read fails raises `C4 clock: the store must
    read the injected clock`. Catches a store that answers its clock with an
    error and a clause that lets it pass."""
    var raised = String()
    try:
        c4_store_clock_expiry(_UnwellBackend(_DOWN))
    except e:
        raised = String(e)
    assert_equal(
        raised, String("C4 clock: the store must read the injected clock")
    )


def test_a_scan_whose_token_never_advances_is_cut_off_with_the_never_ends_message() raises:
    """Paging a store that answers every page with an empty page and a token
    raises `C8 resume: the scan never ends; ...` instead of paging for ever.
    Catches a resume token that stays at or before its own page."""
    var store = _Unwell(_fake(), _ENDLESS)
    var raised = String()
    try:
        _ = scan_all(store, c8_scan(1))
    except e:
        raised = String(e)
    assert_equal(
        raised,
        String(
            "C8 resume: the scan never ends; a token resumes at or before its"
            " own page"
        ),
    )


def test_assert_pages_names_the_limit_at_which_paging_returns_the_wrong_keys() raises:
    """Paging every limit of a prefix passes for the keys it holds and raises
    `<clause>: paging with limit 1 ...` when the expected keys differ. Catches
    a check that compares nothing."""
    var store = _fake()
    var keys = c8_keys()
    var seed = Txn()
    for i in range(len(keys)):
        seed = seed^.put(keys[i], keys[i], Cond.any())
    _ = commit_of(store, seed^, "seed")
    assert_pages(store, c8_scan(1), keys, "C8 test")
    var fewer = List[String]()
    for i in range(len(keys) - 1):
        fewer.append(keys[i])
    var raised = String()
    try:
        assert_pages(store, c8_scan(1), fewer, "C8 test")
    except e:
        raised = String(e)
    assert_equal(
        raised,
        String(
            "C8 test: paging with limit 1 returns each live key of the range"
            " once, in order, and nothing else"
        ),
    )


def test_the_prefix_keys_are_sorted_bytewise_and_each_once() raises:
    """A list with a repeated key and keys out of order is sorted with each
    key once, bytewise (a multi-byte character after ASCII). Catches a
    repeated key in the expected scan of the empty prefix."""
    var keys = List[String]()
    keys.append("b")
    keys.append("a")
    keys.append("b")
    keys.append(String(chr(0xE9)))
    keys.append("a")
    keys.append("c")
    var want = List[String]()
    want.append("a")
    want.append("b")
    want.append("c")
    want.append(String(chr(0xE9)))
    assert_true(same_strs(_sorted_distinct(keys), want), "sorted, each once")


def test_show_writes_a_stamped_answer_as_rust_writes_it() raises:
    """No answer is `None`, a commit is `Some(Ok(Commit { .. }))` and a
    conflict is `Some(Err(Conflict { .. }))`, as Rust's `{:?}` writes them.
    Catches a message that names the wrong answer."""
    assert_equal(_show(Optional[Outcome]()), String("None"))
    var counters = List[UInt64]()
    counters.append(UInt64(1))
    counters.append(UInt64(2))
    assert_equal(
        _show(Optional[Outcome](Outcome.ok(Commit(Revision(7), counters^)))),
        String("Some(Ok(Commit { revision: Revision(7), counters: [1, 2] }))"),
    )
    assert_equal(
        _show(Optional[Outcome](Outcome.err(Conflict(1, "st/a")))),
        String('Some(Err(Conflict { index: 1, key: "st/a" }))'),
    )


def test_the_fake_backend_answers_the_conflict_of_the_second_transaction_and_runs_nothing_between() raises:
    """When the transaction that commits first (the second one given) conflicts,
    the fake backend answers its conflict and does not run `between`. Catches a
    conflict that is dropped while the clause goes on to poll."""
    var backend = FakeBackend(Flaw.NONE)
    var store = backend.open(ManualClock())
    _ = commit_of(store, Txn().put("k", "v", Cond.any()), "put")
    var between = _Counting()
    var conflict = backend.commit_out_of_order(
        store,
        Txn().put("j", "1", Cond.any()),
        Txn().put("k", "2", Cond.absent()),
        between,
    )
    assert_true(Bool(conflict), "the second transaction conflicts")
    assert_equal(conflict.value(), Conflict(0, "k"))
    assert_equal(between.runs, 0)


def test_the_fake_backend_answers_the_conflict_of_the_first_transaction_after_between() raises:
    """When the transaction that commits last (the first one given) conflicts,
    the fake backend runs `between` once and then answers its conflict. Catches
    a conflict of the late commit that is dropped."""
    var backend = FakeBackend(Flaw.NONE)
    var store = backend.open(ManualClock())
    _ = commit_of(store, Txn().put("k", "v", Cond.any()), "put")
    var between = _Counting()
    var conflict = backend.commit_out_of_order(
        store,
        Txn().put("k", "2", Cond.absent()),
        Txn().put("j", "1", Cond.any()),
        between,
    )
    assert_true(Bool(conflict), "the first transaction conflicts")
    assert_equal(conflict.value(), Conflict(0, "k"))
    assert_equal(between.runs, 1)


def test_c5_raises_when_the_interleaved_transactions_conflict() raises:
    """C5 on a backend whose out-of-order commit reports a conflict raises
    `the interleaved transactions apply: <the conflict>`. Catches a clause that
    reads a feed of transactions that never applied."""
    var raised = String()
    try:
        c5_ordered_feed(_ConflictingBackend())
    except e:
        raised = String(e)
    assert_equal(
        raised,
        String(
            "the interleaved transactions apply: operation 0 on \"c5/first\""
            " failed its precondition"
        ),
    )


def main() raises:
    test_text_of_writes_a_question_mark_for_each_byte_past_ascii()
    test_same_strs_and_same_changes_compare_length_content_and_order()
    test_same_row_holds_for_two_absent_rows_and_two_equal_rows_only()
    test_conflict_text_is_the_conflicts_text_and_empty_for_a_commit()
    test_commit_of_raises_its_description_and_the_conflict_when_a_transaction_conflicts()
    test_conflict_of_raises_its_description_when_a_transaction_commits()
    test_must_value_raises_its_description_for_an_absent_key()
    test_every_store_call_of_the_suite_says_the_store_is_unreachable()
    test_a_clause_on_a_store_that_is_down_raises_the_store_error()
    test_c4_on_a_store_that_cannot_read_its_clock_says_so()
    test_a_scan_whose_token_never_advances_is_cut_off_with_the_never_ends_message()
    test_assert_pages_names_the_limit_at_which_paging_returns_the_wrong_keys()
    test_the_prefix_keys_are_sorted_bytewise_and_each_once()
    test_show_writes_a_stamped_answer_as_rust_writes_it()
    test_the_fake_backend_answers_the_conflict_of_the_second_transaction_and_runs_nothing_between()
    test_the_fake_backend_answers_the_conflict_of_the_first_transaction_after_between()
    test_c5_raises_when_the_interleaved_transactions_conflict()
    print("test_support: PASS")
