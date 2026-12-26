# =============================================================================
# nodes_a.mojo: the first checks of a host's presence row (`node/<host>`): two
# servers beating at once, a lost race, an old epoch's beat, and a row read
# through another server.
#
# The port of the first four checks of crates/js-jobs/src/suite/nodes.rs:
# `two_servers_beating_one_host_at_once_apply_each_beat_once`,
# `a_beat_or_hello_that_loses_its_version_reads_the_row_again`,
# `a_beat_of_an_old_epoch_after_a_newer_hello_is_stale` and
# `a_beat_through_one_server_is_read_by_another`. The other checks of the file
# are in nodes_b.mojo and the helpers in nodes_support.mojo.
#
# Differences from the Rust code:
# - The two racing threads are `fork_join` threads that meet at a `SpinBarrier`
#   (say.mojo) before each beat; each keeps its answer, or the error it was
#   refused with, in a slot of the round, which the check reads once both have
#   joined.
# - The closures `tally`, `counted` and `loaded` are `CountedBeat` (whose
#   `calls` is `tally`'s count) and `_Loaded`; a hook that beats or says hello
#   on a second writer is a `Hook` (hooks.mojo), and the check builds no second
#   writer for it.
# - `assert_eq!` on a tuple is one assertion per member with the same message,
#   and an answer is compared with `==`, which the failure message does not
#   print: the message is Rust's text (and, for `Seen` and lists, the two
#   sides).
# =============================================================================

from std.memory import Pointer

from fork_join import ForkJoinBody, fork_join

from js_state import Store
from js_types import HostId

from js_jobs._eq import _opt_eq
from js_jobs.ids import RandomIds
from js_jobs.node import (
    Beat,
    LoadReading,
    NodeRecord,
    NodeRow,
    NodeState,
)
from js_jobs.store.job_store import JobStore
from js_jobs.store.nodes import NodeUpdate
from js_jobs.keys import node as node_key
from js_state_conformance import Backend

from .beats import CountedBeat, count_of
from .common_nodes import applied_row, kind, row_of
from .common_marks import now
from .fixtures import host, secs
from .harness import rig as open_rig
from .hooks import Hook
from .nodes_support import (
    Seen,
    announced_is,
    announced_same,
    applied_at,
    beat_of,
    hello,
    hello_row,
    live_rows,
    seen,
    seen_beat,
    stored,
)
from .say import SpinBarrier, check, debug_list, expect_eq


struct _Round(Movable):
    """What the two threads of one round of racing beats answered: each its
    beat, or the error it was refused with."""

    var first: Optional[Beat]
    var second: Optional[Beat]
    var first_error: Optional[String]
    var second_error: Optional[String]

    def __init__(out self):
        self.first = None
        self.second = None
        self.first_error = None
        self.second_error = None


struct _Beaters[
    M: Store,
    O: Store,
    mo: Origin[mut=False],
    oo: Origin[mut=False],
    ro: Origin[mut=True],
](ForkJoinBody):
    """Two threads that each wait at the barrier and then beat one host: thread
    0 through the check's own job store with the sequence `seq_one`, thread 1
    through the second server with `seq_two`, each with `CountedBeat`."""

    var main: Pointer[JobStore[Self.M, RandomIds], Self.mo]
    var other: Pointer[JobStore[Self.O, RandomIds], Self.oo]
    var round: Pointer[_Round, Self.ro]
    var node: HostId
    var epoch: UInt64
    var seq_one: UInt64
    var seq_two: UInt64
    var barrier: SpinBarrier

    def __init__(
        out self,
        main: Pointer[JobStore[Self.M, RandomIds], Self.mo],
        other: Pointer[JobStore[Self.O, RandomIds], Self.oo],
        round: Pointer[_Round, Self.ro],
        var node: HostId,
        epoch: UInt64,
        seq_one: UInt64,
        seq_two: UInt64,
        var barrier: SpinBarrier,
    ):
        self.main = main
        self.other = other
        self.round = round
        self.node = node^
        self.epoch = epoch
        self.seq_one = seq_one
        self.seq_two = seq_two
        self.barrier = barrier^

    def run(self, tid: Int) raises:
        self.barrier.wait()
        var update = CountedBeat()
        ref round = self.round[]
        if tid == 0:
            ref jobs = self.main[]
            try:
                var beat = jobs.beat_node(
                    self.node,
                    self.epoch,
                    Optional[UInt64](self.seq_one),
                    update,
                )
                round.first = Optional[Beat](beat^)
            except e:
                round.first_error = Optional[String](String(e))
        else:
            ref jobs = self.other[]
            try:
                var beat = jobs.beat_node(
                    self.node,
                    self.epoch,
                    Optional[UInt64](self.seq_two),
                    update,
                )
                round.second = Optional[Beat](beat^)
            except e:
                round.second_error = Optional[String](String(e))


