# =============================================================================
# sizes_profile_curves.mojo: the series a class keeps beside its profiles
# (`RunCurves`, one for each resource), as a server stores and loads them
# (`sizes_stored`).
#
# The port of `crates/js-sched-placer/src/sizes_profile_curves.rs`.
#
# Differences from Rust:
# - `ClassProfile::stored_curves`, `ClassProfile::complete_curves` and
#   `Profiles::settle_curves` are the free functions `stored_curves`,
#   `complete_curves` and `settle_curves`: Mojo cannot add methods to a struct
#   of another module.
# - The three `BTreeSet<Key>` of `Settled` are sorted lists (`set_insert`), and
#   the `BTreeMap<Key, StoredRunCurves>` of rows is an `OrderedMap`.
# - `Settled` compares with `==`, written out.
# =============================================================================

from js_sched.ordered import OrderedMap, set_insert
from js_sizing import Key, StoredRunCurves, TailSpans, completed

from js_placer.sizes_class import ClassProfile
from js_placer.sizes_profile import Profiles


struct Settled(Copyable, Equatable, Movable):
    """What a load made of the series a server kept (`settle_curves`)."""

    var kept: List[Key]
    """The classes that had a series row (some of them are also in `converted`:
    a row that held fewer runs than the class's profiles keep, or runs they no
    longer keep)."""
    var converted: List[Key]
    """The classes whose series were made from their profiles (they had no row,
    or the row held fewer than their profiles keep), which a write stores."""
    var orphans: List[Key]
    """The rows of keys that are no class's."""

    def __init__(out self):
        """Nothing kept, converted or orphaned."""
        self.kept = List[Key]()
        self.converted = List[Key]()
        self.orphans = List[Key]()

    def __eq__(self, other: Self) -> Bool:
        return (
            _same_keys(self.kept, other.kept)
            and _same_keys(self.converted, other.converted)
            and _same_keys(self.orphans, other.orphans)
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def _same_keys(a: List[Key], b: List[Key]) -> Bool:
    """Whether `a` and `b` hold the same keys in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def stored_curves(class_: ClassProfile) -> StoredRunCurves:
    """The series of what the class's runs recorded, as a server keeps them
    beside the class's `StoredClass` (a row of its own, `sizes_stored`)."""
    return StoredRunCurves(class_.cpu_curves.copy(), class_.memory_curves.copy())


def complete_curves(mut class_: ClassProfile, stored: Optional[StoredRunCurves]) -> Bool:
    """Gives the class the series a server kept for it as `stored` (none: it
    kept none), each completed from the class's profile (`js_sizing.completed`):
    a run the profile keeps that the series do not hold is converted from the
    profile's record of it, and a series of a run the profile no longer keeps is
    dropped. Answers whether the class's series are not as `stored` held them,
    so that a write stores them."""
    var had = Bool(stored)
    var held = StoredRunCurves()
    if stored:
        held = stored.value().copy()
    var cpu = completed(held.cpu, class_.cpu, TailSpans())
    var memory = completed(held.memory, class_.memory, class_.memory_spans)
    var same = cpu == held.cpu and memory == held.memory
    class_.cpu_curves = cpu^
    class_.memory_curves = memory^
    return not (had and same)


def settle_curves(mut profiles: Profiles, var rows: OrderedMap[Key, StoredRunCurves]) -> Settled:
    """Gives every class its series, once every row is read: the series of its
    row in `rows` (`complete_curves`), counting its bytes again. A class with no
    row has its series converted from its profiles."""
    var settled = Settled()
    var keys = profiles.keys()
    for i in range(len(keys)):
        var taken = profiles.classes.take(keys[i])
        if not taken:
            continue
        var class_ = taken.take()
        var stored = rows.remove(keys[i])
        var had = Bool(stored)
        if complete_curves(class_, stored):
            _ = set_insert(settled.converted, keys[i].copy())
        if had:
            _ = set_insert(settled.kept, keys[i].copy())
        profiles.classes.put(keys[i], class_^)
    settled.orphans = rows.keys()
    return settled^
