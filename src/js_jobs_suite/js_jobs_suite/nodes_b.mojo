# =============================================================================
# nodes_b.mojo: the later checks of a host's presence row (`node/<host>`):
# orphans, the agent version, `heard_at` and liveness, rows written by other
# builds, and `forget_node`.
#
# The port of the last five checks of crates/js-jobs/src/suite/nodes.rs:
# `a_hosts_orphans_are_kept_by_its_beats_and_hellos`,
# `each_hello_writes_its_own_agent_version`,
# `heard_at_is_the_store_clock_and_judges_live_nodes`,
# `a_node_row_without_the_optional_fields_reads_and_keeps_a_later_builds_field`
# and
# `forget_node_deletes_only_the_row_it_read_and_a_failed_write_changes_nothing`.
# The first four checks are in nodes_a.mojo and the helpers in
# nodes_support.mojo.
#
# Differences from the Rust code:
# - A `Duration` is a `UInt64` of nanoseconds (`secs`); `StoreTime::from_duration
#   (Duration::new(40, 5))` is `StoreTime(40_000_000_005)`.
# - The three unreadable rows are a list of `_Case`s, and each call's answer is
#   compared as the error it refused with (`Optional[JobStoreError]`).
# - `assert_eq!` on a tuple is one assertion per member with the same message.
# =============================================================================

from js_state import Store, StoreTime, Versioned
from js_types import HostId
from js_state_conformance import Backend
from js_wire import Phase

from js_jobs._eq import _opt_eq
from js_jobs._ordered import OrderedMap, map_eq
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT, field_of, set_field
from js_jobs.error import JobStoreError
from js_jobs.ids import IdSource
from js_jobs.keys import node as node_key
from js_jobs.node import NodeRow, NodeState, Orphan
from js_jobs.store.job_store import JobStore

from .beats import CountedBeat, KeepState
from .common_marks import now
from .common_nodes import applied_row, kind, row_of
from .common_whole import injected
from .fixtures import host, secs
from .harness import rig as open_rig
from .nodes_support import (
    beat_error,
    beat_of,
    bytes_of,
    expect_names,
    forget_error,
    forgot,
    hello,
    hello_error,
    hello_row,
    live_error,
    live_hosts,
    push_field,
    read_error,
    stored,
    time_bytes,
    u64_bytes,
)
from .say import check, expect_eq, expect_opt_eq


def _settle[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], row: NodeRow, var state: NodeState
) raises -> NodeRow:
    """The row after writing `state` over `row`, which must still be the
    stored one."""
    var settled: Optional[NodeRow]
    try:
        settled = jobs.settle_node(row, state^)
    except e:
        raise Error("settles: " + String(e))
    if settled is None:
        raise Error("at the version")
    return settled.take()


def _read[
    S: Store, I: IdSource
](jobs: JobStore[S, I], node: HostId) raises -> Optional[NodeRow]:
    """The row of `node`, if there is one."""
    try:
        return jobs.read_node(node)
    except e:
        raise Error("reads: " + String(e))


def a_hosts_orphans_are_kept_by_its_beats_and_hellos[
    B: Backend
](backend: B) raises:
    """A host's orphans (the jobs it lists that the store holds no record of)
    are written by a settle and read back as written on every server, kept by a
    beat, and kept by a later hello of the host, with their first-seen times and
    an operator's ask to end one: an orphan's age is the store's lack of a
    record, which neither a beat nor a hello changes. Catches orphans a backend
    drops, an age that starts again at each hello (an orphan would never reach
    its bound), and an operator's end a hello forgets."""
    var name = String("a_hosts_orphans_are_kept_by_its_beats_and_hellos")
    var rig = open_rig(backend)
    var other = rig.other()
    var node = host("host-a")
    var made = hello_row(rig.jobs, node, hello())
    check(
        made.record.state.orphans.is_empty(),
        name,
        "a first hello holds orphans",
    )
    var orphans = OrderedMap[String, Orphan]()
    _ = orphans.insert(
        "ghost-1",
        Orphan(first_seen=StoreTime(40_000_000_005), end_asked=False),
    )
    _ = orphans.insert(
        "ghost-2",
        Orphan(first_seen=StoreTime(41_000_000_000), end_asked=True),
    )
    var state = made.record.state.copy()
    state.orphans = orphans.copy()
    var settled = _settle(rig.jobs, made, state^)
    check(
        map_eq(stored(other, node).record.state.orphans, orphans),
        name,
        "the other server reads other orphans than were written",
    )
    var keep = KeepState()
    var beat_made = applied_row(
        beat_of(other, node, settled.record.epoch, Optional[UInt64](1), keep)
    )
    check(
        map_eq(beat_made.record.state.orphans, orphans),
        name,
        "a beat dropped the orphans",
    )
    var again = hello_row(other, node, hello())
    check(
        again.record.epoch == settled.record.epoch + 1
        and map_eq(again.record.state.orphans, orphans),
        name,
        "a hello dropped the orphans or their age",
    )