def _race_beats[
    M: Store, O: Store
](
    main: JobStore[M, RandomIds],
    other: JobStore[O, RandomIds],
    node: HostId,
    epoch: UInt64,
    seq_one: UInt64,
    seq_two: UInt64,
) raises -> Tuple[Beat, Beat]:
    """The answers of two beats of `node` that race: `seq_one` through `main`
    and `seq_two` through `other`, each starting when both are ready."""
    var round = _Round()
    var body = _Beaters(
        Pointer(to=main),
        Pointer(to=other),
        Pointer(to=round),
        node.copy(),
        epoch,
        seq_one,
        seq_two,
        SpinBarrier(2),
    )
    fork_join(body, 2)
    if round.first_error is not None:
        raise Error("answers: " + round.first_error.value())
    if round.second_error is not None:
        raise Error("answers: " + round.second_error.value())
    if round.first is None or round.second is None:
        raise Error("a beat")
    var one = round.first.take()
    var two = round.second.take()
    return Tuple[Beat, Beat](one^, two^)


def _row(beat: Beat) raises -> NodeRow:
    """The row a beat answered with, whatever the answer; raises `a row` when
    it answered none."""
    var row = row_of(beat)
    if row is None:
        raise Error("a row")
    return row.take()


def two_servers_beating_one_host_at_once_apply_each_beat_once[
    B: Backend
](backend: B) raises:
    """Two servers (two job stores over one store) take the beats of one host
    at once, meeting at a barrier before each: of two beats of one (epoch,
    sequence) exactly one is applied and the other is superseded with the row as
    the first wrote it; of two beats of adjacent sequences the newer is always
    applied and the older only before it, so the row's sequence never goes back;
    and every applied beat's update was made on the latest row (none is lost).
    The row's version moves on every round, and an applied beat answers the row
    the store holds. These hold in whatever order the two commits land; the
    races this check meets depend on that order, and
    `a_beat_or_hello_that_loses_its_version_reads_the_row_again` arranges each
    one. Catches, when the race is met, a beat written over a row it did not
    read (`Cond.any`), a lost race that applies its beat anyway, and a version
    answered that is not the row's."""
    var name = String(
        "two_servers_beating_one_host_at_once_apply_each_beat_once"
    )
    var rig = open_rig(backend)
    var other = rig.other()
    var node = host("host-a")
    var epoch = hello_row(rig.jobs, node, hello()).record.epoch
    var applied = 0
    var last = stored(rig.jobs, node)
    for turn in range(1, 41):
        # Even turns race one sequence; odd turns race a sequence and the one
        # after it.
        var seq_one = UInt64(turn) * 2
        var seq_two = UInt64(turn) * 2 + UInt64(turn % 2)
        var pair = _race_beats(rig.jobs, other, node, epoch, seq_one, seq_two)
        var row = stored(rig.jobs, node)
        var kind_one = kind(pair[0])
        var kind_two = kind(pair[1])
        var row_one = _row(pair[0])
        var row_two = _row(pair[1])
        if kind_one == "applied":
            applied += 1
        if kind_two == "applied":
            applied += 1
        var kinds = List[String]()
        kinds.append(kind_one.copy())
        kinds.append(kind_two.copy())
        if seq_one == seq_two:
            var split = (kind_one == "applied" and kind_two == "superseded") or (
                kind_one == "superseded" and kind_two == "applied"
            )
            check(
                split and row_one == row and row_two == row,
                name,
                "round "
                + String(turn)
                + ": not one beat applied and the other superseded by its row",
            )
        else:
            check(
                kind_two == "applied"
                and row_two == row
                and kind_one != "stale-epoch"
                and kind_one != "no-session",
                name,
                "round "
                + String(turn)
                + ": the newer beat was not applied last: "
                + debug_list(kinds),
            )
        check(
            _opt_eq(
                row.record.last_beat,
                applied_at(epoch, Optional[UInt64](seq_two)),
            )
            and last.version < row.version,
            name,
            "round "
            + String(turn)
            + ": the row's beat went back, or its version did not move on",
        )
        last = row^
    check(
        Int(count_of(last)) == applied,
        name,
        "an applied beat's update was made on a row another beat had moved",
    )


