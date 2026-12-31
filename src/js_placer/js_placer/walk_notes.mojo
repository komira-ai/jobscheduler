# =============================================================================
# walk_notes.mojo: what the last walk of the queued jobs held, backfilled and
# charged.
#
# The port of crates/js-sched-placer/src/last_walk.rs: `Hold`, `Backfilled`,
# `LastWalk`, `Notes` and its three methods (`note_backfilled`,
# `note_walk_end`, `last_walk`). The placement replay measures by these how
# long a job a host was held for waited past the start it was told while a job
# placed behind it ran on. Nothing here places a job or changes what a walk
# does.
#
# Differences from Rust:
#
#   - Rust compiles these under `cfg(test)` or the `test-support` feature; here
#     they always compile.
#   - `Notes.note_walk_end` takes the job each held host is held for as an
#     `OrderedMap[HostId, JobId]` (`holder_jobs`): Rust reads `holder.job` from
#     the walk's `Holders`, which are `Walker`s defined above this module; the
#     caller builds the map from them. A host of `held` without an entry is left
#     out of the last walk, as in Rust.
#   - `Notes.note_backfilled` takes Rust's optional pair as two optionals,
#     `held_host` and `held_for`; the walk is noted only when both are given.
#   - `SchedPlacer.last_walk` and `memory_terms` read the placer and the engine
#     and are not here.
# =============================================================================

from js_sched.ordered import OrderedMap
from js_types import HostId, JobId


@fieldwise_init
struct Hold(Copyable, Movable, Equatable, Writable):
    """A host the walk held for a job that waited."""

    var job: JobId
    """The job the host is held for."""
    var start_ms: UInt64
    """The start the walk told the job there, in milliseconds from the walk."""

    def __eq__(self, other: Self) -> Bool:
        return self.job == other.job and self.start_ms == other.start_ms

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the job and the start."""
        writer.write("Hold { job: ", self.job, ", start_ms: ", self.start_ms, " }")


@fieldwise_init
struct Backfilled(Copyable, Movable, Equatable, Writable):
    """A job the walk placed on a host it held for a job ahead of it."""

    var job: JobId
    """The job placed."""
    var host: HostId
    """The host it was placed on."""
    var held_for: JobId
    """The job the host was held for."""

    def __eq__(self, other: Self) -> Bool:
        return self.job == other.job and self.host == other.host and self.held_for == other.held_for

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the three fields."""
        writer.write("Backfilled { job: ", self.job, ", host: ", self.host, ", held_for: ", self.held_for, " }")


struct LastWalk(Copyable, Movable, Equatable):
    """What one walk held and backfilled."""

    var held: OrderedMap[HostId, Hold]
    """Each host held as the walk ended, with the job it is held for and the
    start told it."""
    var backfilled: List[Backfilled]
    """The jobs the walk placed on a host it held, in the order it placed
    them."""

    def __init__(out self):
        """A walk that held nothing and backfilled nothing (the Rust
        `Default`)."""
        self.held = OrderedMap[HostId, Hold]()
        self.backfilled = List[Backfilled]()

    def __eq__(self, other: Self) -> Bool:
        if len(self.held) != len(other.held) or len(self.backfilled) != len(other.backfilled):
            return False
        for i in range(len(self.held)):
            if self.held.key_at(i) != other.held.key_at(i) or self.held.value_at(i) != other.held.value_at(i):
                return False
        for i in range(len(self.backfilled)):
            if self.backfilled[i] != other.backfilled[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Notes(Copyable, Movable):
    """What the engine keeps of its walks: the jobs the walk under way
    backfilled, and the last walk."""

    var walking: List[Backfilled]
    """The jobs the walk under way placed on a host held for a job ahead of
    it."""
    var last: LastWalk
    """The last walk that ended."""

    def __init__(out self):
        """No walk yet."""
        self.walking = List[Backfilled]()
        self.last = LastWalk()

    def last_walk(self) -> LastWalk:
        """What the last walk of the queued jobs held and backfilled."""
        return self.last.copy()

    def note_backfilled(mut self, job: JobId, held_host: Optional[HostId], held_for: Optional[JobId]):
        """Notes that the walk under way placed `job` on a host held for a job
        ahead of it: `held_host` and `held_for`, the host and that job, when it
        did; nothing is noted when either is empty."""
        if held_host and held_for:
            self.walking.append(Backfilled(job.copy(), held_host.value().copy(), held_for.value().copy()))

    def note_walk_end(mut self, held: OrderedMap[HostId, UInt64], holder_jobs: OrderedMap[HostId, JobId]):
        """Notes that the walk under way ended holding `held`, each host from
        its start for its job of `holder_jobs`: the last walk from here on."""
        var out = LastWalk()
        for i in range(len(held)):
            var host = held.key_at(i)
            var holder = holder_jobs.get(host)
            if holder:
                out.held.insert(host^, Hold(holder.take(), held.value_at(i)))
        out.backfilled = self.walking.copy()
        self.walking = List[Backfilled]()
        self.last = out^
