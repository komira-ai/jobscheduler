# =============================================================================
# backend.mojo: the factory a back end gives the conformance suite, and the
# factory of the in-memory fake.
#
# The port of the `Backend` trait of `js_state::conformance`
# (crates/js-state/src/conformance.rs) and of `FakeBackend`
# (crates/js-state/src/fake.rs).
#
# Differences from the Rust code: the Rust `between: &mut dyn FnMut()` is the
# trait `Between` (Mojo has no trait objects), `commit_out_of_order` is generic
# over it and answers the first `Conflict` met, or None, where Rust answers
# `Result<(), Conflict>`; `open` takes the clock by reference and the store it
# makes keeps a copy, which shares the test's time (Rust: `Arc<ManualClock>`);
# `open` and `restart` raise a plain `Error`.
# =============================================================================

from clock import ManualClock

from js_state import Conflict, Fake, Flaw, Store, Txn


trait Between:
    """What a clause runs between the two commits of `commit_out_of_order`."""

    def run(mut self) raises:
        """Runs once, after the second transaction is visible to the store and
        before the first is."""
        ...


trait Backend:
    """Makes stores for the suite."""

    # The store type.
    comptime S: Store

    def open(self, clock: ManualClock) raises -> Self.S:
        """A fresh, empty store whose clock is a copy of `clock` (a copy shares
        the time of `clock`)."""
        ...

    def restart(self, var store: Self.S) raises -> Self.S:
        """Crashes `store` (everything not durable is lost) and opens the same
        durable state again with the same clock."""
        ...

    def commit_out_of_order[
        F: Between
    ](
        self,
        store: Self.S,
        var first: Txn,
        var second: Txn,
        mut between: F,
    ) raises -> Optional[Conflict]:
        """Runs `first` and `second` so that `second` commits before `first`,
        although `first` took the lower revision, calling `between` after
        `second` is visible to the store and before `first` is. A backend that
        cannot interleave (a single writer) commits in order and still calls
        `between` in the middle. Answers the `Conflict` of the first
        transaction that did not apply, or None."""
        ...


struct FakeBackend(Backend, ImplicitlyCopyable):
    """The in-memory fake, with one `Flaw` (`Flaw.NONE` for the correct fake),
    as a conformance back end."""

    comptime S = Fake

    # The defect the fakes this factory makes carry.
    var flaw: Flaw

    def __init__(out self, flaw: Flaw):
        """A factory of fakes with `flaw`."""
        self.flaw = flaw

    def open(self, clock: ManualClock) raises -> Fake:
        """A fresh fake on a copy of `clock`."""
        return Fake.with_flaw(clock.copy(), self.flaw)

    def restart(self, var store: Fake) raises -> Fake:
        """The fake after a crash: what it made durable."""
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
        """Prepares both transactions, finishes `second`, runs `between`, then
        finishes `first`."""
        var lower = store.prepare(first^)
        var higher = store.prepare(second^)
        var done = store.finish(higher^)
        if done.is_err():
            return done.conflict()
        between.run()
        var rest = store.finish(lower^)
        if rest.is_err():
            return rest.conflict()
        return None
