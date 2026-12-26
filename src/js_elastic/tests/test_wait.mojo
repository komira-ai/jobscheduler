# =============================================================================
# test_wait.mojo: awaiting a catalog on the calling thread (`block_on`,
# `ReadyCatalog`).
#
# The port of the test of crates/js-elastic/src/wait.rs. Mojo has no wakers, so
# a future that is not ready is polled again at once. A cancelled token ends
# the wait of a future that is not ready, with the text the contract fixes.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken

from js_elastic import (
    CatalogFuture,
    ProviderError,
    ReadyCatalog,
    Offer,
    block_on,
)


struct Later(CatalogFuture, Movable):
    """A future that is not ready `left` times and then ready with no offers;
    `polls` counts every poll and is shared with the test."""

    var left: Int
    var polls: ArcPointer[Int]

    def __init__(out self, left: Int, polls: ArcPointer[Int]):
        self.left = left
        self.polls = polls.copy()

    def poll(
        mut self, cancel: CancellationToken
    ) raises ProviderError -> Optional[List[Offer]]:
        self.polls[] += 1
        if self.left == 0:
            return Optional[List[Offer]](List[Offer]())
        self.left -= 1
        return Optional[List[Offer]]()


def _outcome[F: CatalogFuture](var future: F, cancel: CancellationToken) -> String:
    """The text of the error `block_on` raises; `<no raise>` when it
    returns."""
    try:
        _ = block_on(future^, cancel)
    except e:
        return String(e)
    return "<no raise>"


def test_a_pending_future_is_polled_again_after_its_wake() raises:
    """A ready future is polled once, and a future not ready twice is polled
    again after each miss and its output returned on the third poll; catches
    a wait that returns before the future is ready or stops polling."""
    var first = ArcPointer[Int](0)
    var offers = block_on(Later(0, first), CancellationToken.never())
    assert_equal(len(offers), 0)
    assert_equal(first[], 1)
    var second = ArcPointer[Int](0)
    _ = block_on(Later(2, second), CancellationToken.never())
    assert_equal(second[], 3)


def test_block_on_on_a_cancelled_token_raises_the_cancellation() raises:
    """A future that is not ready on a cancelled token ends the wait with the
    cancellation error and its reason, after one poll; catches a wait that
    spins on a cancelled token."""
    var token = CancellationToken.new()
    token.cancel("stop")
    var polls = ArcPointer[Int](0)
    assert_equal(
        _outcome(Later(5, polls), token),
        "the catalog call was cancelled: stop",
    )
    assert_equal(polls[], 1)


def test_block_on_returns_a_ready_future_on_a_cancelled_token() raises:
    """A future that is ready answers even on a cancelled token; catches a
    wait that refuses a finished call."""
    var token = CancellationToken.new()
    token.cancel("stop")
    var polls = ArcPointer[Int](0)
    var offers = block_on(Later(0, polls), token)
    assert_equal(len(offers), 0)
    assert_equal(_outcome(ReadyCatalog.offers(List[Offer]()), token), "<no raise>")


def test_a_failed_catalog_raises_its_error_through_block_on() raises:
    """`ReadyCatalog.failed` raises its error, with its text, through
    `block_on`; catches a failure read as an empty catalog."""
    assert_equal(
        _outcome(
            ReadyCatalog.failed(ProviderError("the list is not complete")),
            CancellationToken.never(),
        ),
        "the list is not complete",
    )


def test_a_ready_catalog_answers_once_and_then_says_it_was_taken() raises:
    """A ready catalog answers its first poll and raises the taken error on a
    poll after that; catches a catalog that answers twice."""
    var catalog = ReadyCatalog.offers(List[Offer]())
    var token = CancellationToken.never()
    var first = catalog.poll(token)
    assert_true(Bool(first))
    assert_equal(len(first.value()), 0)
    assert_equal(_poll_text(catalog, token), "the catalog was already taken")
    var failed = ReadyCatalog.failed(ProviderError("down"))
    assert_equal(_poll_text(failed, token), "down")
    assert_equal(_poll_text(failed, token), "the catalog was already taken")


def _poll_text(mut catalog: ReadyCatalog, token: CancellationToken) -> String:
    """The error text of one poll; `<no raise>` when the poll answers."""
    try:
        _ = catalog.poll(token)
    except e:
        return String(e)
    return "<no raise>"


def main() raises:
    test_a_pending_future_is_polled_again_after_its_wake()
    test_block_on_on_a_cancelled_token_raises_the_cancellation()
    test_block_on_returns_a_ready_future_on_a_cancelled_token()
    test_a_failed_catalog_raises_its_error_through_block_on()
    test_a_ready_catalog_answers_once_and_then_says_it_was_taken()
    print("test_wait: PASS")
