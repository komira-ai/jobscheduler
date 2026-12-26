# =============================================================================
# guarded.mojo: the guarded views of a job store (`JobStore.guarded`,
# `JobStore.guarded_absent`) and `JobStore.settle_node`: writes conditional on a
# host's node row staying at a version or staying absent, and the row's state
# written at that version.
#
# The port of crates/js-jobs/src/suite/guarded.rs.
#
# Differences from the Rust code:
# - The second writer of the two racing checks is the hook of `Hook`
#   (`Hook.insert_queued`, `Hook.beat_node`), run before the guarded view's next
#   commit: no `rig.other()` is built (HOOKS.md, suite/guarded.rs:173 and 200).
# - Rust's `|row| row.state.clone()` beat update is `KeepState`.
# - `Result<_, JobStoreError>` comparisons are made on an `Optional` of the
#   error the call raised (`_insert_error`, `_claimed_error`); the records and
#   rows that Rust compares with `assert_eq!` are compared with `==` and the
#   message does not print them.
# - Rust's `rig.snapshot().0` is `Snapshot.rows`.
# - The agent's phase is `js_wire.Phase.Serving` and the hello's session digest
#   is 32 bytes of 3.
# =============================================================================

from js_jobs.error import JobStoreError
from js_jobs.ids import IdSource
from js_jobs.keys import job as job_key
from js_jobs.keys import node as node_key
from js_jobs._ordered import OrderedMap
from js_jobs.node import LoadReading, NodeHello, NodeRow, NodeState, SessionDigest
from js_jobs.record import Capacity
from js_jobs.states import JobState
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import Inserted, NewJob
from js_jobs.store.whole import Placement
from js_jobs.store.written import Written
from js_state import Store, Version
from js_state_conformance import Backend
from js_types import HostId, JobId
from js_wire import Phase

from .beats import KeepState
from .fixtures import full_spec, host, job_id, share
from .harness import Rig, rig as make_rig
from .hooks import Hook
from .say import check, expect_eq, expect_ne, expect_opt_eq


def _hello() -> NodeHello:
    """What a hello announces in these checks, from an agent process
    `proc-1`."""
    var digest = List[UInt8]()
    for _ in range(32):
        digest.append(3)
    return NodeHello(
        session=Optional[SessionDigest](SessionDigest.new(digest^)),
        pool=String("pool-g"),
        claim=None,
        shape=None,
        labels=OrderedMap[String, String](),
        phase=Phase.Serving,
        agent_process=Optional[String]("proc-1"),
        agent_version=None,
        swap_bytes=None,
        agent_start_secs=None,
        silence_limit_ms=None,
    )


def _new_job(text: String) -> NewJob:
    """A job to queue under `text`."""
    return NewJob(
        id=Optional[JobId](job_id(text)),
        spec=full_spec(),
        priority=0,
        client=None,
    )


def _said[B: Backend](rig: Rig[B], node: HostId) raises -> NodeRow:
    """The row the hello of `node` wrote."""
    try:
        return rig.jobs.hello_node(node, _hello())
    except e:
        raise Error("a hello: " + String(e))


def _beat[
    B: Backend
](rig: Rig[B], node: HostId, epoch: UInt64, seq: UInt64) raises:
    """A beat of `node` at `epoch` and `seq` that leaves the state as it is."""
    var keep = KeepState()
    try:
        _ = rig.jobs.beat_node(node, epoch, Optional[UInt64](seq), keep)
    except e:
        raise Error("a beat: " + String(e))


def _version_of[
    S: Store, I: IdSource
](jobs: JobStore[S, I], node: HostId) raises -> Version:
    """The version `node`'s node row stands at."""
    var row: Optional[NodeRow]
    try:
        row = jobs.read_node(node)
    except e:
        raise Error("reads: " + String(e))
    if row is None:
        raise Error("a row")
    return row.value().version


def _inserted[
    S: Store, I: IdSource
](jobs: JobStore[S, I], text: String) raises -> Inserted:
    """What `jobs` answers when it inserts the job `text`; a refusal is a
    failure."""
    try:
        return jobs.insert_queued(_new_job(text))
    except e:
        raise Error("commits: " + String(e))


