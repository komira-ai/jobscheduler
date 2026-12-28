# =============================================================================
# resources.mojo: `Dim`, `Dims` and `Resources`: the resource vector a job asks
# for and a host offers.
#
# The port of `js_types::resources` (crates/js-types/src/resources.rs).
#
# Differences from the Rust code:
#
#   - `Dims`, Rust's `BTreeSet<Dim>`, is a struct over komira's `SortedSet`,
#     built as `TextMap` is built on `SortedMap`: a plain value, copied as the
#     Rust set is cloned, holding as many members as it is given, read in
#     ascending order through a range this module opens on positions it reads
#     itself. The calls into `SortedSet` raise only for a negative capacity, a
#     full set, a change while a range is open or a read past a range's end;
#     this module makes none of them, so each failure branch is unreachable
#     and ends the process (`abort`), never a silent different answer.
#   - `Resources.from_named` takes a `List` of `(name, count)` pairs where Rust
#     takes any iterator of them.
#   - `Dim.name` returns a `String`.
# =============================================================================

from std.os import abort

from containers.sorted_map import SortedRange
from containers.sorted_set import SortedSet

from ._debug import debug_quoted
from .memory import MemoryPercent

comptime _UNKNOWN_DIMENSION: UInt8 = 0
comptime _GPU_CLASS_MISMATCH: UInt8 = 1


struct TypeError(Copyable, Equatable, Movable, Writable):
    """A resource vector was malformed.

    `UnknownDimension`: a dimension name is not one of the known dimensions;
    `value` is the name. It writes `unknown resource dimension <name quoted>`.
    `GpuClassMismatch`: GPUs were counted without a GPU class, or a GPU class
    named for zero GPUs (`value` is empty). It writes `a GPU class must be
    named exactly when gpus is above zero`.
    """

    var _tag: UInt8
    # The name `UnknownDimension` refuses; empty for `GpuClassMismatch`.
    var value: String

    def __init__(out self, *, _tag: UInt8, var value: String):
        self._tag = _tag
        self.value = value^

    @staticmethod
    def UnknownDimension(name: String) -> Self:
        """A dimension name is not one of the known dimensions."""
        return Self(_tag=_UNKNOWN_DIMENSION, value=name)

    @staticmethod
    def GpuClassMismatch() -> Self:
        """GPUs were counted without a GPU class, or a GPU class named for
        zero GPUs."""
        return Self(_tag=_GPU_CLASS_MISMATCH, value=String())

    def is_unknown_dimension(self) -> Bool:
        """Whether this is `UnknownDimension`."""
        return self._tag == _UNKNOWN_DIMENSION

    def is_gpu_class_mismatch(self) -> Bool:
        """Whether this is `GpuClassMismatch`."""
        return self._tag == _GPU_CLASS_MISMATCH

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        if self._tag == _UNKNOWN_DIMENSION:
            writer.write("unknown resource dimension ", debug_quoted(self.value))
        else:
            writer.write(
                "a GPU class must be named exactly when gpus is above zero"
            )