def each_hello_writes_its_own_agent_version[B: Backend](backend: B) raises:
    """Each hello writes the agent version it gives, never the one before it: a
    settle keeps the version, a later hello giving another version replaces it,
    and a later hello giving none leaves the row with none. Catches a version
    carried across a hello into the next session (the listing would name an
    agent that no longer runs) and a settle that drops it."""
    var name = String("each_hello_writes_its_own_agent_version")
    var rig = open_rig(backend)
    var node = host("host-a")
    var first = hello_row(rig.jobs, node, hello())
    var settled = _settle(rig.jobs, first, first.record.state.copy())
    expect_opt_eq(
        settled.record.agent_version.copy(),
        Optional[String]("1.2.3"),
        name,
        "a settle dropped the version",
    )
    var upgraded = hello()
    upgraded.agent_version = Optional[String]("1.3.0")
    var second = hello_row(rig.jobs, node, upgraded)
    check(
        second.record.epoch == 2
        and _opt_eq(second.record.agent_version, Optional[String]("1.3.0")),
        name,
        "a later hello's version",
    )
    var unversioned = hello()
    unversioned.agent_version = Optional[String]()
    _ = hello_row(rig.jobs, node, unversioned)
    check(
        stored(rig.jobs, node).record.agent_version is None,
        name,
        "a hello giving no version kept the one before",
    )


def heard_at_is_the_store_clock_and_judges_live_nodes[
    B: Backend
](backend: B) raises:
    """`heard_at` is the store's clock at the hello or applied beat, and
    `live_nodes` judges it by the store's clock: with the store's clock at 100 s
    (the process's own clock reads a date decades on, so a stamp or comparison
    made by it could not give these answers), a row is live while its `heard_at`
    is at most the grace before the store's time, and not a moment past it; a
    row heard 100 s before is not live; reads with the store's clock standing
    still give the same answer; a beat brings a host back. A store whose clock
    cannot be read fails the hello, the beat and the list, and writes nothing.
    Catches a `heard_at` stamped from the process's clock, a liveness judged by
    it, an off-by-one at the grace, and a stamp made from no reading."""
    var name = String("heard_at_is_the_store_clock_and_judges_live_nodes")
    var rig = open_rig(backend)
    var node = host("host-a")
    var quiet = host("host-b")
    var grace = secs(10)
    var only_a = List[String]()
    only_a.append("host-a")
    var only_b = List[String]()
    only_b.append("host-b")

    var at = now(rig)
    var early = hello_row(rig.jobs, quiet, hello())
    check(early.record.heard_at == at, name, "a hello's heard_at")
    rig.clock.advance_ns(secs(100))
    at = now(rig)
    var first = hello_row(rig.jobs, node, hello())
    check(
        first.record.heard_at == at,
        name,
        "a hello's heard_at is not the store's clock",
    )
    expect_names(
        live_hosts(rig.jobs, grace),
        only_a,
        name,
        "just heard, and heard 100 s ago",
    )
    expect_names(
        live_hosts(rig.jobs, grace),
        only_a,
        name,
        "with the store's clock still, the answer moved",
    )
    check(
        stored(rig.jobs, node).record.heard_at == at,
        name,
        "with the store's clock still, the answer moved",
    )

    rig.clock.advance_ns(at.saturating_add(grace).since(now(rig)))
    expect_names(live_hosts(rig.jobs, grace), only_a, name, "heard the grace ago")
    rig.clock.advance_ns(1)
    expect_names(
        live_hosts(rig.jobs, grace), List[String](), name, "past the grace"
    )

    at = now(rig)
    var counted = CountedBeat()
    var beaten = applied_row(
        beat_of(rig.jobs, quiet, 1, Optional[UInt64](), counted)
    )
    check(
        beaten.record.heard_at == at,
        name,
        "a beat's heard_at is not the store's clock",
    )
    expect_names(
        live_hosts(rig.jobs, grace),
        only_b,
        name,
        "a beat did not bring the host back",
    )

    var before = rig.snapshot()
    rig.store[].fail_clock(True)
    check(
        hello_error(rig.jobs, node, hello()) is not None,
        name,
        "a hello without the clock",
    )
    check(
        beat_error(rig.jobs, quiet, 1, Optional[UInt64](2)) is not None,
        name,
        "a beat without the clock",
    )
    check(
        live_error(rig.jobs, grace) is not None,
        name,
        "a list without the clock",
    )
    rig.store[].fail_clock(False)
    expect_eq(rig.snapshot(), before, name, "a call without the clock wrote")