def _insert_error[
    S: Store, I: IdSource
](jobs: JobStore[S, I], text: String) raises -> Optional[JobStoreError]:
    """The error `jobs` raises when it inserts the job `text`; none when it
    inserts it."""
    try:
        _ = jobs.insert_queued(_new_job(text))
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def _forgot[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    node: HostId,
    at: Version,
    name: String,
    what: String,
) raises:
    """Fails with `<name>: <what>` unless `jobs` forgets `node`'s row at
    `at`."""
    var forgotten = False
    try:
        forgotten = jobs.forget_node(node, at)
    except e:
        raise Error(name + ": " + what + " (left: Err(" + String(e) + "))")
    check(forgotten, name, what)


def _written[
    S: Store, I: IdSource
](jobs: JobStore[S, I]) raises -> Written:
    """What `jobs` has written so far."""
    try:
        return jobs.written()
    except e:
        raise Error("reads: " + String(e))


def _claimed_error[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], id: JobId, node: HostId, plain: Placement
) raises -> Optional[JobStoreError]:
    """The error `jobs` raises when it places `id` on `node` as a claim; none
    when it places it."""
    try:
        _ = jobs.place_claimed(id, node, share(), plain, Optional[Capacity]())
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def a_guarded_write_commits_at_the_node_version_and_fails_after_it_moved[
    B: Backend
](backend: B) raises:
    """A guarded view writes while the node row is at its version, and a write
    after the row moved is `JobStoreError.NodeMoved` that writes nothing: the
    job it would insert is absent, and the store's rows are as they were. The
    job store the view was made from is not guarded: it writes with the row at
    any version, and with no row at all. Catches a guard that is not checked (a
    stale beat's listing still writes), a guard that refuses at the right
    version, and a guard that leaks into the store the view was made from."""
    var name = String(
        "a_guarded_write_commits_at_the_node_version_and_fails_after_it_moved"
    )
    var rig = make_rig(backend)
    var node = host("host-g")
    var said = _said(rig, node)
    var guarded = rig.jobs.guarded(node, said.version)

    var inserted = _inserted(guarded, "g-one")
    check(inserted.created, name, "a write at the row's version was not made")

    rig.tick()
    _beat(rig, node, said.record.epoch, 1)
    var before = rig.snapshot()
    expect_opt_eq(
        _insert_error(guarded, "g-two"),
        Optional[JobStoreError](JobStoreError.node_moved(node.copy())),
        name,
        "a write after the row moved was not refused",
    )
    check(
        rig.snapshot().rows == before.rows,
        name,
        "a refused write changed the store",
    )
    check(
        rig.raw(job_key(job_id("g-two"))) is None,
        name,
        "the refused job was recorded",
    )

    check(
        _inserted(rig.jobs, "g-three").created,
        name,
        "the unguarded store was held to the row",
    )
    _forgot(
        rig.jobs,
        node,
        _version_of(rig.jobs, node),
        name,
        "the row was not forgotten",
    )
    expect_opt_eq(
        _insert_error(guarded, "g-four"),
        Optional[JobStoreError](JobStoreError.node_moved(node.copy())),
        name,
        "a write with the row gone was not refused",
    )
    check(
        _inserted(rig.jobs, "g-five").created,
        name,
        "an unguarded write needed a node row",
    )


def a_view_guarded_on_absence_writes_only_while_the_host_has_no_row[
    B: Backend
](backend: B) raises:
    """A view guarded on a host's absence (`JobStore.guarded_absent`) writes
    while the host has no node row, and a write after a hello wrote the row is
    `JobStoreError.NodeMoved` that writes nothing; once the row is forgotten
    again the view writes again. Catches an absence guard that is not checked
    (the settlement of a removed host still loses its jobs after the host came
    back), and one that refuses with no row there."""
    var name = String(
        "a_view_guarded_on_absence_writes_only_while_the_host_has_no_row"
    )
    var rig = make_rig(backend)
    var node = host("host-a")
    var guarded = rig.jobs.guarded_absent(node)

    var inserted = _inserted(guarded, "a-one")
    check(inserted.created, name, "a write with no row was not made")

    rig.tick()
    var said = _said(rig, node)
    var before = rig.snapshot()
    expect_opt_eq(
        _insert_error(guarded, "a-two"),
        Optional[JobStoreError](JobStoreError.node_moved(node.copy())),
        name,
        "a write after the hello was not refused",
    )
    check(
        rig.snapshot().rows == before.rows,
        name,
        "a refused write changed the store",
    )
    check(
        rig.raw(job_key(job_id("a-two"))) is None,
        name,
        "the refused job was recorded",
    )

    _forgot(rig.jobs, node, said.version, name, "the row was not forgotten")
    check(
        _inserted(guarded, "a-three").created,
        name,
        "a write with the row gone again was not made",
    )


