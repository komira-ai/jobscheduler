# =============================================================================
# bar.mojo: what keeps a whole-machine request off a worker (`Bar`): the
# back-offs and the hard bars a caller sets from outside (the scheduler's
# `bar_whole`) or puts back (its `restore_whole`).
#
# The port of crates/js-sched/src/scheduler/whole/bar.rs.
#
# The Rust enum `Bar` is a struct with a tag: `ForLife` is a `comptime`
# member, `Backoff(until)` and `Until(until)` static methods. `holds_at`,
# `is_hard`, `end` and `set_bar`, visible to the Rust scheduler module only,
# are public here: Mojo has no such privacy, and the scheduler of a later step
# calls them. A worker's bars, Rust's `BTreeMap<WorkerId, Bar>`, are a
# `WorkerBars`.
# =============================================================================

from js_types.sched import FarmTime, WorkerId

from ..ordered import OrderedMap

# The tags of `Bar`, in the Rust declaration order.
comptime _BACKOFF: UInt8 = 0
comptime _UNTIL: UInt8 = 1
comptime _FOR_LIFE: UInt8 = 2


struct Bar(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Why, and until when, a whole-machine request is kept off a worker."""

    var _tag: UInt8
    # When the bar ends (exclusive): `Backoff` and `Until` only.
    var _until: FarmTime

    def __init__(out self, *, _tag: UInt8, _until: FarmTime = FarmTime(_v=0)):
        self._tag = _tag
        self._until = _until

    # A hard bar that never ends.
    comptime ForLife = Bar(_tag=_FOR_LIFE, _until=FarmTime(_v=0))

    @staticmethod
    def Backoff(until: FarmTime) -> Self:
        """A back-off until `until` (exclusive): the request makes no mark on
        the worker, and takes it when it is quiet only if no other worker
        could run the request (as a `Fate`'s avoided workers are). The
        scheduler sets none itself: a caller sets it or puts it back from a
        ledger written when a hold could still be given up."""
        return Self(_tag=_BACKOFF, _until=until)

    @staticmethod
    def Until(until: FarmTime) -> Self:
        """A hard bar until `until` (exclusive): the worker is neither marked
        for the request nor granted to it, quiet or not, whatever the other
        workers."""
        return Self(_tag=_UNTIL, _until=until)

    def holds_at(self, now: FarmTime) -> Bool:
        """Whether the bar still holds at `now`."""
        if self._tag == _FOR_LIFE:
            return True
        return now.as_millis() < self._until.as_millis()

    def is_hard(self) -> Bool:
        """Whether the bar keeps the worker from a quiet grant too: every bar
        but a back-off."""
        return self._tag != _BACKOFF

    def end(self) -> FarmTime:
        """When the bar ends (exclusive), the end of time for a bar for
        life."""
        if self._tag == _FOR_LIFE:
            return FarmTime.from_millis(UInt64.MAX)
        return self._until

    def _at_least(self, other: Self) -> Bool:
        """Whether this bar is at least as strong as `other`: a hard bar over
        a back-off, then the later end, then a bar for life over a bar that
        ends at the end of time."""
        if self.is_hard() != other.is_hard():
            return self.is_hard()
        var mine = self.end().as_millis()
        var theirs = other.end().as_millis()
        if mine != theirs:
            return mine > theirs
        return self._tag == _FOR_LIFE or other._tag != _FOR_LIFE

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        return self._tag == _FOR_LIFE or self._until == other._until

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# The bars of one request, by worker.
comptime WorkerBars = OrderedMap[WorkerId, Bar]


def set_bar(mut bars: WorkerBars, var worker: WorkerId, bar: Bar, now: FarmTime):
    """Sets `bar` on `worker` in `bars` at `now`: the worker keeps the
    stronger of the bar it has and `bar` (hard over a back-off, then the later
    end, then a bar for life), takes `bar` if the one it has has ended, and
    keeps the one it has if `bar` has already ended."""
    var old = bar
    var had = bars.get(worker)
    if had:
        old = had.value()
    var stronger = old._at_least(bar) or not bar.holds_at(now)
    var kept = bar
    if old.holds_at(now) and stronger:
        kept = old
    bars.insert(worker^, kept)
