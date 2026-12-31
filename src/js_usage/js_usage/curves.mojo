# =============================================================================
# curves.mojo: the fitted curves in memory, where admission reads them.
#
# The port of crates/js-usage/src/curves.rs. `ProfileCurves` holds the curves of
# every key the profile store holds, by profile name; `MappedCurves` is the
# `CurveSource` admission reads: it names the profile of a scheduler action key
# with a `KeyMap` and looks the curve up.
#
# Differences from the Rust code:
# - Rust's `ProfileCurves::new(map)` takes the mapping as a boxed closure and
#   is itself the `CurveSource`. Mojo has no trait objects, and a mapping type
#   parameter on `ProfileCurves` would pass into every type that holds one, so
#   `ProfileCurves` is keyed by name alone (`curve_of_name`, `wall_minutes_p90_of`)
#   and `MappedCurves[M: KeyMap]` pairs it with the mapping and is the
#   `CurveSource`. A `KeyMap` is a one-method trait.
# - A copy of a `ProfileCurves` is the same set of curves (the state sits
#   behind an `ArcPointer` and a `SpinMutex`, in the place of the `AtomicU64`
#   and `RwLock` of Rust); the lock is never poisoned.
# - `put`, `touch` and `remove` are `pub(crate)` in Rust; here they are public,
#   for the profile store of this package.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from js_types.sched import WorkKey
from js_types.sched.usage import Curve, CurveSource

from ._ordered import OrderedMap
from .convert import curve_of
from .curve_fit import Fit
from .key import ProfileKey

# A key idle for more than this many days has no curve (the staleness rule of
# `js_sizing`'s `STALE_DAYS`, which a flat estimate follows too).
comptime STALE_DAYS: UInt64 = 60


trait KeyMap(Copyable, Movable, Deinitable):
    """The mapping from a scheduler's action key to the name its profile is kept
    under."""

    def map(self, key: WorkKey) -> Optional[ProfileKey]:
        """The profile name of `key`, or empty for a key that has no profile
        name (it is charged flat)."""
        ...


@fieldwise_init
struct _Held(Copyable, Movable):
    """The curve of one key, the life of its runs and the day it was last
    used."""

    var curve: Curve
    var wall_minutes_p90: UInt32
    var last_used_day: UInt64


struct _CurvesCell(Movable):
    """The curves, the day, and the lock that guards them."""

    var mutex: SpinMutex
    var today: UInt64
    var held: OrderedMap[ProfileKey, _Held]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.today = 0
        self.held = OrderedMap[ProfileKey, _Held]()


struct ProfileCurves(Copyable, Movable):
    """The curves of every key the profile store holds, by profile name.

    The store (`ProfileStore`) fills it when it opens and when a run ends, so a
    read is a map lookup and never touches the state store. A key that is cold
    (fewer than three runs) or idle for more than `STALE_DAYS` days has no
    curve, and the caller charges it flat. A copy is the same set of curves."""

    var _cell: ArcPointer[_CurvesCell]

    def __init__(out self):
        """An empty set of curves; today is day 0."""
        self._cell = ArcPointer[_CurvesCell](_CurvesCell())

    def set_today(self, day: UInt64):
        """Tells the curves what day it is (days since the Unix epoch), for the
        staleness rule. The owner calls it when the day changes."""
        ref cell = self._cell[]
        cell.mutex.lock()
        cell.today = day
        cell.mutex.unlock()

    def put(self, key: ProfileKey, last_used_day: UInt64, fit: Optional[Fit]):
        """Holds the curve of `fit` for `key`, last used on `last_used_day`. No
        fit, and a fit whose curve is too long to be one, hold nothing: any
        curve held for `key` is dropped."""
        var held = Optional[_Held]()
        if fit:
            try:
                var curve = curve_of(fit.value())
                held = Optional[_Held](
                    _Held(
                        curve=curve^,
                        wall_minutes_p90=fit.value().wall_minutes_p90,
                        last_used_day=last_used_day,
                    )
                )
            except:
                pass
        ref cell = self._cell[]
        cell.mutex.lock()
        if held:
            _ = cell.held.insert(key.copy(), held.value().copy())
        else:
            _ = cell.held.remove(key)
        cell.mutex.unlock()

    def touch(self, key: ProfileKey, day: UInt64):
        """Renews `key`: its last-used day becomes `day` unless it is later
        already. A key with no curve held is left alone."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var found = cell.held.get(key)
        if found:
            var held = found.value().copy()
            if day > held.last_used_day:
                held.last_used_day = day
            _ = cell.held.insert(key.copy(), held^)
        cell.mutex.unlock()

    def remove(self, key: ProfileKey):
        """Drops the curve held for `key`."""
        self.put(key, 0, Optional[Fit]())

    def wall_minutes_p90_of(self, name: ProfileKey) -> Optional[UInt32]:
        """The P90 of the wall minutes the runs of the profile `name` lasted, or
        empty when no curve is held for it or it is idle past `STALE_DAYS`: the
        same answer `MappedCurves.wall_minutes_p90` gives for a work key that
        maps to `name`."""
        var held = self._held_by_name(name)
        if held:
            return Optional[UInt32](held.value().wall_minutes_p90)
        return Optional[UInt32]()

    def curve_of_name(self, name: ProfileKey) -> Optional[Curve]:
        """The curve held for the profile `name`, or empty when none is held
        for it or it is idle past `STALE_DAYS`."""
        var held = self._held_by_name(name)
        if held:
            return Optional[Curve](held.value().curve.copy())
        return Optional[Curve]()

    def _held_by_name(self, name: ProfileKey) -> Optional[_Held]:
        """The entry of `name` unless it is stale (idle for more than
        `STALE_DAYS` days)."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var stale_before = UInt64(0)
        if cell.today > STALE_DAYS:
            stale_before = cell.today - STALE_DAYS
        var found = cell.held.get(name)
        cell.mutex.unlock()
        if found and found.value().last_used_day >= stale_before:
            return found^
        return Optional[_Held]()


struct MappedCurves[M: KeyMap](CurveSource, Copyable, Movable):
    """The curves of a `ProfileCurves` as the `CurveSource` admission reads: a
    scheduler action key is named by the `KeyMap`, and a key with no profile
    name, no curve held or an idle curve is charged flat."""

    var _curves: ProfileCurves
    var _map: Self.M

    def __init__(out self, curves: ProfileCurves, var map: Self.M):
        """The source over `curves` (a copy of it is the same set), naming
        profiles by `map`."""
        self._curves = curves.copy()
        self._map = map^

    def curve(self, key: WorkKey) -> Optional[Curve]:
        """The curve held for `key`, or empty."""
        var name = self._map.map(key)
        if not name:
            return Optional[Curve]()
        return self._curves.curve_of_name(name.value())

    def wall_minutes_p90(self, key: WorkKey) -> Optional[UInt32]:
        """The P90 of the wall minutes the runs of `key` lasted, or empty."""
        var name = self._map.map(key)
        if not name:
            return Optional[UInt32]()
        return self._curves.wall_minutes_p90_of(name.value())
