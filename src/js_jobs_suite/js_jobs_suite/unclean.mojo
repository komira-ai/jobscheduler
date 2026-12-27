# =============================================================================
# unclean.mojo: the unclean hosts as the node rows say them
# (`JobStore.unclean_nodes`): kept between calls, over a store that tells its
# head (from the feed) and over one that tells none (from the job store's own
# writes).
#
# The port of crates/js-jobs/src/suite/unclean.rs: the check
# `the_unclean_hosts_follow_the_rows_between_calls` and the helper `hello`.
#
# Differences from the Rust code:
# - The check is `def <name>[B: Backend](backend: B) raises`; a failed
#   assertion raises an `Error` whose text is `"<name>: <message of Rust>"`.
# - Rust's `Ok(set)` comparisons are made on the set the call returned; the
#   sets are `OrderedSet[HostId]`.
# - The closure `unclean` is the function `_set_listing`.
# =============================================================================

from js_jobs._ordered import OrderedMap, OrderedSet
from js_jobs.node import NodeHello, NodeRow, SessionDigest
from js_state_conformance import Backend
from js_types import HostId
from js_wire import Phase

from .fixtures import host
from .harness import Rig, rig
from .say import check, debug_quoted


def _hello() -> NodeHello:
    """What a hello announces in these checks."""
    var digest = List[UInt8]()
    for _ in range(32):
        digest.append(5)
    return NodeHello(
        session=Optional[SessionDigest](SessionDigest.new(digest^)),
        pool=String("pool-u"),
        claim=None,
        shape=None,
        labels=OrderedMap[String, String](),
        phase=Phase.Serving,
        agent_process=None,
        agent_version=None,
        swap_bytes=None,
        agent_start_secs=None,
        silence_limit_ms=None,
    )


def _say_hello[B: Backend](rig: Rig[B], on: HostId) raises:
    """Says the hello of the host `on`."""
    try:
        _ = rig.jobs.hello_node(on, _hello())
    except e:
        raise Error("a hello: " + String(e))


def _the_row[B: Backend](rig: Rig[B], on: HostId) raises -> NodeRow:
    """The row of the host `on`; raises `a row` when there is none."""
    var row = Optional[NodeRow]()
    try:
        row = rig.jobs.read_node(on)
    except e:
        raise Error("reads: " + String(e))
    if row is None:
        raise Error("a row")
    return row.take()


def _set_listing[
    B: Backend
](rig: Rig[B], listed_clean: Bool, on: HostId) raises:
    """Settles the row of the host `on` so that its last listing was clean, or
    unclean, as `listed_clean` says."""
    var found = _the_row(rig, on)
    var state = found.record.state.copy()
    state.last_listing_clean = listed_clean
    var settled = Optional[NodeRow]()
    try:
        settled = rig.jobs.settle_node(found, state^)
    except e:
        raise Error("settles: " + String(e))
    if settled is None:
        raise Error("at the version")


def _only(first: HostId) -> OrderedSet[HostId]:
    """The set of the host `first`."""
    var out = OrderedSet[HostId]()
    _ = out.insert(first.copy())
    return out^


def _both(first: HostId, second: HostId) -> OrderedSet[HostId]:
    """The set of the hosts `first` and `second`."""
    var out = _only(first)
    _ = out.insert(second.copy())
    return out^


def _expect_unclean[
    B: Backend
](
    rig: Rig[B], want: OrderedSet[HostId], name: String, what: String
) raises:
    """Raises the check's `what` unless `unclean_nodes` answers `want`."""
    var got: OrderedSet[HostId]
    try:
        got = rig.jobs.unclean_nodes()
    except e:
        raise Error(name + ": " + what + ": " + String(e))
    if not (got == want):
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + _hosts_text(got)
            + ", right: "
            + _hosts_text(want)
            + ")"
        )


def _hosts_text(hosts: OrderedSet[HostId]) -> String:
    """Rust's `Debug` of a set of hosts: `{"a", "b"}`."""
    var out = String("{")
    var keys = hosts.keys()
    for i in range(len(keys)):
        if i > 0:
            out += ", "
        out += debug_quoted(keys[i].as_str())
    return out + "}"


def the_unclean_hosts_follow_the_rows_between_calls[B: Backend](backend: B) raises:
    """A host's row says its last listing was unclean, then clean again, then
    the row is forgotten, and a row written before the first call is read by it:
    each call answers what the rows say then. The writes go through the job
    store that reads, on every backend: one with a head brings its set up to
    date from the feed, one without from the job store's own writes.

    Catches a set that is read once and kept (a host that listed a job it holds
    no allocation for would take jobs again, or a clean one would never take
    one), and one that misses a write made before it was first read."""
    var name = String("the_unclean_hosts_follow_the_rows_between_calls")
    var r = rig(backend)
    var early = host("host-early")
    var late = host("host-late")
    _say_hello(r, early)
    _set_listing(r, False, early)
    _expect_unclean(r, _only(early), name, "the first call")
    _expect_unclean(r, _only(early), name, "nothing written")

    _say_hello(r, late)
    _set_listing(r, False, late)
    _expect_unclean(r, _both(early, late), name, "a new unclean")
    _set_listing(r, True, early)
    _expect_unclean(r, _only(late), name, "clean again")
    var version = _the_row(r, late).version
    var forgotten: Bool
    try:
        forgotten = r.jobs.forget_node(late, version)
    except e:
        raise Error(name + ": forget_node: " + String(e))
    check(forgotten, name, "forget_node did not answer true")
    _expect_unclean(r, OrderedSet[HostId](), name, "forgotten")