@fieldwise_init
struct _Case(Copyable, Movable):
    """A node row this build cannot read: the host it is under, its bytes and
    the error every read of it answers."""

    # The host whose key the row is stored under.
    var text: String
    # The bytes of the row.
    var value: List[UInt8]
    # The error a read, hello or beat of that host answers.
    var error: JobStoreError


def _kept(row: Optional[Versioned], tag: UInt16) raises -> Optional[List[UInt8]]:
    """The field `tag` of the raw row `row`, which must be there."""
    if row is None:
        raise Error("a row")
    return field_of(row.value().value, tag)


def a_node_row_without_the_optional_fields_reads_and_keeps_a_later_builds_field[
    B: Backend
](backend: B) raises:
    """A node row an earlier build of the table wrote, holding only the host,
    epoch, pool and `heard_at`, reads with every other field at its default, and
    is beaten and said hello to; a field a later build added is read past and
    written back unchanged by both. A row this build cannot read (a later
    format, one that does not parse, one under another host's key) is an error
    to `read_node`, refused by a hello and a beat (which write nothing), left
    out of `live_nodes`, and deleted by `forget_node` at its version. Catches a
    row without the optional fields refused, a later build's field lost on a
    rewrite, and a row this build cannot read written over, taken as absent, or
    failing the whole list."""
    var name = String(
        "a_node_row_without_the_optional_fields_reads_and_keeps_a_later_builds_field"
    )
    var rig = open_rig(backend)
    var node = host("host-a")
    var key = node_key(node)
    var at = now(rig)
    var bare = List[UInt8]()
    bare.append(1)
    push_field(bare, 1, bytes_of("host-a"))
    push_field(bare, 2, u64_bytes(4))
    push_field(bare, 4, bytes_of("pool-a"))
    push_field(bare, 5, time_bytes(at))
    var later_tag = UInt16(900)
    var later_value = bytes_of("later")
    var with_later = set_field(bare, later_tag, later_value)
    if with_later is None:
        raise Error("a row")
    rig.put_raw(key, with_later.take())
    var read_ = stored(rig.jobs, node)
    ref state = read_.record.state
    check(
        read_.record.epoch == 4
        and read_.record.session is None
        and read_.record.claim is None
        and read_.record.shape is None
        and read_.record.labels.is_empty()
        and read_.record.last_beat is None,
        name,
        "the session's defaults",
    )
    check(
        state.phase == Phase.Quarantined
        and state.load is None
        and not state.first_listing_pending
        and state.last_listing_clean
        and state.missing_in_a_row.is_empty(),
        name,
        "the state's defaults",
    )
    var counted = CountedBeat()
    _ = applied_row(beat_of(rig.jobs, node, 4, Optional[UInt64](1), counted))
    check(
        _opt_eq(
            _kept(rig.raw(key), later_tag),
            Optional[List[UInt8]](later_value.copy()),
        ),
        name,
        "lost by a beat",
    )
    check(
        hello_row(rig.jobs, node, hello()).record.epoch == 5,
        name,
        "a hello over an earlier row",
    )
    check(
        _opt_eq(
            _kept(rig.raw(key), later_tag),
            Optional[List[UInt8]](later_value.copy()),
        ),
        name,
        "lost by a hello",
    )

    var grace = secs(10)
    var only_a = List[String]()
    only_a.append("host-a")
    var later_row = List[UInt8]()
    later_row.append(LATER_FORMAT)
    for i in range(1, len(bare)):
        later_row.append(bare[i])
    var broken = List[UInt8]()
    broken.append(1)
    broken.append(0)
    var cases = List[_Case]()
    cases.append(
        _Case(
            String("host-later"),
            later_row^,
            JobStoreError.unknown_row(String("node/host-later")),
        )
    )
    cases.append(
        _Case(
            String("host-broken"),
            broken^,
            JobStoreError.corrupt(
                String("node/host-broken"), DecodeError.truncated()
            ),
        )
    )
    cases.append(
        _Case(
            String("host-elsewhere"),
            bare.copy(),
            JobStoreError.corrupt(
                String("node/host-elsewhere"), DecodeError.wrong_key()
            ),
        )
    )
    for i in range(len(cases)):
        var text = cases[i].text.copy()
        var error = Optional[JobStoreError](cases[i].error.copy())
        var other = host(text)
        var other_key = node_key(other)
        rig.put_raw(other_key, cases[i].value.copy())
        var before = rig.snapshot()
        expect_opt_eq(
            read_error(rig.jobs, other), error, name, text + " read"
        )
        expect_opt_eq(
            hello_error(rig.jobs, other, hello()),
            error,
            name,
            text + " said hello to",
        )
        expect_opt_eq(
            beat_error(rig.jobs, other, 4, Optional[UInt64](1)),
            error,
            name,
            text + " beaten",
        )
        expect_eq(rig.snapshot(), before, name, text + " was written over")
        expect_names(
            live_hosts(rig.jobs, grace),
            only_a,
            name,
            text + " listed as live",
        )
        var raw = rig.raw(other_key)
        if raw is None:
            raise Error("a row")
        var version = raw.value().version
        check(
            forgot(rig.jobs, other, version),
            name,
            text + " forgotten",
        )
        check(rig.raw(other_key) is None, name, text + " not deleted")


