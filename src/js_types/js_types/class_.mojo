# =============================================================================
# class.mojo: `Admission`, `ResourceClass` and `ClassError`: how a kind of
# lease is admitted and what a request of it must hold.
#
# The port of `js_types::class` (crates/js-types/src/class.rs).
#
# `ClassError` has the one variant `TooFewGpus`; its `class` field is
# `class_id` here.
# =============================================================================

from .ids import ClassId
from .resources import Dims, Resources

comptime _BOOK: UInt8 = 0
comptime _BOOK_ALL: UInt8 = 1
comptime _WHOLE: UInt8 = 2


struct Admission(Copyable, Equatable, Movable):
    """How a kind of lease is admitted (design section 6.2).

    `Book(dims)`: gate on these dimensions and count every dimension in the
    booked total; `value` is the gate set. `BookAll`: book every dimension of
    the host, so the lease holds the whole host with no overcommit. `Whole`: a
    whole host: `BookAll` plus a reservation, a quiet gate and caps; until
    those land, every consumer treats it exactly as `BookAll`. For the last
    two, `value` is an empty set and means nothing.
    """

    var _tag: UInt8
    # The gate set of `Book`; empty for the other variants.
    var value: Dims

    def __init__(out self, *, _tag: UInt8, var value: Dims):
        self._tag = _tag
        self.value = value^

    @staticmethod
    def Book(var dims: Dims) -> Self:
        """Gate on `dims` and count every dimension in the booked total."""
        return Self(_tag=_BOOK, value=dims^)

    @staticmethod
    def BookAll() -> Self:
        """Book every dimension of the host, so the lease holds the whole host
        with no overcommit."""
        return Self(_tag=_BOOK_ALL, value=Dims())

    @staticmethod
    def Whole() -> Self:
        """A whole host: `BookAll` plus a reservation, a quiet gate and
        caps."""
        return Self(_tag=_WHOLE, value=Dims())

    def is_book(self) -> Bool:
        """Whether this is `Book`."""
        return self._tag == _BOOK

    def is_book_all(self) -> Bool:
        """Whether this is `BookAll`."""
        return self._tag == _BOOK_ALL

    def is_whole(self) -> Bool:
        """Whether this is `Whole`."""
        return self._tag == _WHOLE

    def books_whole_host(self) -> Bool:
        """Whether a lease of this mode holds a whole host: true for `BookAll`
        and `Whole`."""
        return self._tag == _BOOK_ALL or self._tag == _WHOLE

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _BOOK:
            return self.value == other.value
        return True


struct ClassError(Copyable, Equatable, Movable, Writable):
    """A request did not meet its class's minimum. The one variant is
    `TooFewGpus`: the request asks for fewer GPUs than the class needs. It
    writes `class <class> needs at least <min> gpus, request has <have>`."""

    # The class that was asked for.
    var class_id: ClassId
    # The class's minimum.
    var min: UInt64
    # What the request had.
    var have: UInt64

    def __init__(out self, *, var class_id: ClassId, min: UInt64, have: UInt64):
        self.class_id = class_id^
        self.min = min
        self.have = have

    @staticmethod
    def TooFewGpus(var class_id: ClassId, min: UInt64, have: UInt64) -> Self:
        """The request asks for fewer GPUs than the class needs."""
        return Self(class_id=class_id^, min=min, have=have)

    def is_too_few_gpus(self) -> Bool:
        """Whether this is `TooFewGpus`, the one variant."""
        return True

    def __eq__(self, other: Self) -> Bool:
        return (
            self.class_id == other.class_id
            and self.min == other.min
            and self.have == other.have
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "class ",
            self.class_id,
            " needs at least ",
            self.min,
            " gpus, request has ",
            self.have,
        )


struct ResourceClass(Copyable, Equatable, Movable):
    """A resource class as data: how it is admitted and what a request of it
    must hold."""

    var _id: ClassId
    var _admission: Admission
    var _min_gpus: UInt64

    def __init__(
        out self,
        *,
        var _id: ClassId,
        var _admission: Admission,
        _min_gpus: UInt64,
    ):
        self._id = _id^
        self._admission = _admission^
        self._min_gpus = _min_gpus

    @staticmethod
    def new(var id: ClassId, var admission: Admission, min_gpus: UInt64) -> Self:
        """A class with this id, admission mode and GPU minimum."""
        return Self(_id=id^, _admission=admission^, _min_gpus=min_gpus)

    @staticmethod
    def whole_node() -> Self:
        """The shipped whole-node class: a whole host (`Whole`) for a request
        of any GPU count, including none."""
        return Self.new(ClassId.from_trusted("whole-node"), Admission.Whole(), 0)

    @staticmethod
    def gpu_host() -> Self:
        """The retained alias for GPU testing: a whole host with at least one
        GPU of a class the request names. It stays admitted `BookAll`, as
        merged, until its agents report a prepared host: only then does it
        take the whole-node reservation, quiet gate and caps
        (docs/design/whole-node.md, section 1)."""
        return Self.new(ClassId.from_trusted("gpu-host"), Admission.BookAll(), 1)

    def id(self) -> ClassId:
        """The class id."""
        return self._id.copy()

    def admission(self) -> Admission:
        """The admission mode."""
        return self._admission.copy()

    def min_gpus(self) -> UInt64:
        """The fewest GPUs a request of this class may ask for."""
        return self._min_gpus

    def check(self, wanted: Resources) raises ClassError:
        """Whether `wanted` meets the class minimum; raises `TooFewGpus`
        when it does not."""
        if wanted.gpus() < self._min_gpus:
            raise ClassError.TooFewGpus(
                self._id.copy(), self._min_gpus, wanted.gpus()
            )

    def __eq__(self, other: Self) -> Bool:
        return (
            self._id == other._id
            and self._admission == other._admission
            and self._min_gpus == other._min_gpus
        )