def a_beat_or_hello_that_loses_its_version_reads_the_row_again[
    B: Backend
](backend: B) raises:
    """A beat or hello whose write loses its version to another server's commit
    reads the row again and is judged on it: a beat of the sequence the other
    applied is superseded (and its update is not made again), a beat newer than
    the other's is applied over it with its update made on the row the other
    wrote, two beats with no sequence are both applied one after the other, and
    two hellos take two epochs. Catches a lost race answered as applied, an
    update made on the row before the race, and two hellos that share an
    epoch."""
    var name = String(
        "a_beat_or_hello_that_loses_its_version_reads_the_row_again"
    )
    var rig = open_rig(backend)
    var node = host("host-a")
    var epoch = hello_row(rig.jobs, node, hello()).record.epoch
    var tally = CountedBeat()

    # The other server applies a beat of the sequence 5 just before ours does.
    rig.store[].before_next(
        Hook.beat_node(
            node, epoch, Optional[UInt64](5), counted=True, want_applied=True
        )
    )
    var lost = beat_of(rig.jobs, node, epoch, Optional[UInt64](5), tally)
    check(
        _opt_eq(row_of(lost), Optional[NodeRow](stored(rig.jobs, node)))
        and tally.calls == 1,
        name,
        "a superseded beat's answer is not the row, or its update was made again",
    )
    expect_eq(
        seen(lost),
        Seen("superseded", 1, applied_at(epoch, Optional[UInt64](5))),
        name,
        "a beat that lost to its own sequence was not superseded",
    )

    rig.store[].before_next(
        Hook.beat_node(
            node, epoch, Optional[UInt64](6), counted=True, want_applied=True
        )
    )
    var won = beat_of(rig.jobs, node, epoch, Optional[UInt64](7), tally)
    expect_eq(
        seen(won),
        Seen("applied", 3, applied_at(epoch, Optional[UInt64](7))),
        name,
        "a newer beat was not applied over the row the other wrote",
    )
    check(
        tally.calls == 3,
        name,
        "a newer beat was not applied over the row the other wrote",
    )

    rig.store[].before_next(
        Hook.beat_node(
            node, epoch, Optional[UInt64](), counted=True, want_applied=True
        )
    )
    var counted = CountedBeat()
    var unsequenced = beat_of(rig.jobs, node, epoch, Optional[UInt64](), counted)
    expect_eq(
        seen(unsequenced),
        Seen("applied", 5, applied_at(epoch, Optional[UInt64](7))),
        name,
        "two beats with no sequence were not both applied, or one moved the sequence",
    )

    rig.store[].before_next(Hook.hello_node(node, hello()))
    var second = hello_row(rig.jobs, node, hello())
    check(
        second.record.epoch == epoch + 2
        and stored(rig.jobs, node) == second,
        name,
        "a hello that lost to another did not take the epoch after it",
    )

    # Two first hellos of a host with no row: the one that loses the absence
    # takes epoch 2.
    var fresh = host("host-new")
    rig.store[].before_next(Hook.hello_node(fresh, hello(), want_epoch=1))
    var late = hello_row(rig.jobs, fresh, hello())
    check(
        late.record.epoch == 2 and stored(rig.jobs, fresh) == late,
        name,
        "two first hellos took one epoch",
    )


