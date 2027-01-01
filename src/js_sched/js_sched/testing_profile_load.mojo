# =============================================================================
# testing_profile_load.mojo: what the tests of admission by per-minute profiles
# through the scheduler's inputs share: short builders for lists of leases, ages
# and curve points, checks of a charge, and the pair of leases of
# `busy_pair`.
#
# Not a port of a Rust file: it holds the small closures and macros the Rust
# test files of `admission_profile.rs` write inline, on the rig of
# `testing_load` (which ports `profile_rig/mod.rs`).
#
# Differences from the Rust code: a charge is checked by `assert_charge`, which
# raises; `busy_pair` answers its count of placed leases through an out
# argument, since the rig cannot be copied into a tuple.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.load import Charge
from js_sched.scheduler.view import charged_ahead
from js_sched.testing_load import GIB, Point, Rig, ahead, cluster, flat_ws, warm
from js_types.sched import LeaseId


def ids(*list: LeaseId) -> List[LeaseId]:
    """The leases given, as a list."""
    var out = List[LeaseId]()
    for l in list:
        out.append(l)
    return out^


def cores(*list: UInt32) -> List[UInt32]:
    """The millicores given, as a list."""
    var out = List[UInt32]()
    for c in list:
        out.append(c)
    return out^


def points(*list: Point) -> List[Point]:
    """The points given, as a list."""
    var out = List[Point]()
    for p in list:
        out.append(p.copy())
    return out^


def gib_points(cores_milli: UInt32, *gibs: UInt64) -> List[Point]:
    """One point per value of `gibs`: `cores_milli` and that many GiB."""
    var out = List[Point]()
    for g in gibs:
        out.append(Point(cores_milli, g * GIB))
    return out^


def assert_charge(got: Optional[Charge], cpu_millis: UInt64, memory_bytes: UInt64) raises:
    """Checks that `got` is the charge of `cpu_millis` and `memory_bytes`."""
    assert_true(Bool(got))
    assert_equal(got.value().cpu_millis, cpu_millis)
    assert_equal(got.value().memory_bytes, memory_bytes)


def assert_ahead(r: Rig, minutes: UInt32, cpu_millis: UInt64, memory_bytes: UInt64) raises:
    """Checks what worker `a` is charged `minutes` minutes ahead."""
    var got = ahead(r, minutes)
    assert_equal(got.cpu_millis, cpu_millis)
    assert_equal(got.memory_bytes, memory_bytes)


def busy_pair_placed(config: LoadConfig, p_bar: UInt64, mut placed: Int) raises -> Rig:
    """The cores and memory of two leases are charged by the curves of `early`
    and `late` (20 minutes at 10 cores, and 60 cores at minute 5 and minute 12),
    both predicted at `p_bar`; `placed` is how many of them one round places."""
    var r = cluster(config)
    var early = cores(
        10_000, 10_000, 10_000, 10_000, 10_000, 60_000, 10_000, 10_000, 10_000, 10_000,
        10_000, 10_000, 10_000, 10_000, 10_000, 10_000, 10_000, 10_000, 10_000, 10_000,
    )
    var late = early.copy()
    late[5] = 10_000
    late[12] = 60_000
    r.set_curve("early", flat_ws(early, GIB), 5)
    r.set_curve("late", flat_ws(late, GIB), 5)
    _ = r.keyed("early", 1_000, 8 * GIB, warm(p_bar, GIB))
    _ = r.keyed("late", 1_000, 8 * GIB, warm(p_bar, GIB))
    placed = len(r.tick())
    return r^
