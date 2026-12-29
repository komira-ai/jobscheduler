# =============================================================================
# marks.mojo: the marks of scale-down: a host taken out of use so that it can
# be given back.
#
# The port of crates/js-registry/src/registry/marks.rs (`Leaving` is in
# `record`). A host goes unmarked, then draining, then releasing, then removed.
# A marked host takes no new job; the job engine reads the mark in the host's
# view. `drain` and `release_host` set their mark only if the host is quiet at
# that moment (it lists no run), and they check and set under the registry's
# lock. A busy host answers `Busy` and keeps the mark it had. The marks are
# held in memory; a server with a job store mirrors its rows into them
# (`mirror_marks_of`), and the scaler marks a host whose release was under way
# before a restart with `mark_ending_of` ahead of its first hello.
#
# Differences from Rust:
#   - `Busy` is one struct with a tag, raised as an error; its texts are the
#     Rust messages.
#   - `remove_host` answers whether it dropped a record, so that the registry,
#     which holds the placer, tells it the host is gone.
#   - A `BTreeMap<HostId, HostMark>` is an `OrderedMap`.
# =============================================================================

from js_types import HostId, HostMark

from .ordered import OrderedMap, set_insert, set_remove
from .record import Leaving
from .state import _State


@fieldwise_init
struct Busy(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a mark call was refused. The first two say the host is busy, or not
    the host the call is for; the rest say the call does not apply to the mark
    the host has."""

    var _v: UInt8

    # The registry does not hold the host.
    comptime UnknownHost = Busy(_v=0)
    # The host lists a run.
    comptime Runs = Busy(_v=1)
    # `release_host` on a host that is not draining.
    comptime NotDraining = Busy(_v=2)
    # `remove` on a host that is not releasing.
    comptime NotReleasing = Busy(_v=3)
    # `drain` or `undrain` on a host that is releasing: the mark is not undone.
    comptime Releasing = Busy(_v=4)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust message of the variant."""
        if self._v == 0:
            writer.write("the registry does not hold the host")
        elif self._v == 1:
            writer.write("the host has runs")
        elif self._v == 2:
            writer.write("the host is not draining")
        elif self._v == 3:
            writer.write("the host is not releasing")
        else:
            writer.write("the host is releasing")


def drain_host(mut state: _State, host: HostId) raises Busy:
    """Marks `host` draining if it is quiet. Draining a draining host is ok
    and changes nothing."""
    var at = state.records.find(host)
    if at < 0:
        raise Busy.UnknownHost
    ref record = state.records.items[at]
    if record.leaving:
        if record.leaving.value() == Leaving.Releasing:
            raise Busy.Releasing
        return
    if not record.quiet():
        raise Busy.Runs
    record.leaving = Optional[Leaving](Leaving.Draining)


def retire_host(mut state: _State, host: HostId) raises Busy:
    """Marks `host` draining whether or not it is quiet. Retiring a draining
    host is ok and changes nothing; a releasing host is refused."""
    var at = state.records.find(host)
    if at < 0:
        raise Busy.UnknownHost
    ref record = state.records.items[at]
    if record.leaving and record.leaving.value() == Leaving.Releasing:
        raise Busy.Releasing
    record.leaving = Optional[Leaving](Leaving.Draining)


def undrain_host(mut state: _State, host: HostId) raises Busy:
    """Clears the draining mark of `host`. A host with no mark is left as it
    is; a releasing host is refused."""
    var at = state.records.find(host)
    if at < 0:
        raise Busy.UnknownHost
    ref record = state.records.items[at]
    if record.leaving and record.leaving.value() == Leaving.Releasing:
        raise Busy.Releasing
    record.leaving = Optional[Leaving]()


def release_marked(mut state: _State, host: HostId) raises Busy:
    """Marks the draining `host` releasing, only if it is still quiet.
    Releasing a releasing host is ok."""
    var at = state.records.find(host)
    if at < 0:
        raise Busy.UnknownHost
    ref record = state.records.items[at]
    if not record.leaving:
        raise Busy.NotDraining
    if record.leaving.value() == Leaving.Releasing:
        return
    if not record.quiet():
        raise Busy.Runs
    record.leaving = Optional[Leaving](Leaving.Releasing)


def remove_host(mut state: _State, host: HostId) raises Busy -> Bool:
    """Drops the releasing `host`, binding and runs included, and frees its
    place in the pool's machine limit. A host the registry does not hold is
    already removed: its mark kept ahead of a hello ends, and the answer is
    false. Answers true when a record was dropped."""
    var at = state.records.find(host)
    if at < 0:
        _ = set_remove(state.ending, host)
        return False
    if not state.records.items[at].leaving or state.records.items[at].leaving.value() != Leaving.Releasing:
        raise Busy.NotReleasing
    _ = state.book.remove_free(host)
    _ = state.records.drop(host)
    _ = set_remove(state.ending, host)
    return True


def mark_ending_of(mut state: _State, host: HostId):
    """Marks `host` releasing whether or not it is quiet, and keeps the mark
    for a host the registry does not hold yet: its first hello is admitted
    already marked."""
    _ = set_insert(state.ending, host.copy())
    var at = state.records.find(host)
    if at >= 0:
        state.records.items[at].leaving = Optional[Leaving](Leaving.Releasing)


def mirror_marks_of(mut state: _State, marks: OrderedMap[HostId, HostMark]):
    """Sets the marks of the held hosts from `marks`: a host named draining or
    releasing gets that mark, and a held host the map does not name, or names
    with any other mark, loses its mark. A host the registry does not hold is
    ignored; the hosts marked ending ahead of their hello stay marked for it."""
    for i in range(len(state.records.ids)):
        var named = marks.get(state.records.ids[i])
        var leaving = Optional[Leaving]()
        if named:
            if named.value() == HostMark.Draining:
                leaving = Optional[Leaving](Leaving.Draining)
            elif named.value() == HostMark.Releasing:
                leaving = Optional[Leaving](Leaving.Releasing)
        state.records.items[i].leaving = leaving