def forget_node_deletes_only_the_row_it_read_and_a_failed_write_changes_nothing[
    B: Backend
](backend: B) raises:
    """`forget_node` deletes a host's row only at the version it is given: a row
    a hello or beat wrote since is kept, and an absent row deletes nothing. A
    failed commit is the store's error and changes nothing, for a forget, a
    hello and a beat alike. Catches a forget that deletes a row a beat has just
    written, and a failed write answered as done."""
    var name = String(
        "forget_node_deletes_only_the_row_it_read_and_a_failed_write_changes_nothing"
    )
    var rig = open_rig(backend)
    var node = host("host-a")
    var said = hello_row(rig.jobs, node, hello())
    var counted = CountedBeat()
    var beaten = applied_row(
        beat_of(rig.jobs, node, 1, Optional[UInt64](1), counted)
    )
    check(
        not forgot(rig.jobs, node, said.version),
        name,
        "a row beaten since was forgotten",
    )
    check(stored(rig.jobs, node) == beaten, name, "the row changed")

    var failed = Optional[JobStoreError](injected())
    var before = rig.snapshot()
    rig.store[].fail_next()
    var hello_failed = hello_error(rig.jobs, node, hello())
    rig.store[].fail_next()
    var beat_failed = beat_error(rig.jobs, node, 1, Optional[UInt64](2))
    rig.store[].fail_next()
    var forget_failed = forget_error(rig.jobs, node, beaten.version)
    var message = "a failed commit is not the store's error"
    expect_opt_eq(hello_failed, failed, name, message)
    expect_opt_eq(beat_failed, failed, name, message)
    expect_opt_eq(forget_failed, failed, name, message)
    expect_eq(rig.snapshot(), before, name, "a failed write changed the store")

    check(
        forgot(rig.jobs, node, beaten.version),
        name,
        "the row read was not forgotten",
    )
    check(
        _read(rig.jobs, node) is None,
        name,
        "a forgotten row reads",
    )
    check(
        not forgot(rig.jobs, node, beaten.version),
        name,
        "an absent row was forgotten",
    )
    var gone = beat_of(rig.jobs, node, 1, Optional[UInt64](3), counted)
    check(
        kind(gone) == "no-session" and row_of(gone) is None,
        name,
        "a forgotten host's beat found a session",
    )
