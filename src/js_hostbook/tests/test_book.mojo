# =============================================================================
# test_book.mojo: `HostBook`, the host table the registry reads.
#
# Ports, as far as they read the listing and not a booking, these tests of
# crates/js-provider/tests/book.rs:
#   listing_a_listed_host_keeps_shape_and_booking   (shape half; the booking
#       half needs `start_where`)
#   a_listed_host_shows_its_shape
#   remove_free_unlists_only_a_free_host            (the free half; the booked
#       half needs `start_where`)
# and adds the listing in id order, the memory rules a host is listed with, and
# the growth of the table past its first capacity.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_hostbook import HostBook
from js_types import HostId, MemoryHeadroom, MemoryPercent, Resources, Shape, TextMap


def host(name: String) raises -> HostId:
    return HostId.new(name)


def shape(cpu_millis: UInt64) raises -> Shape:
    return Shape.new(Resources.new(cpu_millis, 1, 0, Optional[String]()), TextMap())


def book() raises -> HostBook:
    var book = HostBook()
    book.insert_host(host("a"), shape(2000))
    book.insert_host(host("b"), shape(2000))
    return book^


def test_listing_a_listed_host_keeps_its_shape() raises:
    """Listing a host again changes neither its shape nor its memory, so a
    caller that lists a host it already holds cannot resize it."""
    var book = book()
    book.insert_host(host("a"), shape(9000))
    book.insert_host_with(host("a"), shape(9000), MemoryHeadroom.new(7, MemoryPercent.new(50)))
    var listed = book.hosts()
    assert_true(listed[0].shape == shape(2000))
    assert_true(listed[0].memory == MemoryHeadroom.full(1))
    assert_true(book.contains(host("a")))
    assert_false(book.contains(host("zz")))


def test_a_listed_host_shows_its_shape() raises:
    """A listed host shows the shape it was listed with, and an unlisted one
    none."""
    var book = book()
    assert_true(book.shape_of(host("a")).value() == shape(2000))
    assert_false(Bool(book.shape_of(host("zz"))))


def test_remove_free_unlists_only_a_listed_host() raises:
    """Removing a listed (free) host unlists it and answers true; an unlisted
    host answers false, and the others stay."""
    var book = book()
    assert_true(book.remove_free(host("b")))
    assert_false(book.contains(host("b")))
    assert_true(book.contains(host("a")))
    assert_false(book.remove_free(host("b")))
    assert_false(book.remove_free(host("zz")))


def test_a_host_listed_with_memory_keeps_it() raises:
    """A host listed with memory rules lists them back, and a host listed
    without lists all of its memory as booked."""
    var book = HostBook()
    var cut = MemoryHeadroom.new(1000, MemoryPercent.new(80))
    book.insert_host_with(host("a"), shape(2000), cut)
    book.insert_host(host("b"), shape(2000))
    var listed = book.hosts()
    assert_true(listed[0].memory == cut)
    assert_true(listed[1].memory == MemoryHeadroom.full(1))


def test_hosts_are_listed_in_id_order_and_free() raises:
    """Hosts come back in id order whatever the order they were listed in,
    each with no lease booked."""
    var book = HostBook()
    book.insert_host(host("c"), shape(3000))
    book.insert_host(host("a"), shape(1000))
    book.insert_host(host("b"), shape(2000))
    var listed = book.hosts()
    assert_equal(len(listed), 3)
    assert_true(listed[0].host == host("a"))
    assert_true(listed[1].host == host("b"))
    assert_true(listed[2].host == host("c"))
    assert_true(listed[2].shape == shape(3000))
    for i in range(3):
        assert_false(Bool(listed[i].leased_to))
        assert_equal(len(listed[i].leases), 0)


def test_an_empty_table_lists_nothing() raises:
    """A new table lists no host."""
    var book = HostBook()
    assert_equal(len(book.hosts()), 0)
    assert_false(book.contains(host("a")))
    assert_false(book.remove_free(host("a")))


def test_the_table_grows_past_its_first_capacity() raises:
    """Twelve hosts are listed, more than the first two capacities hold; each
    is still listed with its shape, in order, and a removed one is gone."""
    var book = HostBook()
    for i in range(12):
        book.insert_host(host("h" + String(100 + i)), shape(UInt64(1000 + i)))
    var listed = book.hosts()
    assert_equal(len(listed), 12)
    for i in range(12):
        assert_true(listed[i].host == host("h" + String(100 + i)))
        assert_true(listed[i].shape == shape(UInt64(1000 + i)))
    assert_true(book.remove_free(host("h105")))
    assert_equal(len(book.hosts()), 11)
    assert_false(book.contains(host("h105")))


def main() raises:
    test_listing_a_listed_host_keeps_its_shape()
    test_a_listed_host_shows_its_shape()
    test_remove_free_unlists_only_a_listed_host()
    test_a_host_listed_with_memory_keeps_it()
    test_hosts_are_listed_in_id_order_and_free()
    test_an_empty_table_lists_nothing()
    test_the_table_grows_past_its_first_capacity()
    print("test_book: PASS")
