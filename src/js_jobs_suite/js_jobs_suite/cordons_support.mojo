# =============================================================================
# cordons_support.mojo: the values, answers and operations the cordon checks
# (cordons.mojo) compare.
#
# Not a port of one Rust file: the private helpers of crates/js-jobs/src/suite/
# cordons.rs (`holder`, `by`, `secs`, `cordon_of`, `injected`, `whole`,
# `cordon_host`, `uncordon_host`, `cordons`, `written`, `queued`,
# `still_queued`), and the answers Rust compares with `assert_eq!`.
#
# Differences from the Rust code:
# - A `Duration` is a `UInt64` of nanoseconds; `Cordon<Duration>` is
#   `Cordon[UInt64]`, and `Duration::MAX` is `UInt64.MAX`.
# - Rust compares `Result`s with `assert_eq!`; the operations here answer an
#   `Answer` (the value rendered as text, or the `JobStoreError`), and `same`
#   compares two of them, so a failed assertion shows both sides. A value is
#   compared by its rendering, a refusal by `JobStoreError`'s own equality.
#   `whole` is applied when a value is rendered, so both sides of a comparison
#   have their time left made whole.
# =============================================================================

from std.os import abort

from js_jobs._ordered import OrderedMap
from js_jobs._time import sat_add, secs_ns
from js_jobs.error import JobStoreError
from js_jobs.keys import allocation as allocation_key
from js_jobs.record import Capacity
from js_jobs.states import JobState
from js_jobs.store.cordons import CordonWrite, UncordonWrite
from js_jobs.store.whole import Placement
from js_jobs.store.written import Written
from js_state_conformance import Backend
from js_types import CordonHolder, HostId, JobId
from js_types.cordon import Asker, Cordon

from .common_marks import state_of
from .fixtures import secs, share
from .harness import Rig
from .say import check, debug_duration_ns, debug_quoted

comptime NS_PER_SEC: UInt64 = 1_000_000_000


def named(name: String, text: String) -> Error:
    """The error `text` of a check `name`: it starts with `"<name>: "`."""
    if text.startswith(name + ": "):
        return Error(text)
    return Error(name + ": " + text)


# ---- the values the checks build and show -----------------------------------


def holder(text: String) -> CordonHolder:
    """The holder `text`; aborts when it is not one."""
    try:
        return CordonHolder.new(text)
    except:
        abort("cordons: a valid holder")


def by(text: String) -> Asker:
    """A request of the holder `text`."""
    return Asker.Holder(holder(text))


def cordon_by(left: UInt64, who: String) -> Cordon[UInt64]:
    """A cordon with `left` seconds to run, held by `who`."""
    return Cordon[UInt64](until=secs(left), holder=Optional[CordonHolder](holder(who)))


def cordon_of(left: UInt64) -> Cordon[UInt64]:
    """A cordon with `left` seconds to run and no holder."""
    return Cordon[UInt64](until=secs(left), holder=Optional[CordonHolder]())


def whole(held: Cordon[UInt64]) -> Cordon[UInt64]:
    """`held` with its time left rounded up to a whole second: a commit costs
    the store's clock a little time, so a cordon read after a write has a few
    milliseconds less than it was given."""
    var rounded = held.until // NS_PER_SEC
    if held.until % NS_PER_SEC > 0:
        rounded = sat_add(rounded, 1)
    return Cordon[UInt64](until=secs_ns(rounded), holder=held.holder.copy())


def show_holder(who: Optional[CordonHolder]) -> String:
    """A holder as Rust's `{:?}` writes an `Option<CordonHolder>`."""
    if who is None:
        return String("None")
    return "Some(" + debug_quoted(who.value().as_str()) + ")"


def show_cordon(held: Cordon[UInt64]) -> String:
    """A cordon as Rust's `{:?}` writes it, its time left made whole."""
    var shown = whole(held)
    return (
        "Cordon { until: "
        + debug_duration_ns(shown.until)
        + ", holder: "
        + show_holder(shown.holder)
        + " }"
    )


