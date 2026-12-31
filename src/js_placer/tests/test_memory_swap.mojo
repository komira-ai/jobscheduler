# =============================================================================
# test_memory_swap.mojo: a host's swap in use in its memory sum, under
# `--placement-curves on` on a host judged by the memory sum: what its jobs pushed
# out to swap is still held, so the host term reads the reading's non-file memory
# and the host's swap in use together (for an agent that does not send the
# actions group's own figure), and a queued job fits only beside both.
#
# The port of crates/js-sched-placer/src/memory_swap_tests.rs. The rig is
# `testing_memory.mojo`'s: host `a` held to 20 GiB, one job of `compile` 30 s old
# on it, 1 GiB for its next 30 s, and a queued job of `compile`, tested by its
# curve, 10 GiB for its first 20 s. On the farm, a host whose jobs' slice sat at
# its cap had pushed 46 to 64 GiB into swap (measured: the host's swap in use,
# read from its own records); once some of its jobs ended, its reading of non-file
# memory fell, and the walk filled the host again by that reading alone.
#
# Differences from Rust:
#
#   - The scene is a `_Scene` struct; a walk's answer is a `_Walked` struct.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobRecord
from js_placer.engine import Engine
from js_placer.engine_hosts import heard
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import queued_of
from js_placer.testing_memory import (
    BIG,
    ROOM,
    MemoryRefusal,
    assert_refusal,
    charge,
    flat_of,
    memory_refusal,
    naming,
    names_of,
    offer_a,
    open_of,
    placed_on,
    running,
    walk,
    world,
)
from js_sizing import GIB
from js_types.sched.usage import NodeLoad

comptime NOW_MS: UInt64 = 5_000_000


struct _Scene(Movable):
    var engine: Engine
    var tables: Tables
    var booked: Booked

    def __init__(out self) raises:
        # Host `a`, named for memory, running one job of `compile` 30 s old.
        var w = world(Curves.On, naming(names_of("a")), names_of("a"), BIG)
        var flat = flat_of("compile", BIG)
        var model = queued_of(w.tables, "model", "compile")
        self.booked = running(w.engine, "a", "run-1", Optional[JobRecord](model^), flat, Optional[UInt64](30_000))
        self.tables = Tables()
        self.engine = w^.split(self.tables)


struct _Walked(Movable):
    var placed: List[String]
    var host_term: Optional[UInt64]
    var refused: Optional[MemoryRefusal]

    def __init__(out self, var placed: List[String], host_term: Optional[UInt64], var refused: Optional[MemoryRefusal]):
        self.placed = placed^
        self.host_term = host_term
        self.refused = refused^


def _hear_swapped(mut engine: Engine, seq: UInt64, used: UInt64, swapped: UInt64, at_ms: UInt64) raises:
    # Host `a` heard at `at_ms` with reading `seq`, which shows `used` bytes of non-file memory and `swapped` bytes of swap in use.
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.memory_working_set_bytes = used
    load.host_swap_used_bytes = swapped
    heard(engine, host("a"), Optional[NodeLoad](load^), at(at_ms))


def _one_walk(mut scene: _Scene, id: String, seq: UInt64, used: UInt64, swapped: UInt64) raises -> _Walked:
    # Walks the queued job `id` of `compile` over host `a` heard at `(used, swapped)`: where it was placed, the readings' correction at offset 0 in the host's sum and the `memory-curve` refusal, if any.
    _hear_swapped(scene.engine, seq, used, swapped, NOW_MS - 1_000 + seq)
    var queued = List[JobRecord]()
    queued.append(queued_of(scene.tables, id, "compile"))
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    var booked = List[Tuple[String, Booked]]()
    booked.append(Tuple[String, Booked](String("a"), scene.booked))
    var decided = walk(scene.engine, queued, open, booked, NOW_MS)
    var refused = memory_refusal(scene.engine, "a")
    var term = Optional[UInt64]()
    var held = charge(scene.engine, "a")
    if held:
        term = Optional[UInt64](UInt64(held.value().correction_at(0)))
    return _Walked(placed_on(decided), term, refused^)


