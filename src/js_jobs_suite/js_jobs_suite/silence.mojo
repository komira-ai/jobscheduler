# =============================================================================
# silence.mojo: the reads and the upkeep of the presence table that a placement
# over rows relies on: `JobStore.nodes` (every readable row) and
# `JobStore.forget_silent_nodes` (the rows of hosts that went silent and hold
# nothing).
#
# The port of crates/js-jobs/src/suite/silence.rs: the checks
# `nodes_lists_every_readable_row_heard_or_not`,
# `forget_silent_nodes_deletes_only_the_rows_that_hold_nothing`,
# `forget_silent_nodes_keeps_a_row_that_moved_and_refuses_an_unreadable_binding`
# and `live_nodes_reusing_takes_only_rows_at_the_stored_version`, with the
# helpers `hello_of` and `has_row`.
#
# Differences from the Rust code:
# - Every check is `def <name>[B: Backend](backend: B) raises`; a failed
#   assertion raises an `Error` whose text is `"<name>: <message of Rust>"`.
# - A `Duration` is a `UInt64` of nanoseconds (`secs` makes one).
# - The closures `before_next` runs on a second writer are `Hook`s (see
#   HOOKS.md): the beat of silence.rs:204 is `Hook.beat_node`, the delete of
#   silence.rs:222 is `Hook.forget_node` (which asserts it returned true).
# - Rust's `Result` comparisons are made on the error a call raised: an
#   `Ok(x)` is the call returning `x`, an `Err(e)` is `expect_opt_eq` of the
#   raised error and `e`. A list of hosts is compared by its names, and
#   written as Rust writes a `Vec<&str>` in the message.
# =============================================================================

from js_jobs._ordered import OrderedMap
from js_jobs.codec.core import FORMAT
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.codec.host_fields import encode_cordon, encode_taint
from js_jobs.error import JobStoreError
from js_jobs.node import NodeRow
from js_jobs.record import HostTaint
from js_jobs.states import EndReason, ScaleMark
from js_jobs.store.nodes import NodesRead
from js_state import Version
from js_state_conformance import Backend
from js_types import CordonHolder, HostId

from .common_attempts import now_of
from .common_pools import hello_in
from .common_whole import injected
from .fixtures import cancelled, host, secs, share
from .harness import Rig, rig
from .hooks import Hook
from .say import check, debug_list, expect_eq, expect_opt_eq


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _one_byte(byte: UInt8) -> List[UInt8]:
    """A row of the one byte `byte`."""
    var out = List[UInt8]()
    out.append(byte)
    return out^


def _hello_of[B: Backend](rig: Rig[B], name: String) raises:
    """Says the hello of `name` on `rig`."""
    try:
        _ = rig.jobs.hello_node(host(name), hello_in("pool-a"))
    except e:
        raise Error("a hello: " + String(e))


def _read_row[B: Backend](rig: Rig[B], name: String) raises -> Optional[NodeRow]:
    """The row of the host `name`, if there is one."""
    try:
        return rig.jobs.read_node(host(name))
    except e:
        raise Error("reads: " + String(e))


def _has_row[B: Backend](rig: Rig[B], name: String) raises -> Bool:
    """Whether the row of `name` is there."""
    return _read_row(rig, name) is not None


def _the_row[B: Backend](rig: Rig[B], name: String) raises -> NodeRow:
    """The row of `name`; raises `a row` when there is none."""
    var row = _read_row(rig, name)
    if row is None:
        raise Error("a row")
    return row.take()


def _nodes[B: Backend](rig: Rig[B]) raises -> NodesRead:
    """What `nodes` reads."""
    try:
        return rig.jobs.nodes()
    except e:
        raise Error("reads: " + String(e))


def _nodes_error[B: Backend](rig: Rig[B]) -> Optional[JobStoreError]:
    """The error `nodes` raises; none when it read."""
    try:
        _ = rig.jobs.nodes()
    except e:
        return Optional[JobStoreError](e.copy())
    return None


def _store_now[B: Backend](rig: Rig[B]) raises -> UInt64:
    """The store's time now, in nanoseconds."""
    return now_of(rig).ns


