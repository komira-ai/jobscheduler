# =============================================================================
# test_types.mojo: the value types of the store: the words of its errors, the
# transaction builders, conditions, outcomes, feed events, store time and the
# order of revisions and versions.
#
# The ported tests of crates/js-state/tests/fake_conformance.rs
# (`errors_say_what_failed`), extended to every kind of `StoreError`, plus the
# builders and accessors of crates/js-state/src/types.rs and the time type of
# crates/js-state/src/clock.rs. Differences from the Rust code: the Rust enums
# are tagged structs here, so each variant has an `is_*` test; a store time is
# a count of nanoseconds, so `saturating_add` and `since` take and give `UInt64`;
# the text of a quoted key comes from `debug_quoted`, which the tests check
# against Rust's `{:?}` of a str.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_state import (
    Commit,
    Cond,
    Conflict,
    Event,
    Op,
    Outcome,
    Revision,
    StoreError,
    StoreTime,
    Txn,
    Version,
)
from js_state._debug import debug_quoted


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def test_a_conflict_says_which_operation_failed_on_which_key() raises:
    """A conflict reads `operation <index> on "<key>" failed its precondition`.
    Catches a text that drops the index, or writes the key unquoted."""
    var conflict = Conflict(2, String("k"))
    assert_equal(
        String(conflict),
        String('operation 2 on "k" failed its precondition'),
        "the conflict text",
    )


def test_a_conflict_quotes_its_key_as_rust_does() raises:
    """A key with a quote, a backslash or a newline is escaped in the text.
    Catches a key written raw, which a log reader cannot tell from the text."""
    var key = String('a"b\\c\n')
    assert_equal(
        String(Conflict(0, key)),
        String('operation 0 on "a\\"b\\\\c\\n" failed its precondition'),
        "the escaped key",
    )


def test_a_failure_carries_the_backends_words() raises:
    """`failed` reads `state store failure: <message>`. Catches a text that
    loses the backend's own message."""
    assert_equal(
        String(StoreError.failed("disk full")),
        String("state store failure: disk full"),
        "failed",
    )


def test_a_lost_connection_says_so() raises:
    """`disconnected` reads `state store connection lost: <message>`. Catches
    a lost connection worded as a failure."""
    assert_equal(
        String(StoreError.disconnected("connection closed")),
        String("state store connection lost: connection closed"),
        "disconnected",
    )


def test_a_busy_store_says_so() raises:
    """`unavailable` reads `state store busy: <message>`. Catches a busy store
    worded as a failure, which a caller would not retry."""
    assert_equal(
        String(StoreError.unavailable("no connection came free")),
        String("state store busy: no connection came free"),
        "unavailable",
    )


def test_a_stale_cursor_names_the_floor_and_the_revision_it_read_after() raises:
    """A stale cursor names the revision the trim passed and the one the read
    asked to resume after. Catches the two numbers swapped."""
    assert_equal(
        String(StoreError.stale_cursor(Revision(1), Revision(5))),
        String(
            "the change feed was trimmed through revision 5: a read after 1"
            " would miss rows"
        ),
        "stale_cursor",
    )


def test_each_store_error_is_only_its_own_kind() raises:
    """Exactly one `is_*` of an error is true, and the fields carry what built
    it. Catches a kind that answers for another."""
    var failed = StoreError.failed("a")
    assert_true(failed.is_failed(), "failed is failed")
    assert_false(failed.is_disconnected(), "failed is not disconnected")
    assert_false(failed.is_unavailable(), "failed is not unavailable")
    assert_false(failed.is_stale_cursor(), "failed is not stale")
    var lost = StoreError.disconnected("b")
    assert_true(lost.is_disconnected(), "disconnected")
    assert_false(lost.is_failed(), "disconnected is not failed")
    assert_false(lost.is_unavailable(), "disconnected is not unavailable")
    assert_false(lost.is_stale_cursor(), "disconnected is not stale")
    var busy = StoreError.unavailable("c")
    assert_true(busy.is_unavailable(), "unavailable")
    assert_false(busy.is_failed(), "unavailable is not failed")
    assert_false(busy.is_disconnected(), "unavailable is not disconnected")
    assert_false(busy.is_stale_cursor(), "unavailable is not stale")
    var stale = StoreError.stale_cursor(Revision(3), Revision(4))
    assert_true(stale.is_stale_cursor(), "stale")
    assert_false(stale.is_failed(), "stale is not failed")
    assert_false(stale.is_disconnected(), "stale is not disconnected")
    assert_false(stale.is_unavailable(), "stale is not unavailable")
    assert_equal(failed.message, String("a"), "the message")
    assert_true(stale.after == Revision(3), "the revision read after")
    assert_true(stale.floor == Revision(4), "the floor")


