# =============================================================================
# test_history_page.mojo: one page of the history for a reader that comes back for
# the next, and the text of a cursor.
#
# The port of the page tests of crates/js-usage/src/history/tests.rs:
# ended_rows_after_resumes_exactly_after_the_cursor,
# a_page_is_the_half_open_window_of_ends, the_filters_apply_before_the_limit,
# a_page_reads_past_scan_pages_and_unreadable_rows,
# a_scan_that_fails_fails_the_page and
# a_key_reads_back_from_its_text_and_other_text_is_refused.
#
# Catches: a cursor read as included (a row twice), a cursor that skips the other
# rows of its end, a last page that still points to a next; an included upper end,
# an excluded lower one, a cursor that drags the window back; a filter applied after
# the limit cut the page; a page cut at the first scan page, unreadable rows
# counted; a failed scan read as a shorter page; a cursor a client can bend (a
# signed or short end that reads as another key) and a text that panics.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_state import Fake, Store
from js_types import HostId
from js_usage import (
    AllocationId,
    ENDED_PREFIX,
    EndedHistory,
    EndedKey,
    EndedPage,
    EndedQuery,
    EndedRow,
    ended_key,
)
from js_usage.history_kit import (
    alloc,
    bare,
    host_id,
    key_of,
    many,
    on_host,
    put_all,
    put_raw,
    query,
    u8,
)
from js_usage.history_row import encode
from js_usage.testkit import Wrapped, fresh_fake, fresh_sqlite


def _named(page: EndedPage) -> List[String]:
    """The `end:id` of each row of `page`."""
    var out = List[String]()
    for i in range(len(page.rows)):
        out.append(String(page.rows[i].actual_end) + ":" + page.rows[i].id.as_str())
    return out^


