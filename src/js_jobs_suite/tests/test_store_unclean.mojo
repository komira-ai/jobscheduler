# =============================================================================
# test_store_unclean.mojo: the set of hosts whose last listing was not clean
# (`unclean_nodes`), kept between calls and brought up to date from the feed of
# a store that tells its head.
#
# The port of the four tests of the `tests` module of
# crates/js-jobs/src/store/unclean.rs.
#
# Differences from the Rust tests:
# - The store is a `Rig` over the in-memory fake, whose job store is over an
#   `Interfere[Shared[Fake]]` (Rust's `Interfere<Fake>`); another server is
#   `rig.other()`, a second job store over the same store.
# - A write of a row through the store (Rust's `store.txn(..)`) is made on the
#   wrapped store (`rig.store[].inner()`), past the interference.
# - Rust's `Err(JobStoreError::Store(_))` is a `JobStoreError` read with
#   `is_store()`; Rust's `matches!` on the read log is `is_scan()`.
# =============================================================================

from js_jobs import RandomIds
from js_jobs._ordered import OrderedMap, OrderedSet
from js_jobs.error import JobStoreError
from js_jobs.keys import NODE
from js_jobs.keys import node as node_key
from js_jobs.node import NodeHello
from js_jobs.store.unclean import FEED_PAGE
from js_state import Cond, Flaw, Txn
from js_state_conformance import Backend, FakeBackend
from js_types import HostId
from js_wire import Phase

from js_jobs_suite.fixtures import host
from js_jobs_suite.harness import Rig, rig


def _hello() -> NodeHello:
    """A hello with no session, in `pool`."""
    return NodeHello(
        session=None,
        pool=String("pool"),
        claim=None,
        shape=None,
        labels=OrderedMap[String, String](),
        phase=Phase.Serving,
        agent_process=None,
        agent_version=None,
        swap_bytes=None,
        agent_start_secs=None,
        silence_limit_ms=None,
    )


def _written_elsewhere[
    B: Backend
](r: Rig[B], on: HostId, clean: Bool) raises:
    """Writes `on`'s row through another job store over the store (another
    server), saying its last listing was `clean`."""
    var other = r.other()
    var row = other.hello_node(on, _hello())
    var state = row.record.state.copy()
    state.last_listing_clean = clean
    var settled = other.settle_node(row, state^)
    if settled is None:
        raise Error("settles at the version")


def _set(*hosts: HostId) -> OrderedSet[HostId]:
    """The set of `hosts`."""
    var out = OrderedSet[HostId]()
    for h in hosts:
        _ = out.insert(h.copy())
    return out^


def _expect_unclean[
    B: Backend
](r: Rig[B], want: OrderedSet[HostId], what: String) raises:
    """Raises unless `unclean_nodes` answers `want`."""
    var got = r.jobs.unclean_nodes()
    if not (got == want):
        raise Error(what + ": the unclean hosts are not the ones the rows say")


def _fails[B: Backend](r: Rig[B]) -> Bool:
    """Whether `unclean_nodes` raised a store error."""
    try:
        _ = r.jobs.unclean_nodes()
        return False
    except e:
        return e.is_store()


def test_another_servers_write_is_read_from_the_feed() raises:
    """The rows the feed names since the last call are read again, and only
    those. Catches a set that misses another server's write."""
    var r = rig(FakeBackend(Flaw.NONE))
    _expect_unclean(r, OrderedSet[HostId](), "the first call")
    var a = host("host-a")
    _written_elsewhere(r, a, False)
    _ = r.store[].take_reads()
    _expect_unclean(r, _set(a), "after another server's write")
    var reads = r.store[].take_reads()
    for i in range(len(reads)):
        if reads[i].is_scan():
            raise Error("the rows were scanned again: " + String(reads[i]))


def test_a_row_this_build_cannot_read_counts_as_no_row() raises:
    """A row this build cannot read is not counted as unclean, and does not
    fail the call, when the feed names it: such a row counts as no row, as in a
    scan of every row. Catches a row this build cannot read counted as unclean,
    or failing the call."""
    var r = rig(FakeBackend(Flaw.NONE))
    var a = host("host-a")
    _written_elsewhere(r, a, False)
    _expect_unclean(r, _set(a), "before the garbage")
    var garbage = List[UInt8]()
    garbage.extend(Span(String("not a row").as_bytes()))
    var inner = r.store[].inner()
    var done = inner[].txn(Txn().put(node_key(a), garbage^, Cond.any()))
    if not done.is_ok():
        raise Error("no conflict")
    _expect_unclean(r, OrderedSet[HostId](), "after the garbage")


def test_a_long_or_trimmed_feed_reads_every_row_again() raises:
    """More node rows since the last call than one page holds, or a feed
    trimmed past the last call, reads every row again. Catches a set brought up
    to date from part of the feed."""
    var r = rig(FakeBackend(Flaw.NONE))
    _expect_unclean(r, OrderedSet[HostId](), "the first call")
    var a = host("host-a")
    _written_elsewhere(r, a, False)
    var many = Txn()
    for n in range(FEED_PAGE + 1):
        var x = List[UInt8]()
        x.append(UInt8(ord("x")))
        many = many^.put(String(NODE) + "other-" + String(n), x^, Cond.any())
    var inner = r.store[].inner()
    var done = inner[].txn(many^)
    if not done.is_ok():
        raise Error("no conflict")
    _expect_unclean(r, _set(a), "after a long feed")

    var b = host("host-b")
    _written_elsewhere(r, b, False)
    var head = r.store[].head()
    if head is None:
        raise Error("a head")
    _ = r.store[].trim_feed(head.value())
    _expect_unclean(r, _set(a, b), "after a trimmed feed")


def test_a_read_that_fails_fails_the_call() raises:
    """A failed read of the head or of a row the feed names fails the call, and
    the next call reads what it missed. Catches a set answered from rows the
    store could not read."""
    var r = rig(FakeBackend(Flaw.NONE))
    _expect_unclean(r, OrderedSet[HostId](), "the first call")
    r.store[].fail_next_head()
    if not _fails(r):
        raise Error("a failed read of the head did not fail the call")
    var a = host("host-a")
    _written_elsewhere(r, a, False)
    r.store[].fail_read_after(0)
    if not _fails(r):
        raise Error("a failed read of a row did not fail the call")
    _expect_unclean(r, _set(a), "the call after the failures")


def main() raises:
    test_another_servers_write_is_read_from_the_feed()
    test_a_row_this_build_cannot_read_counts_as_no_row()
    test_a_long_or_trimmed_feed_reads_every_row_again()
    test_a_read_that_fails_fails_the_call()
    print("test_store_unclean: PASS")