def _forget[
    B: Backend
](rig: Rig[B], silent_for_ns: UInt64) raises JobStoreError -> List[HostId]:
    """The hosts `forget_silent_nodes` forgot."""
    return rig.jobs.forget_silent_nodes(silent_for_ns)


def _forget_ok[
    B: Backend
](
    rig: Rig[B], silent_for_ns: UInt64, name: String, what: String
) raises -> List[HostId]:
    """The hosts `forget_silent_nodes` forgot; raises the check's `what` with
    the refusal when it was refused."""
    try:
        return _forget(rig, silent_for_ns)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def _forget_error[
    B: Backend
](rig: Rig[B], silent_for_ns: UInt64) -> Optional[JobStoreError]:
    """The error `forget_silent_nodes` raises; none when it forgot."""
    try:
        _ = _forget(rig, silent_for_ns)
    except e:
        return Optional[JobStoreError](e.copy())
    return None


def _expect_hosts(
    got: List[HostId], want: List[String], name: String, what: String
) raises:
    """Raises the check's `what` unless `got` are the hosts named `want`, in
    order."""
    var same = len(got) == len(want)
    if same:
        for i in range(len(got)):
            if got[i].as_str() != want[i]:
                same = False
    if not same:
        var names = List[String]()
        for i in range(len(got)):
            names.append(got[i].as_str())
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + debug_list(names)
            + ", right: "
            + debug_list(want)
            + ")"
        )


def nodes_lists_every_readable_row_heard_or_not[B: Backend](backend: B) raises:
    """`JobStore.nodes` lists every row it can read in host order, those heard
    lately and those long silent alike, with the store's time they were read
    at, leaves out a row it cannot read, and fails with the store's clock.

    Catches a list that drops a silent row (as the live list does), one that
    fails on a row it cannot read, and one that reads no clock."""
    var name = String("nodes_lists_every_readable_row_heard_or_not")
    var r = rig(backend)
    var first = _nodes(r)
    check(
        first.now.ns == _store_now(r) and len(first.rows) == 0,
        name,
        "an empty table",
    )
    _hello_of(r, "host-b")
    r.clock.advance_ns(secs(100_000))
    _hello_of(r, "host-a")
    r.put_raw("node/host-later", _one_byte(LATER_FORMAT))
    r.put_raw("node/host-junk", _one_byte(FORMAT))
    var read_ = _nodes(r)
    var hosts = List[HostId]()
    for i in range(len(read_.rows)):
        hosts.append(read_.rows[i].record.host.copy())
    var want = List[String]()
    want.append(String("host-a"))
    want.append(String("host-b"))
    _expect_hosts(hosts, want, name, "the rows listed")
    check(
        read_.now.ns == _store_now(r)
        and len(read_.rows) == 2
        and read_.rows[1].record.heard_at < read_.now,
        name,
        "the time and the silent row",
    )
    var live: List[NodeRow]
    try:
        live = r.jobs.live_nodes(secs(60))
    except e:
        raise Error(name + ": the live list leaves the silent row out: " + String(e))
    expect_eq(len(live), 1, name, "the live list leaves the silent row out")
    r.store[].fail_clock(True)
    expect_opt_eq[JobStoreError](
        _nodes_error(r),
        Optional[JobStoreError](injected()),
        name,
        "a clock that cannot be read",
    )