def test_errors_of_different_kinds_or_words_are_not_equal() raises:
    """Two errors are equal only when kind and fields match. Catches an
    equality that ignores the kind."""
    assert_true(
        StoreError.failed("x") == StoreError.failed("x"), "same failure"
    )
    assert_false(
        StoreError.failed("x") == StoreError.failed("y"), "other words"
    )
    assert_false(
        StoreError.failed("x") == StoreError.disconnected("x"), "other kind"
    )
    assert_false(
        StoreError.stale_cursor(Revision(1), Revision(2))
        == StoreError.stale_cursor(Revision(1), Revision(3)),
        "other floor",
    )


def test_debug_quoted_writes_a_str_as_rust_debug_does() raises:
    """`debug_quoted` quotes, escapes `"`, `\\`, newline, return, tab and NUL,
    writes other control characters as `\\u{..}` in lower hex and leaves
    printable text (an apostrophe, non-ASCII letters) alone. Catches a quote
    helper that differs from the Rust text the conformance messages copy."""
    assert_equal(debug_quoted("k"), String('"k"'), "plain")
    assert_equal(debug_quoted(""), String('""'), "empty")
    assert_equal(debug_quoted('a"b'), String('"a\\"b"'), "quote")
    assert_equal(debug_quoted("a\\b"), String('"a\\\\b"'), "backslash")
    assert_equal(debug_quoted("a\nb"), String('"a\\nb"'), "newline")
    assert_equal(debug_quoted("a\rb"), String('"a\\rb"'), "return")
    assert_equal(debug_quoted("a\tb"), String('"a\\tb"'), "tab")
    assert_equal(debug_quoted("a" + chr(0)), String('"a\\0"'), "nul")
    assert_equal(
        debug_quoted(chr(1) + chr(0x7F)),
        String('"\\u{1}\\u{7f}"'),
        "other control characters",
    )
    assert_equal(debug_quoted("it's"), String('"it\'s"'), "apostrophe")
    assert_equal(
        debug_quoted("c8/" + chr(0xE9)), String('"c8/' + chr(0xE9) + '"'), "letter"
    )


def test_debug_quoted_escapes_the_characters_rust_does_not_print() raises:
    """Combining marks, no-break and format characters, private-use and
    noncharacter code points are written `\\u{..}`; 3- and 4-byte printable
    characters (a euro sign, an emoji) are copied. Catches an escape table that
    misses a range, or a multi-byte decoder that reads the wrong width."""
    assert_equal(debug_quoted(chr(0x301)), String('"\\u{301}"'), "combining")
    assert_equal(debug_quoted(chr(0xA0)), String('"\\u{a0}"'), "no-break")
    assert_equal(debug_quoted(chr(0x200B)), String('"\\u{200b}"'), "format")
    assert_equal(debug_quoted(chr(0xE000)), String('"\\u{e000}"'), "private")
    assert_equal(
        debug_quoted(chr(0x1F600)), String('"' + chr(0x1F600) + '"'), "emoji"
    )
    assert_equal(
        debug_quoted(chr(0x20AC)), String('"' + chr(0x20AC) + '"'), "euro"
    )
    assert_equal(
        debug_quoted(chr(0x10FFFF)), String('"\\u{10ffff}"'), "noncharacter"
    )


