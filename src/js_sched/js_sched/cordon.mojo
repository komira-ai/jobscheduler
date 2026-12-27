# =============================================================================
# cordon.mojo: cordon and drain: an operator takes a worker out of placement
# without stopping its work (docs/design/fleet-updates.md sections 3.3 and
# 4.2, steps 3 and 4).
#
# The port of crates/js-sched/src/cordon.rs.
#
# A cordoned worker is offered no new lease but a probe pinned to it; the
# leases it holds run on. A drain cordons the worker and waits, until a
# deadline, for those leases to end: it is drained once the worker holds none,
# and paused if the deadline passes first. A drain never kills or gives up a
# lease. A paused drain stays paused even when the leases end later: nothing
# proceeds by itself (section 4.3); the operator drains again with a new
# deadline, or uncordons. An uncordon ends either.
#
# A cordon names a worker, not a session: it holds across the worker's
# streams, so a node that reboots during its update comes back cordoned. The
# scheduler holds it in memory and has no log of its own; a server that must
# keep it across a restart writes it where it keeps its other rows and feeds it
# in again.
#
# The Rust enum `Cordon` is a struct with a tag: `Cordoned` and `Drained` are
# `comptime` members, `Draining(deadline)` and `Paused(deadline)` static
# methods, and `deadline()` reads the field the last two carry. `Cordons`,
# crate-private in Rust, is public here, as Mojo has no crate privacy. Its
# `BTreeMap` is a list of (worker, cordon) entries: nothing reads the cordons
# in order, and each call finds its worker by name. Rust's `progress(now,
# holds: impl Fn(&WorkerId) -> bool)` takes the workers that hold a lease now
# (`holding`) in place of the closure.
# =============================================================================

from js_types.sched import FarmTime, WorkerId

# The tags of `Cordon`, in the Rust declaration order.
comptime _CORDONED: UInt8 = 0
comptime _DRAINING: UInt8 = 1
comptime _DRAINED: UInt8 = 2
comptime _PAUSED: UInt8 = 3


struct Cordon(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Where a cordoned worker is."""

    var _tag: UInt8
    # The drain's deadline: `Draining` and `Paused` only.
    var _deadline: FarmTime

    def __init__(out self, *, _tag: UInt8, _deadline: FarmTime = FarmTime.from_millis(0)):
        self._tag = _tag
        self._deadline = _deadline

    # Placement skips it. Nothing is waited for.
    comptime Cordoned = Cordon(_tag=_CORDONED, _deadline=FarmTime(_v=0))
    # It holds no lease: it may be taken out of service.
    comptime Drained = Cordon(_tag=_DRAINED, _deadline=FarmTime(_v=0))

    @staticmethod
    def Draining(deadline: FarmTime) -> Self:
        """Placement skips it, and its leases are waited for until
        `deadline`, when the drain pauses if leases still run."""
        return Self(_tag=_DRAINING, _deadline=deadline)

    @staticmethod
    def Paused(deadline: FarmTime) -> Self:
        """`deadline` passed while it still held leases. They run on; the
        drain waits for an operator."""
        return Self(_tag=_PAUSED, _deadline=deadline)

    def deadline(self) -> Optional[FarmTime]:
        """The drain's deadline: when a `Draining` worker pauses, or the one
        a `Paused` worker passed. None for `Cordoned` and `Drained`."""
        if self._tag == _DRAINING or self._tag == _PAUSED:
            return Optional[FarmTime](self._deadline)
        return Optional[FarmTime]()

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _DRAINING or self._tag == _PAUSED:
            return self._deadline == other._deadline
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct _Entry(Copyable, Movable):
    """One cordoned worker and where it is."""

    var worker: WorkerId
    var cordon: Cordon


struct Cordons(Copyable, Movable):
    """Every cordoned worker, by name."""

    var _entries: List[_Entry]

    def __init__(out self):
        """No worker cordoned."""
        self._entries = List[_Entry]()

    def _find(self, worker: WorkerId) -> Int:
        """The index of `worker`'s entry, or -1 when it has none."""
        for i in range(len(self._entries)):
            if self._entries[i].worker == worker:
                return i
        return -1

    def skips(self, worker: WorkerId) -> Bool:
        """Whether placement must skip `worker`."""
        return self._find(worker) >= 0

    def get(self, worker: WorkerId) -> Optional[Cordon]:
        """Where `worker` is, if it is cordoned."""
        var i = self._find(worker)
        if i < 0:
            return Optional[Cordon]()
        return Optional[Cordon](self._entries[i].cordon)

    def cordon(mut self, var worker: WorkerId):
        """Cordons `worker`. A drain already under way is left as it is."""
        if self._find(worker) >= 0:
            return
        self._entries.append(_Entry(worker=worker^, cordon=Cordon.Cordoned))

    def drain(mut self, var worker: WorkerId, deadline: FarmTime):
        """Cordons `worker` and (re)starts its drain with `deadline`."""
        var i = self._find(worker)
        if i >= 0:
            self._entries[i].cordon = Cordon.Draining(deadline)
            return
        self._entries.append(_Entry(worker=worker^, cordon=Cordon.Draining(deadline)))

    def uncordon(mut self, worker: WorkerId):
        """Ends `worker`'s cordon and any drain."""
        var i = self._find(worker)
        if i >= 0:
            _ = self._entries.pop(i)

    def progress(mut self, now: FarmTime, holding: List[WorkerId]):
        """Moves every drain on at `now`: drained once the worker is not in
        `holding` (the workers that hold a lease now), else paused once the
        deadline has passed."""
        for i in range(len(self._entries)):
            var cordon = self._entries[i].cordon
            if cordon._tag != _DRAINING:
                continue
            if not _holds(holding, self._entries[i].worker):
                self._entries[i].cordon = Cordon.Drained
            elif now >= cordon._deadline:
                self._entries[i].cordon = Cordon.Paused(cordon._deadline)


def _holds(holding: List[WorkerId], worker: WorkerId) -> Bool:
    """Whether `worker` is in `holding`."""
    for w in holding:
        if w == worker:
            return True
    return False