def _refusal(id: String, counted: UInt64) -> Optional[MemoryRefusal]:
    # The `memory-curve` refusal of the queued job `id` at offset 0: `counted` bytes counted, its 10 GiB new and 20 GiB the limit.
    return Optional[MemoryRefusal](MemoryRefusal(id, counted, 10 * GIB, ROOM, 0, 0))


def _assert_walked(got: _Walked, placed: List[String], term: UInt64, refused: Optional[MemoryRefusal]) raises:
    assert_equal(len(got.placed), len(placed))
    for n in range(len(placed)):
        assert_equal(got.placed[n], placed[n])
    assert_equal(got.host_term.value(), term)
    assert_refusal(got.refused, refused)


def _nobody() -> List[String]:
    return List[String]()


def _only(name: String) -> List[String]:
    var out = List[String]()
    out.append(name)
    return out^


# Asserts the farm's refill: host `a` reads 11 GiB in use and no swap, so its host term is 10 GiB
# and a job of `compile` (10 GiB new) is refused as `memory-curve` at offset 0 (11 GiB counted, 10
# GiB new, 20 GiB the limit). Its jobs then push 8 GiB into swap: the reading falls to 3 GiB
# while 8 GiB are in swap, and the next job is refused at the same 11 GiB, the host term still
# 10 GiB. Only once the swap is empty again, with 3 GiB in use, is the host term 2 GiB and a job
# placed. Catches a sum that reads the host's non-file memory alone and fills the host again
# while its swap still holds what its jobs pushed out.
def test_a_host_whose_reading_fell_into_swap_takes_no_job_until_its_swap_empties() raises:
    var host_a = _Scene()
    var in_ram = _one_walk(host_a, "c-1", 1, 11 * GIB, 0)
    _assert_walked(in_ram, _nobody(), 10 * GIB, _refusal("c-1", 11 * GIB))
    var in_swap = _one_walk(host_a, "c-2", 2, 3 * GIB, 8 * GIB)
    _assert_walked(in_swap, _nobody(), 10 * GIB, _refusal("c-2", 11 * GIB))
    var drained = _one_walk(host_a, "c-3", 3, 3 * GIB, 0)
    _assert_walked(drained, _only("c-3@a"), 2 * GIB, Optional[MemoryRefusal]())


# Asserts the bound beside swap in use: with 3 GiB in use, a job of `compile` (10 GiB new) beside
# the running job (1 GiB) is placed with no swap in use (host term 2 GiB) and with 7 GiB of swap
# in use (host term 9 GiB: 10 GiB counted, and 20 GiB with the job, the limit exactly), and
# refused as `memory-curve` at offset 0 with one byte more in swap (10 GiB and a byte counted).
# Catches swap counted with a margin or a multiplier, an off-by-one at the limit, and swap that
# does not count at all.
def test_swap_in_use_counts_byte_for_byte_up_to_the_hosts_memory() raises:
    var first = _Scene()
    var none = _one_walk(first, "c-1", 1, 3 * GIB, 0)
    _assert_walked(none, _only("c-1@a"), 2 * GIB, Optional[MemoryRefusal]())
    var second = _Scene()
    var exactly = _one_walk(second, "c-2", 1, 3 * GIB, 7 * GIB)
    _assert_walked(exactly, _only("c-2@a"), 9 * GIB, Optional[MemoryRefusal]())
    var third = _Scene()
    var over = _one_walk(third, "c-3", 1, 3 * GIB, 7 * GIB + 1)
    _assert_walked(over, _nobody(), 9 * GIB + 1, _refusal("c-3", 10 * GIB + 1))


def main() raises:
    test_a_host_whose_reading_fell_into_swap_takes_no_job_until_its_swap_empties()
    test_swap_in_use_counts_byte_for_byte_up_to_the_hosts_memory()
    print("test_memory_swap: PASS")