def a_conflict_on_another_row_is_not_the_node_moving[
    B: Backend
](backend: B) raises:
    """A guarded view whose write conflicts on another row (the job it inserts
    was recorded by another server between its read and its commit) answers as
    the job store does, from that row: the view's guard is only for the node
    row. Catches a guarded store that answers every conflict as the node row
    moving."""
    var name = String("a_conflict_on_another_row_is_not_the_node_moving")
    var rig = make_rig(backend)
    var node = host("host-g")
    var said = _said(rig, node)
    var guarded = rig.jobs.guarded(node, said.version)
    rig.store[].before_next(Hook.insert_queued(_new_job("g-race")))
    var answer = _inserted(guarded, "g-race")
    check(
        not answer.created,
        name,
        "the job the other recorded was recorded again",
    )


def a_conflict_on_a_job_row_when_the_node_moved_too_is_the_node_moving[
    B: Backend
](backend: B) raises:
    """A guarded view whose write conflicts on a job row, when a newer beat
    moved the node row in the same commit that recorded that job (two servers
    committed one listing step of a host at once), is
    `JobStoreError.NodeMoved`: the store names one key of the conflict, which
    may be the job's, and the view reads the node row again to tell. Catches a
    beat overtaken by a newer one of the same listing answered as a failed
    write (a 500 and a retry) instead of from the rows."""
    var name = String(
        "a_conflict_on_a_job_row_when_the_node_moved_too_is_the_node_moving"
    )
    var rig = make_rig(backend)
    var node = host("host-g")
    var said = _said(rig, node)
    var guarded = rig.jobs.guarded(node, said.version)
    rig.store[].before_next(
        Hook.beat_node(node, said.record.epoch, Optional[UInt64](2)).then(
            Hook.insert_queued(_new_job("g-race"))
        )
    )
    expect_opt_eq(
        _insert_error(guarded, "g-race"),
        Optional[JobStoreError](JobStoreError.node_moved(node.copy())),
        name,
        (
            "a write overtaken by a newer beat was not answered as the row"
            " moving"
        ),
    )


def a_guarded_view_shares_the_write_count_of_its_store[
    B: Backend
](backend: B) raises:
    """A guarded view shares its store's write count: a write through either
    moves the one count both read (`JobStore.written`), a refused guarded write
    counts too, and the two readings carry one instance number. Catches a view
    that counts its writes apart (a reader told the tables did not change when
    the view changed them)."""
    var name = String("a_guarded_view_shares_the_write_count_of_its_store")
    var rig = make_rig(backend)
    var node = host("host-g")
    var said = _said(rig, node)
    var guarded = rig.jobs.guarded(node, said.version)
    var start = _written(rig.jobs)
    expect_eq(
        _written(guarded), start, name, "the view reads another count"
    )
    _ = _inserted(guarded, "w-one")
    var after_view = _written(rig.jobs)
    expect_ne(
        after_view,
        start,
        name,
        "a write of the view did not move its store's reading",
    )
    expect_eq(
        _written(guarded), after_view, name, "the two readings differ"
    )
    _ = _inserted(rig.jobs, "w-two")
    var after_store = _written(rig.jobs)
    expect_eq(
        _written(guarded),
        after_store,
        name,
        "the store's write was not counted by the view",
    )
    rig.tick()
    _beat(rig, node, said.record.epoch, 1)
    var before_refused = _written(guarded)
    check(
        _insert_error(guarded, "w-three") is not None,
        name,
        "a write after the row moved was not refused",
    )
    expect_ne(
        _written(guarded),
        before_refused,
        name,
        "a refused guarded write was not counted",
    )


