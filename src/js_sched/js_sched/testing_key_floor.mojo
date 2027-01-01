# =============================================================================
# testing_key_floor.mojo: the rig of the key floor tests (`test_key_floor_a`,
# `test_key_floor_b`, `test_key_floor_c`): the farm of `js_sched.testing_memory`
# with the helpers crates/js-sched/tests/key_floor.rs adds to it.
#
# The port of the helpers of crates/js-sched/tests/key_floor.rs (`Farm::node`,
# `Farm::node_disk`, `Farm::submit_keyed`, `Farm::tick`, `Farm::end`, `starts`,
# `only`, `farm_with_floor_16`). Test-support code: nothing outside the tests
# reads it.
#
# Differences from Rust: the farm is `js_sched.testing_memory.Farm`, taking the
# rule it runs under; the helpers are free functions taking the farm.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.input import Request
from js_sched.scheduler.memory import key_floor, set_size_key
from js_sched.scheduler.view import next_operation, twin
from js_sched.admission.config import LoadConfig
from js_sched.input import Event
from js_sched.testing_memory import Farm, GIB, linux, ok, oom, request
from js_types.sched import Effect, Outcome, Resources, StartLease

# The key every action of these tests shares unless a test says otherwise.
comptime KEY: UInt64 = 0x5EED


def starts_of(effects: List[Effect]) -> List[StartLease]:
    """The `Start`s in `effects`."""
    var out = List[StartLease]()
    for e in effects:
        if e.is_start():
            out.append(e.start.value().copy())
    return out^


def only(starts: List[StartLease]) raises -> StartLease:
    """The one start of `starts`."""
    assert_equal(len(starts), 1, "want one start")
    return starts[0].copy()


def cpu_node(mut f: Farm, name: String, cpus: UInt64, memory_gib: UInt64) raises:
    """Registers the Linux node `name` with `cpus` cores and `memory_gib` GiB."""
    f.up(name, Resources.new(cpus * 1_000, memory_gib * GIB), linux())


def node_disk(
    mut f: Farm, name: String, cpus: UInt64, memory_gib: UInt64, disk_gib: UInt64
) raises:
    """`cpu_node` with `disk_gib` GiB of scratch disk."""
    f.up(
        name,
        Resources.new(cpus * 1_000, memory_gib * GIB).with_disk_bytes(disk_gib * GIB),
        linux(),
    )


def submit_keyed(mut f: Farm, waiter: UInt64, var request: Request, size_key: UInt64) raises:
    """Submits `request`, which starts a new operation, naming that operation
    `size_key` before the submit is fed, as the server does: the first placement
    round sees it."""
    assert_true(not Bool(twin(f.s, request)), "joins a twin")
    var next = next_operation(f.s)
    set_size_key(f.s, next, size_key)
    var effects = f.submit(waiter, request^)
    assert_equal(len(effects), 0)
    assert_true(next_operation(f.s) != next)


def tick(mut f: Farm) -> List[StartLease]:
    """A placement round: every `Start` it makes."""
    return starts_of(f.feed(Event.Tick()))


def end_starts(mut f: Farm, start: StartLease, var outcome: Outcome) -> List[StartLease]:
    """`start` ends with `outcome`, then a placement round: the `Start`s that
    made."""
    return starts_of(f.end(start, outcome^))


def farm_with_floor_16(rule: LoadConfig) raises -> Farm:
    """A farm where an action of key `KEY` was killed at 4 GiB, then at 16: the
    key now floors at 32 GiB (the rest of the test sees the last operation's
    lease done)."""
    var f = Farm(rule)
    cpu_node(f, "big", 8, 64)
    submit_keyed(f, 1, request(1, 4 * GIB), KEY)
    var first = only(tick(f))
    var second = f.killed(first, oom())
    assert_equal(second.resources.memory_bytes, 16 * GIB)
    assert_equal(len(end_starts(f, second, ok())), 0)
    assert_true(key_floor(f.s, KEY).value() == 16 * GIB)
    return f^
