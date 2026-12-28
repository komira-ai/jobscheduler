# =============================================================================
# test_texts.mojo: the text form (`Writable`) of the values of the store that
# have no text test elsewhere: every branch of every `write_to` of
# types.mojo, scan.mojo, clock.mojo and store.mojo, compared as a whole text.
#
# The texts follow Rust's `Debug` of crates/js-state/src/types.rs (and of
# `Bound`, `Direction`, `ResumeToken`, `ScanRange`, `ScanPage`, `Claim`).
# Differences from the Rust text, all declared in the banners of the modules:
# a store time is `StoreTime(<n>ns)` and a time to live `Some(<n>ns)` (Rust
# prints a `Duration` as `1.5µs`); `KeySpan` has no Rust counterpart, and
# writes its flag as `true` or `false`. The texts of `Revision`, `Version`,
# `Commit`, `Outcome`, `Conflict`, `StoreError`, `Bound` and `Flaw` are
# asserted in test_types.mojo, test_scan.mojo and test_fake_flaws.mojo.
# =============================================================================

from std.testing import assert_equal

from js_state import (
    Bound,
    Change,
    Changes,
    Claim,
    Commit,
    CommitStats,
    Cond,
    Conflict,
    Direction,
    Entry,
    Event,
    Notice,
    Op,
    Revision,
    ResumeToken,
    ScanPage,
    ScanRange,
    StoreTime,
    Txn,
    Version,
    Versioned,
)
from js_state.scan import KeySpan


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _row(value: String, version: UInt64) -> Versioned:
    """A row with no expiry."""
    return Versioned(_bytes(value), Version(version), Optional[StoreTime]())


def test_a_store_time_writes_its_nanoseconds() raises:
    """A store time is written `StoreTime(<n>ns)`, zero and a large count
    alike. Catches a time written in another unit or without its suffix."""
    assert_equal(String(StoreTime(0)), "StoreTime(0ns)", "zero")
    assert_equal(String(StoreTime(1_500)), "StoreTime(1500ns)", "a count")


def test_a_versioned_row_writes_its_bytes_version_and_expiry() raises:
    """A row writes its bytes as a list, its version, and `None` or
    `Some(<time>)` for its expiry. Catches an expiry written for a row that has
    none, and one dropped from a row that has it."""
    assert_equal(
        String(_row("a", 3)),
        "Versioned { value: [97], version: Version(3), expires_at: None }",
        "no expiry",
    )
    assert_equal(
        String(Versioned(List[UInt8](), Version(1), Optional[StoreTime]())),
        "Versioned { value: [], version: Version(1), expires_at: None }",
        "no bytes",
    )
    assert_equal(
        String(
            Versioned(
                _bytes("ab"), Version(2), Optional[StoreTime](StoreTime(5))
            )
        ),
        "Versioned { value: [97, 98], version: Version(2), expires_at:"
        " Some(StoreTime(5ns)) }",
        "an expiry",
    )


def test_an_entry_writes_its_quoted_key_and_its_row() raises:
    """An entry writes `(<key quoted>, <row>)`, a key that needs escaping
    included. Catches an unquoted key and an unescaped quote."""
    assert_equal(
        String(Entry(String("k"), _row("a", 1))),
        '("k", Versioned { value: [97], version: Version(1), expires_at: None'
        " })",
        "a plain key",
    )
    assert_equal(
        String(Entry(String('a"b\n'), _row("", 2))),
        '("a\\"b\\n", Versioned { value: [], version: Version(2), expires_at:'
        " None })",
        "an escaped key",
    )


def test_a_condition_writes_any_absent_or_a_version() raises:
    """The three conditions write `Any`, `Absent` and `Version(Version(<n>))`.
    Catches two kinds written alike and a version that loses its number."""
    assert_equal(String(Cond.any()), "Any", "any")
    assert_equal(String(Cond.absent()), "Absent", "absent")
    assert_equal(
        String(Cond.version(Version(7))), "Version(Version(7))", "a version"
    )


def test_each_operation_writes_its_kind_and_fields() raises:
    """A put (with and without a time to live), a delete, a check and a next
    write their kind and fields as Rust's `Debug` does. Catches a kind written
    as another, a time to live shown for a put without one, and an unquoted or
    unescaped key."""
    assert_equal(
        String(Op.put(String("k"), _bytes("v"), Optional[UInt64](), Cond.any())),
        'Put { key: "k", value: [118], ttl: None, cond: Any }',
        "a put",
    )
    assert_equal(
        String(
            Op.put(
                String("t"),
                _bytes("w"),
                Optional[UInt64](7),
                Cond.version(Version(2)),
            )
        ),
        'Put { key: "t", value: [119], ttl: Some(7ns), cond: Version(Version(2))'
        " }",
        "a put with a time to live",
    )
    assert_equal(
        String(Op.delete(String('d"'), Cond.absent())),
        'Delete { key: "d\\"", cond: Absent }',
        "a delete",
    )
    assert_equal(
        String(Op.check(String("c"), Cond.version(Version(1)))),
        'Check { key: "c", cond: Version(Version(1)) }',
        "a check",
    )
    assert_equal(
        String(Op.next(String("ctr"))), 'Next { counter: "ctr" }', "a next"
    )


