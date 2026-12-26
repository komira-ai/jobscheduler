# =============================================================================
# node_swap.mojo: the swap facts in a host's presence row after its hello: a
# beat that reports new ones writes them over the row's claim and swap size
# (`JobStore.beat_node_with`), which every server reads, and a beat that
# decides nothing of them keeps them.
#
# The port of crates/js-jobs/src/suite/node_swap.rs: the check
# `a_beat_writes_the_claim_and_swap_size_it_decides` and its helpers `claim` and
# `hello`.
#
# Differences from the Rust code:
# - The closure `|record| NodeBeat { state: record.state.clone(), claim:
#   Some(big.clone()), swap_bytes: Some(64 << 30) }` is the struct `SwapBeat`,
#   a `BeatUpdate`; the closure `|record| record.state.clone()` is `KeepState`
#   of beats.mojo.
# - The second writer (`rig.other()`) is a `JobStore` over the wrapped store
#   as in Rust; a fixture that Rust builds with `.expect(..)` aborts here
#   when its input is refused.
# - A failed assertion raises an `Error` whose text starts with the check's
#   name.
# =============================================================================

from std.os import abort

from js_jobs._eq import _opt_eq
from js_jobs._ordered import OrderedMap
from js_jobs.node import (
    Beat,
    NodeBeat,
    NodeHello,
    NodeRecord,
    NodeRow,
    SessionDigest,
)
from js_jobs.store.nodes import BeatUpdate
from js_state_conformance import Backend
from js_types import Resources, Shape, TextMap
from js_wire import Phase

from .beats import KeepState
from .common_nodes import applied_row
from .fixtures import host
from .harness import rig as make_rig
from .say import check


def claim(swap: String) -> Shape:
    """A claim of 8 cores and 32 GiB with the swap size `swap`."""
    var resources: Resources
    try:
        resources = Resources.new(8000, UInt64(32) << 30, 0, Optional[String]())
    except:
        abort("node_swap: resources")
    var caps = TextMap()
    _ = caps.insert(String("os"), String("linux"))
    _ = caps.insert(String("swap-bytes"), swap)
    return Shape.new(resources^, caps^)


def hello() -> NodeHello:
    """A hello that claims 8 GiB of swap."""
    var digest = List[UInt8]()
    for _ in range(32):
        digest.append(7)
    return NodeHello(
        session=Optional[SessionDigest](SessionDigest.new(digest^)),
        pool=String("pool-a"),
        claim=Optional[Shape](claim("8589934592")),
        shape=None,
        labels=OrderedMap[String, String](),
        phase=Phase.Serving,
        agent_process=None,
        agent_version=None,
        swap_bytes=Optional[UInt64](UInt64(8) << 30),
        agent_start_secs=None,
        silence_limit_ms=None,
    )


struct SwapBeat(BeatUpdate, Copyable, Movable):
    """An update that keeps the row's state and writes a claim and a swap size
    over the row's."""

    # The claim the beat writes.
    var claim: Shape
    # The swap size the beat writes.
    var swap_bytes: UInt64

    def __init__(out self, var claim: Shape, swap_bytes: UInt64):
        """An update that writes `claim` and `swap_bytes`."""
        self.claim = claim^
        self.swap_bytes = swap_bytes

    def update(mut self, record: NodeRecord) -> NodeBeat:
        """The state of `record`, unchanged, with this update's claim and swap
        size."""
        return NodeBeat(
            state=record.state.copy(),
            claim=Optional[Shape](self.claim.copy()),
            swap_bytes=Optional[UInt64](self.swap_bytes),
        )


def _kept(
    row: NodeRow, claim: Shape, swap_bytes: UInt64, seq: UInt64
) -> Bool:
    """Whether `row` holds `claim`, `swap_bytes` and the beat sequence `seq`
    as its last applied beat's."""
    var beat_seq = Optional[UInt64]()
    if row.record.last_beat is not None:
        beat_seq = row.record.last_beat.value().seq
    return (
        _opt_eq(row.record.claim, Optional[Shape](claim.copy()))
        and _opt_eq(row.record.swap_bytes, Optional[UInt64](swap_bytes))
        and _opt_eq(beat_seq, Optional[UInt64](seq))
    )


def a_beat_writes_the_claim_and_swap_size_it_decides[
    B: Backend
](backend: B) raises:
    """A beat through one server that writes a new claim and swap size (64
    GiB) is what that beat's row holds and what another server reads, with the
    state the same beat decided; a later beat through the other server that
    decides only the state keeps them; and the host's next hello writes its
    own."""
    var name = String("a_beat_writes_the_claim_and_swap_size_it_decides")
    var rig = make_rig(backend)
    var other = rig.other()
    var node = host("host-a")
    try:
        _ = other.hello_node(node, hello())
    except e:
        raise Error(name + ": a hello: " + String(e))
    var big = claim("68719476736")
    var big_swap = UInt64(64) << 30
    var swapping = SwapBeat(big.copy(), big_swap)
    var beat: Beat
    try:
        beat = rig.jobs.beat_node_with(node, 1, Optional[UInt64](1), swapping)
    except e:
        raise Error(name + ": answers: " + String(e))
    var row = applied_row(beat)
    check(_kept(row, big, big_swap, 1), name, "the beat's row")
    var read_: Optional[NodeRow]
    try:
        read_ = other.read_node(node)
    except e:
        raise Error(name + ": reads: " + String(e))
    check(read_ is not None, name, "reads: a row")
    check(
        read_.value() == row,
        name,
        "another server does not read the beat's row",
    )
    var keeping = KeepState()
    var plain: Beat
    try:
        plain = other.beat_node(node, 1, Optional[UInt64](2), keeping)
    except e:
        raise Error(name + ": answers: " + String(e))
    var plain_row = applied_row(plain)
    check(_kept(plain_row, big, big_swap, 2), name, "a plain beat dropped them")
    var again: NodeRow
    try:
        again = rig.jobs.hello_node(node, hello())
    except e:
        raise Error(name + ": a hello: " + String(e))
    check(
        _opt_eq(again.record.claim, Optional[Shape](claim("8589934592")))
        and _opt_eq(
            again.record.swap_bytes, Optional[UInt64](UInt64(8) << 30)
        ),
        name,
        "a hello",
    )
