# =============================================================================
# record_book.mojo: what the recorder keeps beside the engine: each host's
# predictions of its sum waiting for the reading they are compared with.
#
# The port of the data of crates/js-sched-placer/src/recorder.rs (the part
# before `impl Engine`): `Predicted`, `Waiting` (`expire`, `due`, `keep`,
# `meet`, `placed`), `RecordBook`, `slot` and `spacing_ms`. The walks that keep the
# predictions (`record_walk`, `record_cpu`, `record_memory`, `waiting_of`,
# `record_placed`, `record_placed_by_walk`, `cpu_heard`, `record_heard`) read the engine and are not
# here.
#
# As a walk begins, each host with a sum and a reading keeps, for each of
# `record_offsets_ms()` (now, 60 s, 300 s and 900 s ahead), what the sum says
# the host holds then, with the moment it is for, by two definitions
# (`RecordDefinition.Survivor` and `RecordDefinition.Ended0`). A walk keeps a
# prediction at an offset only once the last it kept there is at least its
# spacing old: the larger of `FRESH_MS` and a sixteenth of how far ahead the
# offset is. The first reading of a host at or after a prediction's moment
# takes it: when the reading is at most `FRESH_MS` after the moment, the pair is
# recorded in the host's `HostErrors` for both definitions; later, it is dropped
# unrecorded. Nothing here places, refuses or charges a job.
#
# Differences from Rust:
#
#   - A figure at each offset (Rust's `Row`, `[u64; 4]`) is a `List[UInt64]` of
#     four, and the flags of `due` a `List[Bool]` of four; Rust's `row`, which
#     maps a closure over the offsets, is not ported: the caller makes the list
#     with a loop over `record_offsets_ms()`.
#   - The eight queues of `Waiting` are a `List` of eight `List`s, taken from
#     the front with `pop(0)`; `kept_ms` is a `List` of eight `Optional`s.
#   - A host's entry of `RecordBook.hosts` is a `Known`: the jobs the host's
#     predictions knew on it (a sorted set) and its `Waiting`.
#   - Public here: Mojo has no crate privacy.
# =============================================================================

from js_sched.ordered import OrderedMap
from js_sizing import JobCurve
from js_types import HostId, JobId

from .curves import (
    HostErrors,
    Predictions,
    RecordDefinition,
    RecordResource,
    record_offsets_ms,
)
from .memory_shadow_book import FRESH_MS

# How many offsets a prediction is kept at: the length of `record_offsets_ms()`.
comptime OFFSETS: Int = 4