def show_write(done: CordonWrite) -> String:
    """A `CordonWrite` as Rust's `{:?}` writes it, its cordon made whole."""
    return (
        "CordonWrite { cordon: "
        + show_cordon(done.cordon)
        + ", already: "
        + String(done.already)
        + ", held_by_other: "
        + String(done.held_by_other)
        + " }"
    )


def show_lift(done: UncordonWrite) -> String:
    """An `UncordonWrite` as Rust's `{:?}` writes it, its cordon made
    whole."""
    var left = String("None")
    if done.cordon is not None:
        left = "Some(" + show_cordon(done.cordon.value()) + ")"
    return (
        "UncordonWrite { lifted: "
        + String(done.lifted)
        + ", held_by_other: "
        + String(done.held_by_other)
        + ", cordon: "
        + left
        + " }"
    )


def show_map(all: OrderedMap[HostId, Cordon[UInt64]]) -> String:
    """The cordons by host as Rust's `{:?}` writes a `BTreeMap`."""
    var out = String("{")
    for i in range(len(all)):
        if i > 0:
            out += ", "
        out += debug_quoted(all.key_at(i).as_str()) + ": " + show_cordon(all.value_at(i))
    out += "}"
    return out^


# ---- answers ------------------------------------------------------------------


struct Answer(Copyable, Movable):
    """What an operation answered: the value, rendered as text, or the error
    (Rust's `Result<T, JobStoreError>` of a `{:?}`-comparable `T`)."""

    # The rendered value when the operation succeeded.
    var shown: Optional[String]
    # The error when it failed.
    var error: Optional[JobStoreError]

    def __init__(out self, var shown: Optional[String], var error: Optional[JobStoreError]):
        """An answer of either."""
        self.shown = shown^
        self.error = error^

    @staticmethod
    def ok(var shown: String) -> Self:
        """`Ok(shown)`."""
        return Self(Optional[String](shown^), Optional[JobStoreError]())

    @staticmethod
    def err(var error: JobStoreError) -> Self:
        """`Err(error)`."""
        return Self(Optional[String](), Optional[JobStoreError](error^))

    def same_as(self, other: Self) -> Bool:
        """Whether both are the same value or the same error."""
        if self.shown is not None and other.shown is not None:
            return self.shown.value() == other.shown.value()
        if self.error is not None and other.error is not None:
            return self.error.value() == other.error.value()
        return False

    def text(self) -> String:
        """The answer as Rust's `{:?}` writes a `Result`."""
        if self.shown is not None:
            return "Ok(" + self.shown.value() + ")"
        return "Err(" + String(self.error.value()) + ")"


def same(got: Answer, want: Answer, name: String, what: String) raises:
    """Rust's `assert_eq!(got, want, "{name}: {what}")` of two answers."""
    if not got.same_as(want):
        raise Error(
            name + ": " + what + " (left: " + got.text() + ", right: " + want.text() + ")"
        )


def expect_ok(got: Answer, what: String) raises:
    """Rust's `.expect(what)`: raises `what` and the error unless `got` is
    `Ok`."""
    if got.error is not None:
        raise Error(what + ": " + String(got.error.value()))


def want_write(held: Cordon[UInt64], already: Bool, held_by_other: Bool = False) -> Answer:
    """`Ok(CordonWrite { cordon: held, already, held_by_other })`."""
    return Answer.ok(show_write(CordonWrite(held.copy(), already, held_by_other)))


def want_lift(
    lifted: Bool, held_by_other: Bool, held: Optional[Cordon[UInt64]]
) -> Answer:
    """`Ok(UncordonWrite { lifted, held_by_other, cordon: held })`."""
    return Answer.ok(show_lift(UncordonWrite(lifted, held_by_other, held.copy())))


def only(on: HostId, held: Cordon[UInt64]) -> Answer:
    """`Ok` of the cordons of one host."""
    var all = OrderedMap[HostId, Cordon[UInt64]]()
    _ = all.insert(on.copy(), held.copy())
    return Answer.ok(show_map(all))


def none_in_force() -> Answer:
    """`Ok` of no cordons."""
    return Answer.ok(show_map(OrderedMap[HostId, Cordon[UInt64]]()))


def yes(value: Bool) -> Answer:
    """`Ok(value)`."""
    return Answer.ok(String(value))