struct Dim(
    Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """One named dimension of a resource vector, ordered as declared. It
    writes its name as written in configuration."""

    var _v: UInt8

    # Thousandths of a CPU core.
    comptime CpuMillis = Dim(_v=0)
    # Bytes of memory.
    comptime MemoryBytes = Dim(_v=1)
    # Whole GPU devices. Fractions are out of scope.
    comptime Gpus = Dim(_v=2)
    # Bytes of scratch disk.
    comptime DiskBytes = Dim(_v=3)

    def __init__(out self, *, _v: UInt8):
        """The dimension numbered `_v` in declaration order."""
        self._v = _v

    @staticmethod
    def from_name(name: String) raises TypeError -> Self:
        """The dimension called `name`, or an error naming it."""
        if name == "cpu_millis":
            return Self.CpuMillis
        if name == "memory_bytes":
            return Self.MemoryBytes
        if name == "gpus":
            return Self.Gpus
        if name == "disk_bytes":
            return Self.DiskBytes
        raise TypeError.UnknownDimension(name)

    def name(self) -> String:
        """The dimension's name as written in configuration."""
        if self._v == 0:
            return String("cpu_millis")
        if self._v == 1:
            return String("memory_bytes")
        if self._v == 2:
            return String("gpus")
        return String("disk_bytes")

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


struct Dims(Copyable, Equatable, Movable, Sized):
    """A set of dimensions, as the gate set of a `Book` admission. Read in
    ascending order of `Dim`; a copy is a new set with the same members."""

    var _set: SortedSet[Dim]

    def __init__(out self):
        """An empty set."""
        self._set = _new_set(0)

    def __init__(out self, *, copy: Self):
        self._set = _new_set(copy._set.capacity())
        var dims = copy.to_list()
        for i in range(len(dims)):
            _ = _insert(self._set, dims[i])

    def __len__(self) -> Int:
        """The number of members."""
        return len(self._set)

    def is_empty(self) -> Bool:
        """Whether the set has no member."""
        return len(self._set) == 0

    def contains(self, dim: Dim) -> Bool:
        """Whether the set holds `dim`."""
        return self._set.contains(dim)

    def insert(mut self, dim: Dim) -> Bool:
        """Add `dim`; True when it was not in the set."""
        if self._set.contains(dim):
            return False
        if len(self._set) == self._set.capacity():
            self._grow()
        return _insert(self._set, dim)

    def to_list(self) -> List[Dim]:
        """Every member, in ascending order."""
        var out = List[Dim](capacity=len(self._set))
        var cursor = SortedRange(0, len(self._set))
        while self._set.next(cursor):
            out.append(_key(self._set, cursor))
        _ = cursor^
        return out^

    def __eq__(self, other: Self) -> Bool:
        """Whether both sets hold the same members."""
        if len(self._set) != len(other._set):
            return False
        var dims = self.to_list()
        for i in range(len(dims)):
            if not other._set.contains(dims[i]):
                return False
        return True

    def _grow(mut self):
        """Move the members into a set of twice the capacity (at least 4)."""
        var dims = self.to_list()
        var grown = _new_set(max(4, 2 * self._set.capacity()))
        for i in range(len(dims)):
            _ = _insert(grown, dims[i])
        self._set = grown^


def _new_set(capacity: Int) -> SortedSet[Dim]:
    """An empty `SortedSet` of `capacity` (never negative here)."""
    try:
        return SortedSet[Dim](capacity)
    except e:
        abort(String("Dims: ") + String(e))  # cov: unreachable every capacity this module asks for is 0 or more, and SortedSet refuses only a negative one


def _insert(mut members: SortedSet[Dim], dim: Dim) -> Bool:
    """`insert` on `members`, a set with room for `dim` and no range open."""
    try:
        return members.insert(dim)
    except e:
        abort(String("Dims: ") + String(e))  # cov: unreachable every caller makes room first and no range outlives a call


def _key(members: SortedSet[Dim], cursor: SortedRange) -> Dim:
    """The member at `cursor`, which `next` has just moved to one."""
    try:
        return members.key(cursor)
    except e:
        abort(String("Dims: ") + String(e))  # cov: unreachable read only after `next` returned True


# The fewest open files a job may ask for (`Resources.open_files`): launchd's
# default soft limit, the most a macOS program can count on without raising its
# own.
comptime MIN_OPEN_FILES: UInt64 = 256

# The most open files a job may ask for (`Resources.open_files`): a bound on
# the number alone; a host books a job no more than the open-file budget it
# reports.
comptime MAX_OPEN_FILES: UInt64 = UInt64(1) << 30


struct Resources(Copyable, Equatable, Movable):
    """A resource vector: named non-negative integers plus, when `gpus` is
    above zero, the class of those GPUs (for example `nvidia-a100`).

    The GPU class is set exactly when `gpus > 0`, so a vector never counts
    GPUs of no kind. Dimensions are closed: `Resources.from_named` refuses any
    name it does not know, and new dimensions arrive as new values of `Dim`.

    A job's vector may also ask for open files (`Resources.open_files`). That
    is not a `Dim`: no pool or host shape names it (a host that books open
    files reports its budget as capabilities), so `Resources.fits_in` does not
    compare it.
    """

    var _cpu_millis: UInt64
    var _memory_bytes: UInt64
    var _gpus: UInt64
    var _gpu_class: Optional[String]
    var _disk_bytes: UInt64
    var _open_files: UInt64

    def __init__(
        out self,
        *,
        _cpu_millis: UInt64,
        _memory_bytes: UInt64,
        _gpus: UInt64,
        var _gpu_class: Optional[String],
        _disk_bytes: UInt64,
        _open_files: UInt64,
    ):
        """A vector of fields already known to agree on the GPU class."""
        self._cpu_millis = _cpu_millis
        self._memory_bytes = _memory_bytes
        self._gpus = _gpus
        self._gpu_class = _gpu_class^
        self._disk_bytes = _disk_bytes
        self._open_files = _open_files

    @staticmethod
    def default() -> Self:
        """The vector of zero in every dimension, with no GPU class."""
        return Self(
            _cpu_millis=0,
            _memory_bytes=0,
            _gpus=0,
            _gpu_class=None,
            _disk_bytes=0,
            _open_files=0,
        )

    @staticmethod
    def new(
        cpu_millis: UInt64,
        memory_bytes: UInt64,
        gpus: UInt64,
        gpu_class: Optional[String],
    ) raises TypeError -> Self:
        """A vector with the given counts, refusing a GPU class that does not
        match `gpus` (`GpuClassMismatch`)."""
        if (gpus > 0) != Bool(gpu_class):
            raise TypeError.GpuClassMismatch()
        return Self(
            _cpu_millis=cpu_millis,
            _memory_bytes=memory_bytes,
            _gpus=gpus,
            _gpu_class=gpu_class.copy(),
            _disk_bytes=0,
            _open_files=0,
        )

    def with_disk_bytes(var self, disk_bytes: UInt64) -> Self:
        """This vector with `disk_bytes` of scratch disk."""
        self._disk_bytes = disk_bytes
        return self^

    def with_open_files(var self, open_files: UInt64) -> Self:
        """This vector asking for `open_files` open files, which the
        processes of the job may hold together; zero asks for none, and the
        host books the job its default."""
        self._open_files = open_files
        return self^

    def with_cpu_millis(var self, cpu_millis: UInt64) -> Self:
        """This vector with `cpu_millis` of CPU in place of its own, every
        other dimension and the GPU class as they were."""
        self._cpu_millis = cpu_millis
        return self^

    def with_memory_bytes(var self, memory_bytes: UInt64) -> Self:
        """This vector with `memory_bytes` of memory in place of its own,
        every other dimension and the GPU class as they were."""
        self._memory_bytes = memory_bytes
        return self^

    @staticmethod
    def from_named(
        dims: List[Tuple[String, UInt64]], gpu_class: Optional[String]
    ) raises TypeError -> Self:
        """A vector from `(dimension name, count)` pairs; a dimension left out
        is zero. An unknown name is refused by name (`UnknownDimension`)."""
        var counts: List[UInt64] = [UInt64(0), UInt64(0), UInt64(0), UInt64(0)]
        for pair in dims:
            counts[Int(Dim.from_name(pair[0])._v)] = pair[1]
        var resources = Self.new(counts[0], counts[1], counts[2], gpu_class)
        return resources^.with_disk_bytes(counts[3])

    def cpu_millis(self) -> UInt64:
        """Thousandths of a CPU core."""
        return self._cpu_millis

    def memory_bytes(self) -> UInt64:
        """Bytes of memory."""
        return self._memory_bytes

    def gpus(self) -> UInt64:
        """Whole GPU devices."""
        return self._gpus

    def disk_bytes(self) -> UInt64:
        """Bytes of scratch disk; zero when the vector books none."""
        return self._disk_bytes

    def open_files(self) -> UInt64:
        """The open files the job asks for; zero when it asks for none."""
        return self._open_files

    def gpu_class(self) -> Optional[String]:
        """The class of the GPUs, set exactly when `gpus` is above zero."""
        return self._gpu_class.copy()

    def with_memory_percent(self, percent: MemoryPercent) -> Resources:
        """The same vector with its memory cut to `percent` of itself, rounded
        down."""
        var cut = self.copy()
        cut._memory_bytes = percent.of(self._memory_bytes)
        return cut^

    def capped_by(self, other: Resources) -> Resources:
        """This vector with each count cut to at most `other`'s: on CPU,
        memory, GPUs, disk and open files, the smaller of the two. The GPU
        class is this vector's while GPUs remain, and none once they are cut
        to zero (a class is named exactly when GPUs are counted). Admission
        compares a host with its pool's shape capped by what the host reports,
        so only the kinds (the GPU class) can differ."""
        var gpus = min(self._gpus, other._gpus)
        var gpu_class = Optional[String]()
        if gpus > 0:
            gpu_class = self._gpu_class.copy()
        return Resources(
            _cpu_millis=min(self._cpu_millis, other._cpu_millis),
            _memory_bytes=min(self._memory_bytes, other._memory_bytes),
            _gpus=gpus,
            _gpu_class=gpu_class^,
            _disk_bytes=min(self._disk_bytes, other._disk_bytes),
            _open_files=min(self._open_files, other._open_files),
        )

    def without_gpus(self) -> Resources:
        """This vector with no GPUs and no GPU class, every other dimension as
        it was."""
        var bare = self.copy()
        bare._gpus = 0
        bare._gpu_class = None
        return bare^

    def fits_in(self, offered: Resources) -> Bool:
        """Whether `offered` has at least this much of every dimension, and
        the same GPU class when this vector counts GPUs. Open files are not
        compared: a host's open-file budget is not part of its shape."""
        var class_matches = True
        if self._gpu_class:
            class_matches = _same_class(self._gpu_class, offered._gpu_class)
        return (
            self._cpu_millis <= offered._cpu_millis
            and self._memory_bytes <= offered._memory_bytes
            and self._gpus <= offered._gpus
            and self._disk_bytes <= offered._disk_bytes
            and class_matches
        )

    def checked_add(self, other: Resources) -> Optional[Resources]:
        """The sum of two vectors, or None when a count overflows or the two
        name different GPU classes."""
        var gpu_class = Optional[String]()
        if Bool(self._gpu_class) and Bool(other._gpu_class):
            if self._gpu_class.value() != other._gpu_class.value():
                return None
            gpu_class = self._gpu_class.copy()
        elif self._gpu_class:
            gpu_class = self._gpu_class.copy()
        else:
            gpu_class = other._gpu_class.copy()
        var cpu_millis = _add(self._cpu_millis, other._cpu_millis)
        if not cpu_millis:
            return None
        var memory_bytes = _add(self._memory_bytes, other._memory_bytes)
        if not memory_bytes:
            return None
        var gpus = _add(self._gpus, other._gpus)
        if not gpus:
            return None
        var disk_bytes = _add(self._disk_bytes, other._disk_bytes)
        if not disk_bytes:
            return None
        var open_files = _add(self._open_files, other._open_files)
        if not open_files:
            return None
        return Optional[Resources](
            Resources(
                _cpu_millis=cpu_millis.value(),
                _memory_bytes=memory_bytes.value(),
                _gpus=gpus.value(),
                _gpu_class=gpu_class^,
                _disk_bytes=disk_bytes.value(),
                _open_files=open_files.value(),
            )
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self._cpu_millis == other._cpu_millis
            and self._memory_bytes == other._memory_bytes
            and self._gpus == other._gpus
            and _same_class(self._gpu_class, other._gpu_class)
            and self._disk_bytes == other._disk_bytes
            and self._open_files == other._open_files
        )


def _same_class(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether two GPU classes are both absent or both the same text."""
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not a and not b


def _add(a: UInt64, b: UInt64) -> Optional[UInt64]:
    """`a + b`, or None when it does not fit 64 bits."""
    var sum = a + b
    if sum < a:
        return None
    return Optional[UInt64](sum)