def test_a_transaction_writes_its_operations_in_order() raises:
    """An empty transaction writes `Txn { ops: [] }`; one with several
    operations writes them in order, separated by a comma and a space. Catches
    a missing separator and operations written out of order."""
    assert_equal(String(Txn()), "Txn { ops: [] }", "empty")
    assert_equal(
        String(Txn().next(String("c"))),
        'Txn { ops: [Next { counter: "c" }] }',
        "one operation",
    )
    var txn = Txn().put(String("a"), String("v"), Cond.any())
    txn = txn^.delete(String("b"), Cond.absent())
    txn = txn^.check(String("c"), Cond.any())
    assert_equal(
        String(txn),
        'Txn { ops: [Put { key: "a", value: [118], ttl: None, cond: Any },'
        ' Delete { key: "b", cond: Absent }, Check { key: "c", cond: Any }] }',
        "three operations",
    )


def test_a_feed_event_writes_put_delete_or_expire() raises:
    """A put event writes its bytes, a delete `Delete` and an expiry `Expire`.
    Catches an event written as another kind and a put that drops its bytes."""
    assert_equal(String(Event.put(_bytes("v"))), "Put([118])", "a put")
    assert_equal(String(Event.put(List[UInt8]())), "Put([])", "an empty put")
    assert_equal(String(Event.delete()), "Delete", "a delete")
    assert_equal(String(Event.expire()), "Expire", "an expiry")


def test_a_change_and_a_page_of_changes_write_their_rows() raises:
    """A change writes its revision, quoted key and event; a page writes its
    rows in order, an empty page `rows: []`, and its cursor. Catches a missing
    separator between rows, and a cursor left out."""
    var one = Change(Revision(1), String("a"), Event.put(_bytes("v")))
    assert_equal(
        String(one),
        'Change { revision: Revision(1), key: "a", event: Put([118]) }',
        "a change",
    )
    assert_equal(
        String(Changes(List[Change](), Revision(4))),
        "Changes { rows: [], cursor: Revision(4) }",
        "no rows",
    )
    var rows = List[Change]()
    rows.append(one.copy())
    rows.append(Change(Revision(2), String("b"), Event.delete()))
    assert_equal(
        String(Changes(rows^, Revision(2))),
        'Changes { rows: [Change { revision: Revision(1), key: "a", event:'
        ' Put([118]) }, Change { revision: Revision(2), key: "b", event:'
        " Delete }], cursor: Revision(2) }",
        "two rows",
    )


def test_commit_stats_and_a_notice_write_their_fields() raises:
    """Commit stats write their counts and a notice its quoted channel and
    payload. Catches the two counts swapped and an unescaped payload."""
    assert_equal(
        String(CommitStats(UInt64(5), UInt64(2))),
        "CommitStats { txns: 5, syncs: 2 }",
        "stats",
    )
    assert_equal(
        String(Notice(String("ch"), String("p\"q"))),
        'Notice { channel: "ch", payload: "p\\"q" }',
        "a notice",
    )
    assert_equal(
        String(Notice(String("ch"), String(""))),
        'Notice { channel: "ch", payload: "" }',
        "an empty payload",
    )


def test_a_direction_writes_forward_or_reverse() raises:
    """The two directions write `Forward` and `Reverse`. Catches the two
    written alike."""
    assert_equal(String(Direction.forward()), "Forward", "forward")
    assert_equal(String(Direction.reverse()), "Reverse", "reverse")


def test_a_resume_token_writes_its_quoted_key() raises:
    """A token writes `ResumeToken("<key>")`, the key escaped as Rust does.
    Catches an unquoted key and an unescaped quote."""
    assert_equal(
        String(ResumeToken.after("c8/b")), 'ResumeToken("c8/b")', "a key"
    )
    assert_equal(
        String(ResumeToken.after('a"b')), 'ResumeToken("a\\"b")', "a quote"
    )
    assert_equal(String(ResumeToken.after("")), 'ResumeToken("")', "empty")