def count(value: Int) -> Answer:
    """`Ok(value)`."""
    return Answer.ok(String(value))


def unit() -> Answer:
    """`Ok(())`."""
    return Answer.ok(String("()"))


# ---- the operations, answered as the checks compare them --------------------


def cordon_host[
    B: Backend
](rig: Rig[B], on: HostId, lease_ns: UInt64, who: Asker) -> Answer:
    """`cordon_host` on `rig`; the cordon's time left is made whole when it is
    shown."""
    try:
        return Answer.ok(show_write(rig.jobs.cordon_host(on, lease_ns, who)))
    except e:
        return Answer.err(e.copy())


def uncordon_host[
    B: Backend
](rig: Rig[B], on: HostId, who: Optional[CordonHolder]) -> Answer:
    """`uncordon_host` on `rig`; the cordon's time left is made whole when it
    is shown."""
    try:
        return Answer.ok(show_lift(rig.jobs.uncordon_host(on, who.copy())))
    except e:
        return Answer.err(e.copy())


def lifted[
    B: Backend
](rig: Rig[B], on: HostId, who: Optional[CordonHolder]) -> Answer:
    """Whether `uncordon_host` lifted a cordon."""
    try:
        return yes(rig.jobs.uncordon_host(on, who.copy()).lifted)
    except e:
        return Answer.err(e.copy())


def cordons_of[B: Backend](rig: Rig[B]) -> Answer:
    """`cordons` on `rig`, each time left made whole."""
    try:
        return Answer.ok(show_map(rig.jobs.cordons()))
    except e:
        return Answer.err(e.copy())


def cordons_len[B: Backend](rig: Rig[B]) -> Answer:
    """How many cordons `cordons` lists."""
    try:
        return count(len(rig.jobs.cordons()))
    except e:
        return Answer.err(e.copy())


def restore[B: Backend](rig: Rig[B], on: HostId, held: Cordon[UInt64]) -> Answer:
    """`restore_cordon` on `rig`."""
    try:
        return yes(rig.jobs.restore_cordon(on, held))
    except e:
        return Answer.err(e.copy())


def restore_all[
    B: Backend
](rig: Rig[B], held: OrderedMap[HostId, Cordon[UInt64]]) -> Answer:
    """`restore_cordons` on `rig`."""
    try:
        return yes(rig.jobs.restore_cordons(held))
    except e:
        return Answer.err(e.copy())


def place[B: Backend](rig: Rig[B], id: JobId, on: HostId) -> Answer:
    """`place` of the job `id` on `on` with a share, its answer dropped."""
    try:
        _ = rig.jobs.place(id, on.copy(), share())
        return unit()
    except e:
        return Answer.err(e.copy())


def place_with[B: Backend](rig: Rig[B], id: JobId, on: HostId) -> Answer:
    """`place_with` of the job `id` on `on` with a share and the default
    placement, its answer dropped."""
    try:
        _ = rig.jobs.place_with(id, on.copy(), share(), Placement())
        return unit()
    except e:
        return Answer.err(e.copy())


def place_claimed[B: Backend](rig: Rig[B], id: JobId, on: HostId) -> Answer:
    """`place_claimed` of the job `id` on `on` with a share, the default
    placement and no capacity, its answer dropped."""
    try:
        _ = rig.jobs.place_claimed(id, on, share(), Placement(), Optional[Capacity]())
        return unit()
    except e:
        return Answer.err(e.copy())


def written[B: Backend](rig: Rig[B]) raises -> Written:
    """What the job store has written so far."""
    try:
        return rig.jobs.written()
    except e:
        raise Error("reads: " + String(e))


def still_queued[B: Backend](rig: Rig[B], id: JobId, what: String) raises:
    """Asserts that the job `id` is queued with no allocation: a placement
    that was refused committed neither row."""
    var state = state_of(rig.jobs, id)
    check(
        state is not None and state.value() == JobState.Queued,
        what,
        "the job left the queue",
    )
    check(rig.raw(allocation_key(id)) is None, what, "an allocation was written")


def one(byte: UInt8) -> List[UInt8]:
    """A row of the one byte `byte`."""
    var row = List[UInt8]()
    row.append(byte)
    return row^