def test_a_commit_and_an_outcome_write_as_rust_does() raises:
    """A commit with counters writes `Commit { revision: Revision(4),
    counters: [9, 10] }`, one with none `counters: []`; an err outcome writes
    `Err(<conflict>)`; commits and equal ok outcomes compare by revision and
    counters. Catches a text that drops the separator or an equality that
    ignores the counters."""
    var counters = List[UInt64]()
    counters.append(UInt64(9))
    counters.append(UInt64(10))
    var commit = Commit(Revision(4), counters.copy())
    assert_equal(
        String(commit),
        String("Commit { revision: Revision(4), counters: [9, 10] }"),
        "two counters",
    )
    assert_equal(
        String(Commit(Revision(1), List[UInt64]())),
        String("Commit { revision: Revision(1), counters: [] }"),
        "no counters",
    )
    assert_true(commit == Commit(Revision(4), counters.copy()), "equal")
    assert_false(commit == Commit(Revision(5), counters.copy()), "revision")
    var other = List[UInt64]()
    other.append(UInt64(9))
    assert_false(commit == Commit(Revision(4), other^), "counters")
    assert_true(
        Outcome.ok(commit.copy()) == Outcome.ok(commit.copy()), "equal oks"
    )
    assert_false(
        Outcome.ok(commit.copy()) == Outcome.ok(Commit(Revision(5), counters.copy())),
        "different oks",
    )
    assert_equal(
        String(Outcome.err(Conflict(2, String("k")))),
        String('Err(operation 2 on "k" failed its precondition)'),
        "the err text",
    )
    assert_equal(
        String(Outcome.ok(commit.copy())),
        String("Ok(Commit { revision: Revision(4), counters: [9, 10] })"),
        "the ok text",
    )


def test_revisions_and_versions_order_by_number() raises:
    """Revisions and versions compare by their number and write as Rust's
    Debug does. Catches an order read from the text, and a zero that is not
    the least revision."""
    assert_true(Revision(1) < Revision(2), "1 < 2")
    assert_true(Revision(2) > Revision(1), "2 > 1")
    assert_true(Revision(2) >= Revision(2), "2 >= 2")
    assert_true(Revision(2) <= Revision(2), "2 <= 2")
    assert_true(Revision(10) > Revision(9), "10 > 9 as numbers, not text")
    assert_true(Revision(7) == Revision(7), "equal")
    assert_true(Revision(7) != Revision(8), "not equal")
    assert_true(Revision.ZERO == Revision(0), "ZERO")
    assert_true(Revision.ZERO < Revision(1), "ZERO is least")
    assert_true(Version(3) < Version(4), "3 < 4")
    assert_true(Version(100) > Version(99), "100 > 99")
    assert_true(Version(5) == Version(5), "equal versions")
    assert_equal(String(Revision(12)), String("Revision(12)"), "revision text")
    assert_equal(String(Version(3)), String("Version(3)"), "version text")


def test_a_condition_is_one_kind_and_a_version_keeps_its_number() raises:
    """`any`, `absent` and `version` are distinct kinds; only a version carries
    a number. Catches a condition that answers for two kinds."""
    var any = Cond.any()
    assert_true(any.is_any(), "any")
    assert_false(any.is_absent(), "any is not absent")
    assert_false(any.is_version(), "any is not a version")
    var absent = Cond.absent()
    assert_true(absent.is_absent(), "absent")
    assert_false(absent.is_any(), "absent is not any")
    assert_false(absent.is_version(), "absent is not a version")
    var at = Cond.version(Version(7))
    assert_true(at.is_version(), "version")
    assert_false(at.is_any(), "a version is not any")
    assert_false(at.is_absent(), "a version is not absent")
    assert_true(at.version_value() == Version(7), "the version kept")
    assert_true(any.version_value() == Version(0), "no version reads as 0")
    assert_true(at == Cond.version(Version(7)), "same version, equal")
    assert_false(at == Cond.version(Version(8)), "other version")
    assert_false(any == absent, "different kinds")