struct _Loaded(NodeUpdate, Copyable, Movable):
    """An update that counts the beat as `CountedBeat` does and also records a
    load reading of sequence 3, with the first listing no longer pending and
    the last listing not clean."""

    var tally: CountedBeat

    def __init__(out self):
        self.tally = CountedBeat()

    def update(mut self, record: NodeRecord) -> NodeState:
        var state = self.tally.update(record)
        var reading = LoadReading.default()
        reading.seq = 3
        state.load = Optional[LoadReading](reading^)
        state.first_listing_pending = False
        state.last_listing_clean = False
        return state^


def a_beat_of_an_old_epoch_after_a_newer_hello_is_stale[
    B: Backend
](backend: B) raises:
    """A hello gives the host the next epoch and starts its session afresh: the
    first listing pending, no load, no beat applied, no container missed, while
    the listing-clean flag stays. A beat of an epoch a later hello passed is
    `Beat.stale_epoch`, one of an epoch no hello gave is `Beat.no_session`, and
    so is a beat of a host with no row; none of them writes or calls its
    update. A hello resets the sequence: the new epoch's first beat is applied
    whatever the old epoch's last. Catches an old session's beat applied after a
    newer hello, a sequence carried across a hello, and a hello that keeps the
    last session's listing state."""
    var name = String("a_beat_of_an_old_epoch_after_a_newer_hello_is_stale")
    var rig = open_rig(backend)
    var node = host("host-a")
    var tally = CountedBeat()
    check(
        beat_of(rig.jobs, node, 1, Optional[UInt64](1), tally)
        == Beat.no_session(Optional[NodeRow]()),
        name,
        "a beat of a host with no row",
    )

    var first = hello_row(rig.jobs, node, hello())
    check(
        first.record.epoch == 1
        and first.record.last_beat is None
        and first.record.state.first_listing_pending,
        name,
        "a first hello",
    )
    var loaded = _Loaded()
    var beaten = applied_row(
        beat_of(rig.jobs, node, 1, Optional[UInt64](9), loaded)
    )
    tally.calls += loaded.tally.calls
    check(
        tally.calls == 1
        and beaten.record.state.load is not None
        and beaten.record.state.load.value().seq == 3,
        name,
        "the beat's update was not written",
    )

    rig.tick()
    var at = now(rig)
    var second = hello_row(rig.jobs, node, hello())
    ref state = second.record.state
    check(
        second.record.epoch == 2
        and second.record.last_beat is None
        and state.first_listing_pending
        and state.load is None
        and state.missing_in_a_row.is_empty()
        and not state.last_listing_clean
        and second.record.heard_at == at,
        name,
        "a hello did not start the session afresh",
    )

    var before = rig.snapshot()
    var stale = beat_of(rig.jobs, node, 1, Optional[UInt64](10), tally)
    check(
        kind(stale) == "stale-epoch"
        and _opt_eq(row_of(stale), Optional[NodeRow](second.copy())),
        name,
        "an old epoch's beat",
    )
    var ahead = beat_of(rig.jobs, node, 3, Optional[UInt64](1), tally)
    check(
        ahead == Beat.no_session(Optional[NodeRow](second.copy())),
        name,
        "a beat of an epoch no hello gave",
    )
    expect_eq(
        rig.snapshot(),
        before,
        name,
        "a beat not applied wrote or made its update",
    )
    check(
        tally.calls == 1,
        name,
        "a beat not applied wrote or made its update",
    )

    # The new epoch's beats: one with no sequence, then numbered ones, each
    # judged only against the sequences applied in this epoch.
    expect_eq(
        seen_beat(rig.jobs, node, 2, Optional[UInt64](), tally),
        Seen("applied", 1, applied_at(2, Optional[UInt64]())),
        name,
        "the new epoch's first beat, with no sequence",
    )
    check(
        tally.calls == 2,
        name,
        "the new epoch's first beat, with no sequence",
    )
    expect_eq(
        seen_beat(rig.jobs, node, 2, Optional[UInt64](1), tally),
        Seen("applied", 2, applied_at(2, Optional[UInt64](1))),
        name,
        "a numbered beat after one with none was judged by the old epoch's sequence",
    )
    check(
        tally.calls == 3,
        name,
        "a numbered beat after one with none was judged by the old epoch's sequence",
    )
    expect_eq(
        seen_beat(rig.jobs, node, 2, Optional[UInt64](1), tally),
        Seen("superseded", 2, applied_at(2, Optional[UInt64](1))),
        name,
        "a repeated sequence was applied, or its update made",
    )
    check(
        tally.calls == 3,
        name,
        "a repeated sequence was applied, or its update made",
    )
    expect_eq(
        seen_beat(rig.jobs, node, 2, Optional[UInt64](3), tally),
        Seen("applied", 3, applied_at(2, Optional[UInt64](3))),
        name,
        "a newer sequence was refused",
    )
    check(tally.calls == 4, name, "a newer sequence was refused")
    expect_eq(
        seen_beat(rig.jobs, node, 2, Optional[UInt64](2), tally),
        Seen("superseded", 3, applied_at(2, Optional[UInt64](3))),
        name,
        "an older sequence was applied and moved the row back",
    )
    check(
        tally.calls == 4,
        name,
        "an older sequence was applied and moved the row back",
    )
    expect_eq(
        seen_beat(rig.jobs, node, 2, Optional[UInt64](), tally),
        Seen("applied", 4, applied_at(2, Optional[UInt64](3))),
        name,
        "a beat with no sequence was refused or took the sequence away",
    )
    check(
        tally.calls == 5,
        name,
        "a beat with no sequence was refused or took the sequence away",
    )