def forget_silent_nodes_deletes_only_the_rows_that_hold_nothing[
    B: Backend
](backend: B) raises:
    """`JobStore.forget_silent_nodes` deletes the row of a host silent for
    longer than the given time that holds nothing, and returns those hosts in
    host order; it keeps a row heard within the time (the boundary included),
    and a silent row of a host that holds a live allocation, a `taint/<host>`
    row, a binding with a taint, a cordon or a scale-down mark; a host whose
    allocation was freed and whose binding holds no taint is forgotten.

    Catches a forget that deletes a row the host still holds something under,
    one that keeps a row that holds nothing, and one that counts a freed
    allocation or an untainted binding as held."""
    var name = String("forget_silent_nodes_deletes_only_the_rows_that_hold_nothing")
    var r = rig(backend)
    var silent_for = secs(50)

    _hello_of(r, "host-edge")
    var heard = _the_row(r, "host-edge").record.heard_at
    var at = now_of(r)
    r.clock.advance_ns(heard.saturating_add(silent_for).since(at))
    var none = _forget_ok(r, silent_for, name, "a row heard exactly the time ago")
    check(len(none) == 0, name, "a row heard exactly the time ago")
    r.clock.advance_ns(secs(1))

    var held = List[String]()
    held.append(String("host-alloc"))
    held.append(String("host-taint"))
    held.append(String("host-binding"))
    held.append(String("host-cordon"))
    held.append(String("host-mark"))
    var released = List[String]()
    released.append(String("host-bare"))
    released.append(String("host-freed"))
    released.append(String("host-plain-binding"))
    for i in range(len(held)):
        _hello_of(r, held[i])
    for i in range(len(released)):
        _hello_of(r, released[i])
    var live = r.queue("sn-live")
    try:
        _ = r.jobs.place(live, host("host-alloc"), share())
    except e:
        raise Error("placed: " + String(e))
    var ended = r.queue("sn-ended")
    try:
        _ = r.jobs.place(ended, host("host-freed"), share())
    except e:
        raise Error("placed: " + String(e))
    try:
        _ = r.jobs.end_job(ended, cancelled())
    except e:
        raise Error("ends: " + String(e))
    try:
        _ = r.jobs.free(ended, EndReason.Cancelled)
    except e:
        raise Error("frees: " + String(e))
    var taint_row: List[UInt8]
    try:
        taint_row = encode_taint(HostTaint(job=live.copy()))
    except e:
        raise Error("encodes: " + String(e))
    r.put_raw("taint/host-taint", taint_row^)
    r.put_raw(
        "hosts/binding/host-binding",
        _bytes('{"version":1,"taint_reason":"residue"}'),
    )
    r.put_raw("hosts/binding/host-plain-binding", _bytes('{"version":1}'))
    var cordon_row: List[UInt8]
    try:
        cordon_row = encode_cordon(Optional[CordonHolder]())
    except e:
        raise Error("encodes: " + String(e))
    r.put_raw("cordon/host-cordon", cordon_row^)
    var marked: Bool
    try:
        marked = r.jobs.mark_host(host("host-mark"), ScaleMark.Draining, None)
    except e:
        raise Error(name + ": mark_host: " + String(e))
    check(marked, name, "mark_host did not answer true")

    r.clock.advance_ns(secs(100))
    _hello_of(r, "host-fresh")
    var forgotten = _forget_ok(r, silent_for, name, "forgets")
    var want = List[String]()
    want.append(String("host-bare"))
    want.append(String("host-edge"))
    want.append(String("host-freed"))
    want.append(String("host-plain-binding"))
    _expect_hosts(forgotten, want, name, "the hosts forgotten")
    var kept = held.copy()
    kept.append(String("host-fresh"))
    for i in range(len(kept)):
        check(
            _has_row(r, kept[i]),
            name,
            "the row of " + kept[i] + " was deleted",
        )
    var gone = released.copy()
    gone.append(String("host-edge"))
    for i in range(len(gone)):
        check(
            not _has_row(r, gone[i]),
            name,
            "the row of " + gone[i] + " was kept",
        )
    var rest = _forget_ok(r, silent_for, name, "nothing is left to forget")
    check(len(rest) == 0, name, "nothing is left to forget")


