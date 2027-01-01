# =============================================================================
# curve_book.mojo: the curves and wall-minute P90s a scheduler admits by, kept
# in the scheduler.
#
# Not a port of a Rust file. Rust's `Scheduler::with_curves` stores an
# `Arc<dyn CurveSource + Send + Sync>`, which a test fills and changes after it
# is installed (the `Curves` of tests/load_curves/mod.rs). Mojo has no trait
# objects, and a generic `Scheduler` would make every free function over it
# generic, so the scheduler holds one concrete `CurveBook`, a `CurveSource`
# over its own maps. A caller changes the curves through the scheduler's
# `curves` field (`set_curve`, `set_life`, ...), where Rust changes the shared
# source.
#
# A key has its own curve (and its own life) if one was set; otherwise the
# curve (life) set for every key answers, if any. An empty book is `NoCurves`:
# no key has a curve or a life, so every key is charged flat.
# =============================================================================

from js_sched.ordered import OrderedMap
from js_types.sched import WorkKey
from js_types.sched.usage import Curve, CurveSource


struct CurveBook(Copyable, Movable, CurveSource):
    """The curves and the P90 wall minutes of the keys a scheduler admits, by
    key, with an optional one for every key; they can be changed while the
    scheduler runs."""

    # The curve of each key that has its own.
    var _curves: OrderedMap[WorkKey, Curve]
    # The P90 of the wall minutes of each key that has its own.
    var _lives: OrderedMap[WorkKey, UInt32]
    # The curve of every key without its own.
    var _all: Optional[Curve]
    # The P90 of the wall minutes of every key without its own.
    var _life_all: Optional[UInt32]

    def __init__(out self):
        """The book that knows no curve and no life."""
        self._curves = OrderedMap[WorkKey, Curve]()
        self._lives = OrderedMap[WorkKey, UInt32]()
        self._all = Optional[Curve]()
        self._life_all = Optional[UInt32]()

    def set_curve(mut self, var key: WorkKey, var curve: Curve):
        """Sets the curve of `key`, replacing any it had."""
        self._curves.insert(key^, curve^)

    def remove_curve(mut self, key: WorkKey) -> Bool:
        """Takes the own curve of `key` out; answers whether it had one."""
        return Bool(self._curves.remove(key))

    def set_all(mut self, var curve: Curve):
        """Sets the curve of every key without its own."""
        self._all = Optional[Curve](curve^)

    def set_life(mut self, var key: WorkKey, minutes: UInt32):
        """Sets the P90 of the wall minutes of `key`."""
        self._lives.insert(key^, minutes)

    def set_life_all(mut self, minutes: UInt32):
        """Sets the P90 of the wall minutes of every key without its own."""
        self._life_all = Optional[UInt32](minutes)

    def curve(self, key: WorkKey) -> Optional[Curve]:
        """The curve of `key` if it has its own, else the one of every key,
        else empty."""
        var own = self._curves.get(key)
        if own:
            return own^
        return self._all.copy()

    def wall_minutes_p90(self, key: WorkKey) -> Optional[UInt32]:
        """The P90 of the wall minutes of `key` if it has its own, else the
        one of every key, else empty."""
        var own = self._lives.get(key)
        if own:
            return own^
        return self._life_all.copy()