def _strs(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _next_is(page: EndedPage, end: UInt64, id: String) -> Bool:
    return Bool(page.next) and page.next.value() == key_of(end, id)


def _cursor_resumes_exactly_after[S: Store](store: ArcPointer[S]) raises:
    var rows = List[EndedRow]()
    rows.append(bare(10, "a"))
    rows.append(bare(20, "a"))
    rows.append(bare(20, "b"))
    rows.append(bare(30, "a"))
    rows.append(bare(40, "a"))
    put_all(store, rows)
    var history = EndedHistory(store)
    var first = history.page(query(Optional[EndedKey](), 2))
    assert_true(_named(first) == _strs("10:a", "20:a"))
    assert_true(_next_is(first, 20, "a"))
    var later = List[EndedRow]()
    later.append(bare(15, "z"))
    later.append(bare(35, "z"))
    put_all(store, later)
    var second = history.page(query(first.next, 2))
    assert_true(_named(second) == _strs("20:b", "30:a"))
    assert_true(_next_is(second, 30, "a"))
    var last = history.page(query(second.next, 2))
    assert_true(_named(last) == _strs("35:z", "40:a"))
    assert_false(Bool(last.next))
    var after_all = history.page(query(Optional[EndedKey](key_of(40, "a")), 2))
    assert_true(after_all == EndedPage.empty())


def test_ended_rows_after_resumes_exactly_after_the_cursor() raises:  # (ported)
    _cursor_resumes_exactly_after(fresh_fake())
    _cursor_resumes_exactly_after(fresh_sqlite())


def _page_is_the_half_open_window[S: Store](store: ArcPointer[S]) raises:
    var rows = List[EndedRow]()
    rows.append(bare(19, "a"))
    rows.append(bare(20, "a"))
    rows.append(bare(39, "a"))
    rows.append(bare(40, "a"))
    rows.append(bare(UInt64.MAX, "a"))
    put_all(store, rows)
    var history = EndedHistory(store)
    var window = query(Optional[EndedKey](), 10)
    window.from_ms = 20
    window.before_ms = Optional[UInt64](40)
    var page = history.page(window)
    assert_true(_named(page) == _strs("20:a", "39:a"))
    var behind = window.copy()
    behind.after = Optional[EndedKey](key_of(5, "a"))
    assert_true(history.page(behind) == page)
    var open = query(Optional[EndedKey](), 10)
    open.from_ms = 40
    var rest = history.page(open)
    assert_true(_named(rest) == _strs("40:a", String(UInt64.MAX) + ":a"))
    var empty = window.copy()
    empty.before_ms = Optional[UInt64](20)
    assert_true(history.page(empty) == EndedPage.empty())


def test_a_page_is_the_half_open_window_of_ends() raises:  # (ported)
    _page_is_the_half_open_window(fresh_fake())
    _page_is_the_half_open_window(fresh_sqlite())


def _filters_apply_before_the_limit[S: Store](store: ArcPointer[S]) raises:
    var rows = List[EndedRow]()
    rows.append(on_host(1, "a", Optional[String]("h1")))
    rows.append(on_host(2, "b", Optional[String]()))
    rows.append(on_host(3, "c", Optional[String]("h1")))
    rows.append(on_host(4, "d", Optional[String]("h2")))
    rows.append(on_host(5, "e", Optional[String]("h1")))
    rows.append(on_host(6, "f", Optional[String]()))
    rows.append(on_host(7, "g", Optional[String]("h2")))
    put_all(store, rows)
    var history = EndedHistory(store)
    var h2 = query(Optional[EndedKey](), 2)
    h2.host = Optional[HostId](host_id("h2"))
    var page = history.page(h2)
    assert_true(_named(page) == _strs("4:d", "7:g"))
    assert_false(Bool(page.next))
    var h1 = query(Optional[EndedKey](), 2)
    h1.host = Optional[HostId](host_id("h1"))
    page = history.page(h1)
    assert_true(_named(page) == _strs("1:a", "3:c"))
    assert_true(_next_is(page, 3, "c"))
    var one = query(Optional[EndedKey](), 2)
    one.id = Optional[AllocationId](alloc("f"))
    page = history.page(one)
    assert_true(_named(page) == _strs("6:f"))
    assert_false(Bool(page.next))
    var both = one.copy()
    both.host = Optional[HostId](host_id("h1"))
    assert_true(history.page(both) == EndedPage.empty())


def test_the_filters_apply_before_the_limit() raises:  # (ported)
    _filters_apply_before_the_limit(fresh_fake())
    _filters_apply_before_the_limit(fresh_sqlite())


def _page_reads_past_scan_pages[S: Store](store: ArcPointer[S]) raises:
    var id = alloc("x")
    put_raw(store, ended_key(0, id), u8(9))
    put_raw(store, ended_key(500, id), encode(bare(600, "x")))
    put_all(store, many(300))
    var history = EndedHistory(store)
    var page = history.page(query(Optional[EndedKey](), 280))
    assert_equal(len(page.rows), 280)
    assert_equal(page.rows[0].actual_end, UInt64(1))
    assert_true(_next_is(page, 280, "r280"))
    var rest = history.page(query(page.next, 280))
    assert_equal(len(rest.rows), 20)
    assert_false(Bool(rest.next))
    var whole = history.page(query(Optional[EndedKey](), 300))
    assert_equal(len(whole.rows), 300)
    assert_false(Bool(whole.next))
    var short = history.page(query(Optional[EndedKey](), 10))
    assert_equal(len(short.rows), 10)
    assert_true(_next_is(short, 10, "r10"))
    var resumed = history.page(query(short.next, 1))
    assert_true(_named(resumed) == _strs("11:r11"))


def test_a_page_reads_past_scan_pages_and_unreadable_rows() raises:  # (ported)
    _page_reads_past_scan_pages(fresh_fake())
    _page_reads_past_scan_pages(fresh_sqlite())


def _page_fails[S: Store](history: EndedHistory[S]) -> Bool:
    try:
        _ = history.page(query(Optional[EndedKey](), 1_000))
    except e:
        return e.is_store()
    return False


def test_a_scan_that_fails_fails_the_page() raises:  # (ported)
    var store = ArcPointer[Wrapped[Fake]](Wrapped[Fake](fresh_fake()))
    put_all(store, many(300))
    var history = EndedHistory(store)
    for scan in range(1, 3):
        store[].fail_scan_nth(scan)
        assert_true(_page_fails(history), msg="scan " + String(scan))
    assert_equal(len(history.page(query(Optional[EndedKey](), 1_000)).rows), 300)


def test_a_key_reads_back_from_its_text_and_other_text_is_refused() raises:  # (ported)
    var key = key_of(1_234, "7-123")
    assert_equal(key.text(), "00000000000000001234/7-123")
    assert_equal(ENDED_PREFIX + key.text(), ended_key(1_234, key.id))
    var back = EndedKey.parse(key.text())
    assert_true(Bool(back) and back.value() == key)
    var last = key_of(UInt64.MAX, "a")
    var last_back = EndedKey.parse(last.text())
    assert_true(Bool(last_back) and last_back.value() == last)
    assert_true(EndedKey.of(bare(5, "b")) == key_of(5, "b"))
    var refused = _strs(
        "",
        "00000000000000001234",
        "0000000000000001234/a",
        "000000000000000001234/a",
        "+0000000000000001234/a",
        "0000000000000000123x/a",
        "99999999999999999999/a",
        "00000000000000001234/",
        "00000000000000001234/A",
        "00000000000000001234/a/b",
    )
    for i in range(len(refused)):
        assert_false(Bool(EndedKey.parse(refused[i])), msg="text " + refused[i])
    assert_equal(String(key), "00000000000000001234/7-123")


def test_the_values_of_a_listing_compare_by_every_field() raises:
    """A query and a page equal only what they equal in every field; a key's
    order is its end and then its id."""
    var a = query(Optional[EndedKey](), 5)
    assert_true(a == a.copy())
    var changed = a.copy()
    changed.limit = 6
    assert_true(a != changed)
    changed = a.copy()
    changed.from_ms = 1
    assert_true(a != changed)
    changed = a.copy()
    changed.before_ms = Optional[UInt64](1)
    assert_true(a != changed)
    changed = a.copy()
    changed.after = Optional[EndedKey](key_of(1, "a"))
    assert_true(a != changed)
    changed = a.copy()
    changed.host = Optional[HostId](host_id("h"))
    assert_true(a != changed)
    changed = a.copy()
    changed.id = Optional[AllocationId](alloc("a"))
    assert_true(a != changed)
    var page = EndedPage.empty()
    var other = EndedPage.empty()
    other.next = Optional[EndedKey](key_of(1, "a"))
    assert_true(page != other)
    other = EndedPage.empty()
    other.rows.append(bare(1, "a"))
    assert_true(page != other)
    assert_true(key_of(1, "a") != key_of(1, "b"))
    assert_true(key_of(1, "a") != key_of(2, "a"))


def main() raises:
    test_ended_rows_after_resumes_exactly_after_the_cursor()
    test_a_page_is_the_half_open_window_of_ends()
    test_the_filters_apply_before_the_limit()
    test_a_page_reads_past_scan_pages_and_unreadable_rows()
    test_a_scan_that_fails_fails_the_page()
    test_a_key_reads_back_from_its_text_and_other_text_is_refused()
    test_the_values_of_a_listing_compare_by_every_field()
    print("test_history_page: PASS")
