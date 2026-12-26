# =============================================================================
# cordon.mojo: the rule of a host's cordon and of who holds it, which every
# place that keeps a cordon applies: the job store's cordon rows, by which a
# server with the job service decides, and the registry of a server without it.
#
# The port of `js_types::cordon` (crates/js-types/src/cordon.rs).
#
# A cordon in force lapses at its `until` and may name its holder (`Cordon`).
# A request names who asks (`Asker`):
#
#   - with no cordon in force, any request places one, until the time it asks
#     for, held by the holder it names (or by none);
#   - a request that names no holder (`Asker.Unnamed`: an operator's call, an
#     agent's update hook, a requester of an earlier release) extends the
#     cordon in force, never shortening it; when it extends it past its end,
#     the cordon becomes unnamed, so its holder's lift does not end what the
#     unnamed requester asked for (a request that does not extend it leaves
#     the holder as it is);
#   - a request of the cordon's own holder (`Asker.Holder`) renews it the same
#     way;
#   - a request of another holder leaves the cordon in force as it is, and
#     says so (`Cordoning.held_by_other`): a requester that died is not kept
#     alive by the next one, so its cordon lapses at the end of its last
#     request;
#   - a take-over (`Asker.TakeOver`) makes the cordon in force the asker's,
#     and extends it as a renewal does.
#
# A lift (`uncordon`) that names a holder ends only that holder's cordon; one
# that names none ends any. The time `T` is the deciding clock's, or the time a
# cordon has left (`Cordon[UInt64]` of nanoseconds) where a cordon passes from
# one clock to another.
#
# A Rust `Option<&Cordon<T>>` is an `Optional[Cordon[T]]` (a copy), and the
# generic `T: Ord + Copy` is any type that is `Comparable` and
# `ImplicitlyCopyable`.
# =============================================================================

from .ids import CordonHolder

comptime _UNNAMED: UInt8 = 0
comptime _HOLDER: UInt8 = 1
comptime _TAKE_OVER: UInt8 = 2


struct Asker(Copyable, Equatable, Movable):
    """Who asks for a cordon.

    `Unnamed`: a requester that names no holder: it extends any cordon in
    force, and a cordon it extends past its end becomes unnamed. `Holder`: the
    holder named: it places a cordon when none is in force and renews one it
    holds, and leaves one that another holds as it is. `TakeOver`: the holder
    named, taking over the cordon in force whoever holds it.

    `value` is the holder the variant names; None for `Unnamed`.
    """

    var _tag: UInt8
    var value: Optional[CordonHolder]

    def __init__(out self, *, _tag: UInt8, var value: Optional[CordonHolder]):
        self._tag = _tag
        self.value = value^

    @staticmethod
    def Unnamed() -> Self:
        """A requester that names no holder."""
        return Self(_tag=_UNNAMED, value=None)

    @staticmethod
    def Holder(var holder: CordonHolder) -> Self:
        """The holder named: it places and renews its own cordon."""
        return Self(_tag=_HOLDER, value=Optional[CordonHolder](holder^))

    @staticmethod
    def TakeOver(var holder: CordonHolder) -> Self:
        """The holder named, taking over the cordon in force whoever holds
        it."""
        return Self(_tag=_TAKE_OVER, value=Optional[CordonHolder](holder^))

    def is_unnamed(self) -> Bool:
        """Whether this is `Unnamed`."""
        return self._tag == _UNNAMED

    def is_holder(self) -> Bool:
        """Whether this is `Holder`."""
        return self._tag == _HOLDER

    def is_take_over(self) -> Bool:
        """Whether this is `TakeOver`."""
        return self._tag == _TAKE_OVER

    def holder(self) -> Optional[CordonHolder]:
        """The holder the request names, if it names one."""
        return self.value.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and _same_holder(self.value, other.value)


struct Cordon[T: Comparable & ImplicitlyCopyable & Copyable & Movable & Deinitable](
    Copyable, Equatable, Movable
):
    """A cordon in force: when it lapses (on the deciding clock, or the time it
    has left) and who holds it, when a holder placed or took it."""

    # When the cordon lapses.
    var until: Self.T
    # The holder, when the cordon was placed or taken over by a request that
    # named one.
    var holder: Optional[CordonHolder]

    def __init__(out self, *, until: Self.T, var holder: Optional[CordonHolder]):
        self.until = until
        self.holder = holder^

    def __eq__(self, other: Self) -> Bool:
        return self.until == other.until and _same_holder(
            self.holder, other.holder
        )


@fieldwise_init
struct Cordoning[T: Comparable & ImplicitlyCopyable & Copyable & Movable & Deinitable](
    Copyable, Equatable, Movable
):
    """What a cordon request does (`cordon`)."""

    # The cordon in force after the request.
    var cordon: Cordon[Self.T]
    # Whether a cordon was in force before the request.
    var already: Bool
    # Whether the cordon in force is another holder's and was left as it was:
    # the request changed nothing.
    var held_by_other: Bool

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cordon == other.cordon
            and self.already == other.already
            and self.held_by_other == other.held_by_other
        )


@fieldwise_init
struct Uncordoning(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a lift does (`uncordon`)."""

    # Whether a cordon was in force and the lift ends it.
    var lifted: Bool
    # Whether a cordon is in force that another holder holds, so the lift
    # leaves it.
    var held_by_other: Bool

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lifted == other.lifted
            and self.held_by_other == other.held_by_other
        )


def cordon[
    T: Comparable & ImplicitlyCopyable & Copyable & Movable & Deinitable
](held: Optional[Cordon[T]], wanted: T, by: Asker) -> Cordoning[T]:
    """What a cordon request of `by`, for a cordon until `wanted`, does to
    `held`, the cordon in force (None when there is none or it has lapsed): the
    rule of the module docs."""
    if not held:
        return Cordoning[T](
            cordon=Cordon[T](until=wanted, holder=by.holder()),
            already=False,
            held_by_other=False,
        )
    var current = held.value().copy()
    var holder = Optional[CordonHolder]()
    if by.is_unnamed():
        if current.until < wanted:
            holder = None
        else:
            holder = current.holder.copy()
    elif by.is_holder():
        if _holds(current.holder, by.value.value()):
            holder = current.holder.copy()
        else:
            return Cordoning[T](
                cordon=current^, already=True, held_by_other=True
            )
    else:
        holder = by.holder()
    var until = current.until
    if until < wanted:
        until = wanted
    return Cordoning[T](
        cordon=Cordon[T](until=until, holder=holder^),
        already=True,
        held_by_other=False,
    )


def uncordon[
    T: Comparable & ImplicitlyCopyable & Copyable & Movable & Deinitable
](held: Optional[Cordon[T]], holder: Optional[CordonHolder]) -> Uncordoning:
    """What a lift that names `holder` (or none) does to `held`, the cordon in
    force (None when there is none or it has lapsed)."""
    if not held:
        return Uncordoning(lifted=False, held_by_other=False)
    var ours = True
    if holder:
        ours = _holds(held.value().holder, holder.value())
    return Uncordoning(lifted=ours, held_by_other=not ours)


def _holds(held: Optional[CordonHolder], asker: CordonHolder) -> Bool:
    """Whether `held` names `asker` as its holder."""
    return Bool(held) and held.value() == asker


def _same_holder(a: Optional[CordonHolder], b: Optional[CordonHolder]) -> Bool:
    """Whether two holders are both absent or the same."""
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not a and not b