def test_a_scan_range_writes_its_prefix_bounds_direction_and_limit() raises:
    """A scan range writes its quoted prefix, both bounds, the direction and
    the limit, for a new scan and for one with every field set. Catches the
    two bounds swapped and a limit or direction left out."""
    assert_equal(
        String(ScanRange.new("p/", 10)),
        'ScanRange { prefix: "p/", lower: Unbounded, upper: Unbounded,'
        " direction: Forward, limit: 10 }",
        "a new scan",
    )
    var scan = ScanRange.new('a"', 3).reverse()
    scan = scan.with_lower(Bound.included("b")).with_upper(Bound.excluded("y"))
    assert_equal(
        String(scan),
        'ScanRange { prefix: "a\\"", lower: Included("b"), upper:'
        ' Excluded("y"), direction: Reverse, limit: 3 }',
        "every field set",
    )


def test_a_scan_page_writes_its_rows_and_its_resume_token() raises:
    """A page writes its rows in order and `resume: None` or
    `resume: Some(ResumeToken(..))`. Catches the token written for a last page,
    a token dropped from a page that has one, and a missing separator."""
    assert_equal(
        String(ScanPage(List[Entry](), Optional[ResumeToken]())),
        "ScanPage { rows: [], resume: None }",
        "an empty last page",
    )
    var rows = List[Entry]()
    rows.append(Entry(String("a"), _row("x", 1)))
    rows.append(Entry(String("b"), _row("y", 2)))
    assert_equal(
        String(
            ScanPage(rows.copy(), Optional[ResumeToken](ResumeToken.after("b")))
        ),
        'ScanPage { rows: [("a", Versioned { value: [120], version: Version(1),'
        ' expires_at: None }), ("b", Versioned { value: [121], version:'
        ' Version(2), expires_at: None })], resume: Some(ResumeToken("b")) }',
        "two rows and a token",
    )
    assert_equal(
        String(ScanPage(rows^, Optional[ResumeToken]())),
        'ScanPage { rows: [("a", Versioned { value: [120], version: Version(1),'
        ' expires_at: None }), ("b", Versioned { value: [121], version:'
        " Version(2), expires_at: None })], resume: None }",
        "two rows, the last page",
    )


def test_a_key_span_writes_its_lower_key_flag_and_upper_bound() raises:
    """A span writes its quoted lower key, `true` or `false` for whether that
    key is inside, and its upper bound. Catches a flag written in another
    spelling than the text promises, and an upper bound left out."""
    assert_equal(
        String(KeySpan(String("k"), True, Bound.unbounded())),
        'KeySpan { lower_key: "k", lower_included: true, upper: Unbounded }',
        "included, unbounded",
    )
    assert_equal(
        String(KeySpan(String('a"'), False, Bound.excluded("z"))),
        'KeySpan { lower_key: "a\\"", lower_included: false, upper:'
        ' Excluded("z") }',
        "excluded, escaped",
    )
    assert_equal(
        String(KeySpan(String(""), True, Bound.included("m"))),
        'KeySpan { lower_key: "", lower_included: true, upper: Included("m") }',
        "included upper",
    )


def test_a_claim_writes_each_of_its_four_answers() raises:
    """A claim writes `Held`, `Declined`, `Conflict(<conflict text>)` or
    `Committed(<commit>)`. Catches two answers written alike and a conflict or
    commit that loses its payload."""
    assert_equal(String(Claim.held()), "Held", "held")
    assert_equal(String(Claim.declined()), "Declined", "declined")
    assert_equal(
        String(Claim.conflict(Conflict(1, String("k")))),
        'Conflict(operation 1 on "k" failed its precondition)',
        "a conflict",
    )
    var counters = List[UInt64]()
    counters.append(UInt64(3))
    assert_equal(
        String(Claim.committed(Commit(Revision(2), counters^))),
        "Committed(Commit { revision: Revision(2), counters: [3] })",
        "a commit",
    )


def main() raises:
    test_a_store_time_writes_its_nanoseconds()
    test_a_versioned_row_writes_its_bytes_version_and_expiry()
    test_an_entry_writes_its_quoted_key_and_its_row()
    test_a_condition_writes_any_absent_or_a_version()
    test_each_operation_writes_its_kind_and_fields()
    test_a_transaction_writes_its_operations_in_order()
    test_a_feed_event_writes_put_delete_or_expire()
    test_a_change_and_a_page_of_changes_write_their_rows()
    test_commit_stats_and_a_notice_write_their_fields()
    test_a_direction_writes_forward_or_reverse()
    test_a_resume_token_writes_its_quoted_key()
    test_a_scan_range_writes_its_prefix_bounds_direction_and_limit()
    test_a_scan_page_writes_its_rows_and_its_resume_token()
    test_a_key_span_writes_its_lower_key_flag_and_upper_bound()
    test_a_claim_writes_each_of_its_four_answers()
    print("test_texts: PASS")