def a_guarded_claimed_placement_honours_the_node_guard[
    B: Backend
](backend: B) raises:
    """A guarded view's `JobStore.place_claimed` carries the guard in its own
    commit: at the row's version it places the job; after the row moved it is
    `JobStoreError.NodeMoved`, the job stays queued and nothing is booked; and
    an error of the placement itself (a job that is not queued) is still that
    error, not a moved row. Catches a claimed placement that bypasses the
    guard, a conflict on the job's row answered as the row moving, and a
    refused placement that wrote."""
    var name = String("a_guarded_claimed_placement_honours_the_node_guard")
    var rig = make_rig(backend)
    var node = host("host-g")
    var said = _said(rig, node)
    var guarded = rig.jobs.guarded(node, said.version)
    var plain = Placement()
    # Jobs without host ports: two placements on one host would otherwise hold
    # one port.
    var first = rig.queue_portless("p-first")
    var second = rig.queue_portless("p-second")

    var state = JobState.Queued
    try:
        var pair = guarded.place_claimed(
            first, node, share(), plain, Optional[Capacity]()
        )
        state = pair[0].state.copy()
    except e:
        raise Error("a placement at the row's version: " + String(e))
    check(state == JobState.Placed, name, "not placed")

    _beat(rig, node, said.record.epoch, 1)
    var before = rig.snapshot().rows.copy()
    expect_opt_eq(
        _claimed_error(guarded, second, node, plain),
        Optional[JobStoreError](JobStoreError.node_moved(node.copy())),
        name,
        "a placement after the row moved was not refused",
    )
    check(
        rig.snapshot().rows == before,
        name,
        "a refused placement wrote",
    )
    expect_opt_eq(
        _claimed_error(guarded, first, node, plain),
        Optional[JobStoreError](
            JobStoreError.unexpected_state(
                first.copy(), JobState.Queued, JobState.Placed
            )
        ),
        name,
        "a placement's own error was answered as the row moving",
    )


def settle_node_writes_at_the_version_and_keeps_the_other_fields[
    B: Backend
](backend: B) raises:
    """`JobStore.settle_node` writes the row it is given with the state it is
    given, at the version of that row: the epoch, session, agent process, hello
    fields, last beat and `heard_at` are kept, and the row written is the row
    read back, at a new version. A second settle at the old version returns
    `None` and writes nothing, as does one after a beat moved the row, and the
    guarded view made at the old version is refused after the settle. Catches a
    settle that drops a field of the row (the agent process included), writes
    over a row that moved, or leaves the version where it was."""
    var name = String(
        "settle_node_writes_at_the_version_and_keeps_the_other_fields"
    )
    var rig = make_rig(backend)
    var node = host("host-g")
    var said = _said(rig, node)
    var process = said.record.agent_process.copy()
    check(
        process is not None and process.value() == "proc-1",
        name,
        "the hello's agent process",
    )
    rig.tick()
    _beat(rig, node, said.record.epoch, 4)
    var read_ = Optional[NodeRow]()
    try:
        read_ = rig.jobs.read_node(node)
    except e:
        raise Error("reads: " + String(e))
    if read_ is None:
        raise Error("a row")
    var applied = read_.take()
    var settled_state = applied.record.state.copy()
    settled_state.first_listing_pending = False
    settled_state.last_listing_clean = False
    var load = LoadReading.default()
    load.seq = 9
    settled_state.load = Optional[LoadReading](load^)
    var missing = OrderedMap[JobId, UInt32]()
    _ = missing.insert(job_id("m-one"), 1)
    settled_state.missing_in_a_row = missing^
    rig.tick()
    var written = Optional[NodeRow]()
    try:
        written = rig.jobs.settle_node(applied, settled_state.copy())
    except e:
        raise Error("settles: " + String(e))
    if written is None:
        raise Error("the row was at its version")
    var settled = written.take()
    check(
        settled.record.state == settled_state,
        name,
        "the state was not written",
    )
    var kept = settled.record.copy()
    kept.state = applied.record.state.copy()
    check(
        kept == applied.record,
        name,
        "a field other than the state changed",
    )
    check(
        settled.version > applied.version,
        name,
        "the version did not move on",
    )
    var stored: Optional[NodeRow]
    try:
        stored = rig.jobs.read_node(node)
    except e:
        raise Error("reads: " + String(e))
    check(
        stored is not None and stored.value() == settled,
        name,
        "the row written is not the row stored",
    )

    var before = rig.snapshot().rows.copy()
    var again = Optional[NodeRow]()
    try:
        again = rig.jobs.settle_node(applied, settled_state.copy())
    except e:
        raise Error(
            name + ": a settle at an old version wrote (left: Err("
            + String(e) + "))"
        )
    check(again is None, name, "a settle at an old version wrote")
    check(rig.snapshot().rows == before, name, "a refused settle wrote")

    var guarded = rig.jobs.guarded(node, applied.version)
    expect_opt_eq(
        _insert_error(guarded, "s-one"),
        Optional[JobStoreError](JobStoreError.node_moved(node.copy())),
        name,
        "a view guarded at the old version still writes after the settle",
    )
    check(
        rig.raw(node_key(node)) is not None,
        name,
        "the row is gone",
    )