def test_the_builders_append_operations_in_order() raises:
    """Each builder adds one operation of its kind at the end, with the key,
    value, time to live and condition it was given; `next` has no condition.
    Catches a builder that reorders, or drops the ttl."""
    var txn = (
        Txn()
        .put("a", "1", Cond.absent())
        .put_ttl("b", "2", UInt64(5_000), Cond.any())
        .delete("c", Cond.version(Version(4)))
        .check("d", Cond.absent())
        .next("ctr")
    )
    assert_equal(len(txn.ops), 5, "five operations")
    assert_true(txn.ops[0].is_put(), "put")
    assert_equal(txn.ops[0].key, String("a"), "put key")
    assert_true(txn.ops[0].value == _bytes("1"), "put value")
    assert_false(Bool(txn.ops[0].ttl_ns), "a plain put has no ttl")
    assert_true(txn.ops[0].cond == Cond.absent(), "put cond")
    assert_true(txn.ops[1].is_put(), "put_ttl is a put")
    assert_equal(txn.ops[1].ttl_ns.value(), UInt64(5_000), "the ttl")
    assert_true(txn.ops[2].is_delete(), "delete")
    assert_true(txn.ops[2].cond == Cond.version(Version(4)), "delete cond")
    assert_true(txn.ops[3].is_check(), "check")
    assert_equal(txn.ops[3].key, String("d"), "check key")
    assert_true(txn.ops[4].is_next(), "next")
    assert_equal(txn.ops[4].key, String("ctr"), "the counter's name")
    assert_false(txn.ops[1].is_delete(), "a put is not a delete")
    assert_false(txn.ops[4].is_put(), "a next is not a put")


def test_a_put_of_bytes_and_a_put_of_text_are_the_same_operation() raises:
    """A text value is its UTF-8 bytes. Catches a text put that stores
    something else than the bytes."""
    var value = "v" + chr(0xE9)
    var from_text = Txn().put("k", value, Cond.any())
    var from_bytes = Txn().put("k", _bytes(value), Cond.any())
    assert_true(from_text == from_bytes, "same transaction")
    var ttl_text = Txn().put_ttl("k", "v", UInt64(3), Cond.any())
    var ttl_bytes = Txn().put_ttl("k", _bytes("v"), UInt64(3), Cond.any())
    assert_true(ttl_text == ttl_bytes, "same transaction with a ttl")


def test_only_next_has_no_key_condition() raises:
    """`has_cond` is true for put, delete and check and false for next.
    Catches a store that reads a precondition off a counter."""
    var txn = (
        Txn()
        .put("a", "1", Cond.any())
        .delete("b", Cond.any())
        .check("c", Cond.any())
        .next("n")
    )
    assert_true(txn.ops[0].has_cond(), "put")
    assert_true(txn.ops[1].has_cond(), "delete")
    assert_true(txn.ops[2].has_cond(), "check")
    assert_false(txn.ops[3].has_cond(), "next")


def test_change_count_counts_puts_and_deletes_only() raises:
    """Only puts and deletes can write a feed row. Catches a count that
    includes checks or counters."""
    assert_equal(Txn().change_count(), UInt64(0), "empty")
    var txn = (
        Txn()
        .put("a", "1", Cond.any())
        .put_ttl("b", "1", UInt64(1), Cond.any())
        .delete("c", Cond.any())
        .check("d", Cond.any())
        .next("n")
    )
    assert_equal(txn.change_count(), UInt64(3), "two puts and a delete")
    assert_equal(
        Txn().check("d", Cond.any()).next("n").change_count(),
        UInt64(0),
        "a check and a counter write no row",
    )


def test_an_outcome_is_a_commit_or_a_conflict() raises:
    """`ok` holds a commit and `err` a conflict, each readable only as its own
    kind. Catches an outcome that reports both."""
    var counters = List[UInt64]()
    counters.append(UInt64(9))
    var done = Outcome.ok(Commit(Revision(4), counters^))
    assert_true(done.is_ok(), "ok")
    assert_false(done.is_err(), "ok is not err")
    assert_true(done.commit().revision == Revision(4), "the revision")
    assert_equal(len(done.commit().counters), 1, "one counter")
    assert_equal(done.commit().counters[0], UInt64(9), "the counter value")
    var refused = Outcome.err(Conflict(1, String("k")))
    assert_true(refused.is_err(), "err")
    assert_false(refused.is_ok(), "err is not ok")
    assert_equal(refused.conflict().index, 1, "the index")
    assert_equal(refused.conflict().key, String("k"), "the key")
    assert_true(
        refused == Outcome.err(Conflict(1, String("k"))), "equal conflicts"
    )
    assert_false(refused == done, "an ok is not an err")