@fieldwise_init
struct Predicted(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """One prediction waiting for what it is compared with: the moment it is
    for, and what each definition predicted there."""

    var for_ms: UInt64
    """The moment the prediction is for, in milliseconds."""
    var ended0: UInt64
    """What `RecordDefinition.Ended0` predicted."""
    var survivor: UInt64
    """What `RecordDefinition.Survivor` predicted."""

    def __eq__(self, other: Self) -> Bool:
        return self.for_ms == other.for_ms and self.ended0 == other.ended0 and self.survivor == other.survivor

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the three fields."""
        writer.write(
            "Predicted { for_ms: ", self.for_ms, ", ended0: ", self.ended0, ", survivor: ", self.survivor, " }"
        )


def slot(resource: RecordResource, offset: Int) -> Int:
    """Where the predictions of `resource` at the offset numbered `offset` are
    kept."""
    if resource == RecordResource.Memory:
        return OFFSETS + offset
    return offset


def spacing_ms(offset: Int) -> UInt64:
    """How long the offset numbered `offset` waits between the predictions it
    keeps: the larger of `FRESH_MS` and a sixteenth of how far ahead it is."""
    var sixteenth = record_offsets_ms()[offset] // 16
    if sixteenth > FRESH_MS:
        return sixteenth
    return FRESH_MS


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    var sum = a + b
    if sum < a:
        return UInt64.MAX
    return sum


struct Waiting(Copyable, Movable):
    """The predictions of one host waiting, for each resource and offset, oldest
    first, and when the last at each was kept."""

    var queues: List[List[Predicted]]
    """Eight queues: the CPU's four offsets, then the memory's four (`slot`)."""
    var kept_ms: List[Optional[UInt64]]
    """When the last prediction at each slot was kept."""

    def __init__(out self):
        """Nothing waiting, nothing kept."""
        self.queues = List[List[Predicted]]()
        self.kept_ms = List[Optional[UInt64]]()
        for _ in range(2 * OFFSETS):
            self.queues.append(List[Predicted]())
            self.kept_ms.append(Optional[UInt64]())

    def is_empty(self) -> Bool:
        """Whether no prediction waits."""
        for queue in self.queues:
            if len(queue) > 0:
                return False
        return True

    def expire(mut self, now_ms: UInt64):
        """Drops each prediction a reading heard at `now_ms` or later could only
        meet too late (`FRESH_MS` past its moment): it would be dropped
        unrecorded, so a host whose agent has gone silent does not keep one for
        every walk."""
        for i in range(len(self.queues)):
            var kept = List[Predicted]()
            for predicted in self.queues[i]:
                if _sat_add(predicted.for_ms, FRESH_MS) >= now_ms:
                    kept.append(predicted)
            self.queues[i] = kept^

    def due(self, resource: RecordResource, now_ms: UInt64) -> List[Bool]:
        """Which offsets of `resource` keep a prediction at a walk at `now_ms`:
        those whose last is at least their spacing old, or that kept none."""
        var out = List[Bool]()
        for offset in range(OFFSETS):
            var kept = self.kept_ms[slot(resource, offset)]
            if kept:
                out.append(now_ms >= _sat_add(kept.value(), spacing_ms(offset)))
            else:
                out.append(True)
        return out^

    def keep(
        mut self,
        resource: RecordResource,
        now_ms: UInt64,
        due: List[Bool],
        ended0: List[UInt64],
        survivor: List[UInt64],
    ):
        """Keeps, at each offset `due` names, the prediction of a walk at
        `now_ms`: `ended0` and `survivor` there, for the walk's time plus the
        offset."""
        var offsets = record_offsets_ms()
        for offset in range(OFFSETS):
            if not due[offset]:
                continue
            var at = slot(resource, offset)
            self.queues[at].append(Predicted(_sat_add(now_ms, offsets[offset]), ended0[offset], survivor[offset]))
            self.kept_ms[at] = Optional[UInt64](now_ms)

    def placed(mut self, now_ms: UInt64, memory: JobCurve):
        """Takes a job placed at `now_ms` whose memory is charged `memory` from
        age 0 into what waits: each memory prediction is raised by that curve at
        its moment less `now_ms` (at age 0 for a moment already past), by both
        definitions, and every CPU prediction is dropped."""
        for offset in range(OFFSETS):
            var cpu = slot(RecordResource.Cpu, offset)
            self.queues[cpu] = List[Predicted]()
            self.kept_ms[cpu] = Optional[UInt64]()
            var at = slot(RecordResource.Memory, offset)
            for i in range(len(self.queues[at])):
                var predicted = self.queues[at][i]
                var after = UInt64(0)
                if predicted.for_ms > now_ms:
                    after = predicted.for_ms - now_ms
                var held = memory.value_at(after)
                predicted.ended0 = _sat_add(predicted.ended0, held)
                predicted.survivor = _sat_add(predicted.survivor, held)
                self.queues[at][i] = predicted

    def meet(mut self, resource: RecordResource, observed: UInt64, at_ms: UInt64, mut errors: HostErrors):
        """Takes the predictions of `resource` whose moment `observed`, seen at
        `at_ms`, is at or after, recording in `errors` each that is at most
        `FRESH_MS` before it."""
        for offset in range(OFFSETS):
            var at = slot(resource, offset)
            while len(self.queues[at]) > 0:
                var predicted = self.queues[at][0]
                if predicted.for_ms > at_ms:
                    break
                _ = self.queues[at].pop(0)
                if at_ms - predicted.for_ms <= FRESH_MS:
                    errors.add(resource, offset, RecordDefinition.Ended0, observed, predicted.ended0)
                    errors.add(resource, offset, RecordDefinition.Survivor, observed, predicted.survivor)


struct Known(Copyable, Movable):
    """What the recorder keeps of one host: the jobs its predictions knew on it
    and the predictions waiting."""

    var knew: List[JobId]
    """The jobs the host's predictions knew on the host: a sorted set."""
    var waiting: Waiting
    """The host's predictions waiting."""

    def __init__(out self, var knew: List[JobId], var waiting: Waiting):
        """A host that knew `knew` and waits for `waiting`."""
        self.knew = knew^
        self.waiting = waiting^


struct RecordBook(Copyable, Movable):
    """What the recorder keeps beside the engine."""

    var hosts: OrderedMap[HostId, Known]
    """Each host's predictions waiting, with the jobs they knew on the host."""
    var view: Predictions
    """The records `/metrics` reads."""

    def __init__(out self):
        """No host, no record."""
        self.hosts = OrderedMap[HostId, Known]()
        self.view = Predictions()
