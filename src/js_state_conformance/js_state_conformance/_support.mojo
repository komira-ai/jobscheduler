# =============================================================================
# _support.mojo: the helpers the clause modules share. Internal to the package.
#
# The port of the private helpers of `js_state::conformance`
# (crates/js-state/src/conformance.rs): `run`, `value`, `next_value`, `drain`,
# the C8 keys and the C8 paging helpers (`c8_scan`, `page`, `keys_of`,
# `scan_all`, `assert_pages`).
#
# Differences from the Rust code: Rust's `.expect("...")` on a store call is a
# `raise Error("the store is reachable: <the store's error>")` here, and
# `.expect(msg)` / `.expect_err(msg)` on a transaction's answer raise `msg`
# (with the conflict's text appended for `expect`) when the answer is the wrong
# one. The Rust constants `C8_KEYS` and `C8_OUTSIDE` are functions, since a
# Mojo `comptime` cannot hold a `List`, and a character beyond ASCII is built
# with `chr` rather than written as a `\u{..}` escape.
# =============================================================================

from js_state import (
    Change,
    Changes,
    Commit,
    Conflict,
    Entry,
    Outcome,
    Revision,
    ScanPage,
    ScanRange,
    Store,
    StoreError,
    Txn,
    Versioned,
)

comptime _REACHABLE = "the store is reachable: "