def a_beat_through_one_server_is_read_by_another[B: Backend](backend: B) raises:
    """A host's row written through one server is what another reads: a hello
    and a beat applied through one are read by the other's `read_node` and
    `live_nodes` with the version the write answered, and the other's beat is
    then judged on it; the hello's agent version is in the row and the beat
    keeps it. Catches a server that answers a host's session from what it wrote
    itself rather than from the row, and a beat that drops the agent
    version."""
    var name = String("a_beat_through_one_server_is_read_by_another")
    var rig = open_rig(backend)
    var other = rig.other()
    var node = host("host-a")
    var grace = secs(15)
    var hello_made = hello_row(other, node, hello())
    var said = hello()
    check(
        announced_is(hello_made, node, 1, said)
        and hello_made.record.state.phase == said.phase,
        name,
        "the row is not what the hello announced",
    )
    check(
        stored(rig.jobs, node) == hello_made,
        name,
        "a hello through one server is not what the other reads",
    )
    var counted = CountedBeat()
    var beat_made = applied_row(
        beat_of(other, node, 1, Optional[UInt64](1), counted)
    )
    check(
        announced_same(beat_made, hello_made),
        name,
        "a beat changed what the hello announced",
    )
    var live = live_rows(rig.jobs, grace)
    check(
        stored(rig.jobs, node) == beat_made
        and len(live) == 1
        and live[0] == beat_made,
        name,
        "a beat through one server is not what the other reads",
    )
    var raw = rig.raw(node_key(node))
    check(
        raw is not None and raw.value().version == beat_made.version,
        name,
        "the version a beat answered is not the row's",
    )
    var again = CountedBeat()
    check(
        beat_of(rig.jobs, node, 1, Optional[UInt64](1), again)
        == Beat.superseded(beat_made.copy()),
        name,
        "the other server judged a beat on something other than the row",
    )