def forget_silent_nodes_keeps_a_row_that_moved_and_refuses_an_unreadable_binding[
    B: Backend
](backend: B) raises:
    """A row that a hello or beat moves between the scan and the delete is kept
    (the delete is at the version the scan read), and so is a row that another
    server deleted first; the row of a host whose binding cannot be read is kept
    while the next silent host's is forgotten; a failed commit is the store's
    error and deletes nothing.

    Catches a forget that deletes a row a beat has just refreshed, one that
    reports a row it did not delete, one that forgets a host whose binding it
    cannot read, and one that one unreadable row stops for every other host."""
    var name = String(
        "forget_silent_nodes_keeps_a_row_that_moved_and_refuses_an_unreadable_binding"
    )
    var r = rig(backend)
    var silent_for = secs(50)
    var a = host("host-a")
    var epoch: UInt64
    try:
        epoch = r.jobs.hello_node(a, hello_in("pool-a")).record.epoch
    except e:
        raise Error("a hello: " + String(e))
    r.clock.advance_ns(secs(100))

    r.store[].before_next(Hook.beat_node(a, epoch, Optional[UInt64]()))
    var beaten = _forget_ok(r, silent_for, name, "a beat landed after the scan")
    check(len(beaten) == 0, name, "a beat landed after the scan")
    check(_has_row(r, "host-a"), name, "the beaten row was deleted")

    r.clock.advance_ns(secs(100))
    var gone = _the_row(r, "host-a")
    r.store[].before_next(Hook.forget_node(a, gone.version))
    var first = _forget_ok(
        r, silent_for, name, "another server deleted the row first"
    )
    check(len(first) == 0, name, "another server deleted the row first")

    _hello_of(r, "host-b")
    _hello_of(r, "host-c")
    r.clock.advance_ns(secs(100))
    r.store[].fail_next()
    expect_opt_eq[JobStoreError](
        _forget_error(r, silent_for),
        Optional[JobStoreError](injected()),
        name,
        "a failed commit",
    )
    check(_has_row(r, "host-b"), name, "a failed commit deleted")

    r.put_raw("hosts/binding/host-b", _bytes("not json"))
    var skipped = _forget_ok(r, silent_for, name, "a binding that cannot be read")
    var want = List[String]()
    want.append(String("host-c"))
    _expect_hosts(skipped, want, name, "a binding that cannot be read")
    check(
        _has_row(r, "host-b"),
        name,
        "the row of an unreadable binding",
    )
    r.store[].fail_clock(True)
    expect_opt_eq[JobStoreError](
        _forget_error(r, silent_for),
        Optional[JobStoreError](injected()),
        name,
        "a clock that cannot be read",
    )


def _given(row: NodeRow, version: Version) -> NodeRow:
    """The row with a label the store does not hold, at `version`, so that a
    row taken from the given rows shows."""
    var out = row.copy()
    _ = out.record.labels.insert(String("given"), String("yes"))
    out.version = version
    return out^


def live_nodes_reusing_takes_only_rows_at_the_stored_version[
    B: Backend
](backend: B) raises:
    """Asserts that `JobStore.live_nodes_reusing` takes a row from the rows it
    is given only at the version the store still holds, and decodes the others:
    a given row at the stored version comes back as given, one at another
    version comes back as stored, and a host it was not given comes back as
    stored; whether a row is live is judged afresh, so a given row whose host
    went silent past the grace is left out.

    Catches a reuse that hands back a row written over since, and one that keeps
    a silent host live."""
    var name = String("live_nodes_reusing_takes_only_rows_at_the_stored_version")
    var r = rig(backend)
    var grace = secs(30)
    _hello_of(r, "host-a")
    _hello_of(r, "host-b")
    _hello_of(r, "host-c")
    var a = _the_row(r, "host-a")
    var b = _the_row(r, "host-b")
    var c = _the_row(r, "host-c")
    # Rows given with labels the store does not hold, so that a row taken from
    # them shows.
    var given_a = _given(a, a.version)
    var known = OrderedMap[HostId, NodeRow]()
    _ = known.insert(host("host-a"), given_a.copy())
    _ = known.insert(host("host-b"), _given(b, Version(b.version.n + 1000)))
    var live: List[NodeRow]
    try:
        live = r.jobs.live_nodes_reusing(grace, known)
    except e:
        raise Error("reads: " + String(e))
    check(
        len(live) == 3 and live[0] == given_a and live[1] == b and live[2] == c,
        name,
        "the given row at its version, the others as stored",
    )

    r.clock.advance_ns(grace + secs(1))
    var silent: List[NodeRow]
    try:
        silent = r.jobs.live_nodes_reusing(grace, known)
    except e:
        raise Error(name + ": silent past the grace, given or not: " + String(e))
    check(len(silent) == 0, name, "silent past the grace, given or not")