def bytes_of(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def text_of(bytes: List[UInt8]) -> String:
    """`bytes` as text, each byte past ASCII as `?` (the suite stores ASCII
    values only)."""
    var out = List[UInt8]()
    for i in range(len(bytes)):
        if bytes[i] < UInt8(0x80):
            out.append(bytes[i])
        else:
            out.append(UInt8(0x3F))
    return String(unsafe_from_utf8=Span(out))


def same_strs(got: List[String], want: List[String]) -> Bool:
    """Whether the two lists hold the same strings in the same order."""
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True


def same_changes(got: List[Change], want: List[Change]) -> Bool:
    """Whether the two lists hold equal feed rows in the same order."""
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True


def same_row(got: Optional[Versioned], want: Optional[Versioned]) -> Bool:
    """Whether both are None or both hold equal rows."""
    if not got and not want:
        return True
    if not got or not want:
        return False
    return got.value() == want.value()


def apply_txn[S: Store](store: S, var txn: Txn) raises -> Outcome:
    """The answer of `txn` on `store`; raises when the store is unreachable."""
    try:
        return store.txn(txn^)
    except e:
        raise Error(_REACHABLE + String(e))


def commit_of[S: Store](store: S, var txn: Txn, what: String) raises -> Commit:
    """The commit of `txn`; raises `what` (and the conflict) when it
    conflicts."""
    var outcome = apply_txn(store, txn^)
    if outcome.is_err():
        raise Error(what + ": " + String(outcome.conflict()))
    return outcome.commit()


def conflict_of[
    S: Store
](store: S, var txn: Txn, what: String) raises -> Conflict:
    """The conflict of `txn`; raises `what` when it commits."""
    var outcome = apply_txn(store, txn^)
    if outcome.is_ok():
        raise Error(what)
    return outcome.conflict()


def value[S: Store](store: S, key: String) raises -> Optional[Versioned]:
    """The live row of `key`, if it has one."""
    try:
        return store.get(key)
    except e:
        raise Error(_REACHABLE + String(e))


def must_value[S: Store](store: S, key: String, what: String) raises -> Versioned:
    """The live row of `key`; raises `what` when it has none."""
    var row = value(store, key)
    if not row:
        raise Error(what)
    return row.value().copy()


def next_value[S: Store](store: S, counter: String) raises -> UInt64:
    """The value `counter` took in a transaction of one increment."""
    var commit = commit_of(
        store, Txn().next(counter), "a counter increment commits"
    )
    return commit.counters[0]


def changes[S: Store](store: S, after: Revision, limit: Int) raises -> Changes:
    """The feed page after `after`."""
    try:
        return store.changes(after, limit)
    except e:
        raise Error(_REACHABLE + String(e))


def scan_entries[S: Store](store: S, prefix: String) raises -> List[Entry]:
    """The live rows under `prefix`, in key order."""
    try:
        return store.scan_prefix(prefix)
    except e:
        raise Error(_REACHABLE + String(e))


def scan_keys[S: Store](store: S, prefix: String) raises -> List[String]:
    """The live keys under `prefix`, in key order."""
    var rows = scan_entries(store, prefix)
    var keys = List[String]()
    for i in range(len(rows)):
        keys.append(rows[i].key)
    return keys^


def reap[S: Store](store: S) raises -> Int:
    """Runs the reaper; the number of keys it removed."""
    try:
        return store.reap_expired()
    except e:
        raise Error(_REACHABLE + String(e))


struct Drained(Copyable, Movable):
    """Every feed row after a revision, and the cursor to resume from."""

    # The rows, in feed order.
    var rows: List[Change]
    # The cursor after the last row.
    var cursor: Revision

    def __init__(out self, var rows: List[Change], cursor: Revision):
        self.rows = rows^
        self.cursor = cursor


def drain[S: Store](store: S, after: Revision) raises -> Drained:
    """Every feed row after `after`, and the cursor to resume from."""
    var rows = List[Change]()
    var cursor = after
    while True:
        var got = changes(store, cursor, 64)
        cursor = got.cursor
        if len(got.rows) == 0:
            return Drained(rows^, cursor)
        for i in range(len(got.rows)):
            rows.append(got.rows[i].copy())


# --- C8 helpers --------------------------------------------------------------


def c8_keys() -> List[String]:
    """The live keys C8 stores under its prefix, in bytewise order: the prefix
    itself, plain keys, and a key whose multi-byte character sorts after every
    ASCII one."""
    var keys = List[String]()
    keys.append("c8/")
    keys.append("c8/a")
    keys.append("c8/b")
    keys.append("c8/c")
    keys.append("c8/d")
    keys.append("c8/" + String(chr(0xE9)))
    return keys^


def c8_outside() -> List[String]:
    """Keys just outside C8's prefix on both sides: `.` sorts before `/`, and
    `0` and `~` after it."""
    var keys = List[String]()
    keys.append("c8")
    keys.append("c8.z")
    keys.append("c80")
    keys.append("c8~")
    return keys^


def c8_scan(limit: Int) -> ScanRange:
    """A forward scan of all of C8's prefix, `limit` rows a page."""
    return ScanRange.new("c8/", limit)


def page[S: Store](store: S, scan: ScanRange) raises -> ScanPage:
    """One page of `scan`."""
    try:
        return store.scan_range(scan)
    except e:
        raise Error(_REACHABLE + String(e))


def keys_of(scanned: ScanPage) -> List[String]:
    """The keys of the rows of `scanned`."""
    var keys = List[String]()
    for i in range(len(scanned.rows)):
        keys.append(scanned.rows[i].key)
    return keys^


def scan_all[S: Store](store: S, scan: ScanRange) raises -> List[ScanPage]:
    """Every page of `scan`, following each page's token until a page has
    none."""
    var pages = List[ScanPage]()
    pages.append(page(store, scan))
    while True:
        var token = pages[len(pages) - 1].resume.copy()
        if not token:
            break
        if len(pages) > len(c8_keys()) + len(c8_outside()) + 2:
            raise Error(
                "C8 resume: the scan never ends; a token resumes at or before"
                " its own page"
            )
        pages.append(page(store, scan.resume(token.value())))
    return pages^


def assert_pages[
    S: Store
](store: S, scan: ScanRange, expected: List[String], clause: String) raises:
    """Paging `scan` with every limit from 1 to one past the prefix returns
    `expected`, each page full but the last."""
    for limit in range(1, len(c8_keys()) + 2):
        var pages = scan_all(store, scan.with_limit(limit))
        var keys = List[String]()
        for p in range(len(pages)):
            keys.extend(keys_of(pages[p]))
        if not same_strs(keys, expected):
            raise Error(
                clause
                + ": paging with limit "
                + String(limit)
                + " returns each live key of the range once, in order, and"
                " nothing else"
            )
        for p in range(len(pages)):
            if len(pages[p].rows) > limit:
                raise Error(clause + ": a page holds at most the limit")
        for p in range(len(pages) - 1):
            if len(pages[p].rows) != limit:
                raise Error(
                    clause
                    + ": only the last page may be short (expired keys do not"
                    " shorten one)"
                )


def padded(n: UInt64, width: Int) -> String:
    """`n` in decimal, padded on the left with zeros to `width` digits (Rust's
    `{n:0width$}`)."""
    var text = String(n)
    while text.byte_length() < width:
        text = String("0") + text
    return text^