def test_an_event_is_a_put_with_its_bytes_a_delete_or_an_expiry() raises:
    """A put keeps its value; a delete and an expiry hold none. Catches an
    event that answers for two kinds, or a delete that keeps bytes."""
    var put = Event.put(_bytes("v"))
    assert_true(put.is_put(), "put")
    assert_false(put.is_delete(), "put is not delete")
    assert_false(put.is_expire(), "put is not expire")
    assert_true(put.value() == _bytes("v"), "the put's bytes")
    var gone = Event.delete()
    assert_true(gone.is_delete(), "delete")
    assert_false(gone.is_put(), "delete is not put")
    assert_false(gone.is_expire(), "delete is not expire")
    assert_equal(len(gone.value()), 0, "a delete has no bytes")
    var expired = Event.expire()
    assert_true(expired.is_expire(), "expire")
    assert_false(expired.is_put(), "expire is not put")
    assert_false(expired.is_delete(), "expire is not delete")
    assert_equal(len(expired.value()), 0, "an expiry has no bytes")
    assert_true(gone != expired, "delete and expire differ")
    assert_true(put == Event.put(_bytes("v")), "same put")
    assert_true(put != Event.put(_bytes("w")), "other bytes")


def test_store_time_adds_and_measures_in_nanoseconds() raises:
    """`saturating_add` moves a reading later and `since` measures the gap.
    Catches an add that loses the base or a gap taken the wrong way."""
    var t = StoreTime(1_000)
    assert_true(t.saturating_add(UInt64(500)) == StoreTime(1_500), "the sum")
    assert_true(StoreTime.ZERO == StoreTime(0), "ZERO")
    assert_equal(StoreTime(1_500).since(t), UInt64(500), "the gap")
    assert_equal(t.since(t), UInt64(0), "no gap to itself")
    assert_true(StoreTime(1) < StoreTime(2), "order")
    assert_true(StoreTime(3) >= StoreTime(3), "order, equal")


def test_store_time_saturates_instead_of_wrapping() raises:
    """An add past the largest time stops there, and `since` of a later time
    is zero. Catches a wrap, which would make a far expiry an early one."""
    var top = StoreTime(UInt64.MAX)
    assert_true(
        top.saturating_add(UInt64(1)) == top, "the largest time stays"
    )
    assert_true(
        StoreTime(UInt64.MAX - 1).saturating_add(UInt64(10)) == top,
        "an add past the top stops at the top",
    )
    assert_true(
        StoreTime(5).saturating_add(UInt64.MAX) == top, "a huge add"
    )
    assert_equal(
        StoreTime(5).since(StoreTime(9)),
        UInt64(0),
        "since a later time is zero",
    )
    assert_equal(
        top.since(StoreTime.ZERO), UInt64.MAX, "the whole range is measured"
    )


def main() raises:
    test_a_conflict_says_which_operation_failed_on_which_key()
    test_a_conflict_quotes_its_key_as_rust_does()
    test_a_failure_carries_the_backends_words()
    test_a_lost_connection_says_so()
    test_a_busy_store_says_so()
    test_a_stale_cursor_names_the_floor_and_the_revision_it_read_after()
    test_each_store_error_is_only_its_own_kind()
    test_errors_of_different_kinds_or_words_are_not_equal()
    test_debug_quoted_writes_a_str_as_rust_debug_does()
    test_debug_quoted_escapes_the_characters_rust_does_not_print()
    test_a_commit_and_an_outcome_write_as_rust_does()
    test_revisions_and_versions_order_by_number()
    test_a_condition_is_one_kind_and_a_version_keeps_its_number()
    test_the_builders_append_operations_in_order()
    test_a_put_of_bytes_and_a_put_of_text_are_the_same_operation()
    test_only_next_has_no_key_condition()
    test_change_count_counts_puts_and_deletes_only()
    test_an_outcome_is_a_commit_or_a_conflict()
    test_an_event_is_a_put_with_its_bytes_a_delete_or_an_expiry()
    test_store_time_adds_and_measures_in_nanoseconds()
    test_store_time_saturates_instead_of_wrapping()
    print("test_types: PASS")
