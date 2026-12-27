# =============================================================================
# error.mojo: the tree store's errors and its step names.
#
# The port of crates/js-treestore/src/error.rs.
#
# Differences from the Rust code: `Error` is `StoreError`, one struct. Its
# `head` is a `Failure` (every variant of Rust's `Error` but `Cleanup`, as a
# kind and the fields that kind uses), and `then` is empty except for a
# `Cleanup`, where `head` is what failed first and `then` holds, in order, what
# failed in putting it right (a `Cleanup` whose cleanup is itself a `Cleanup`
# is one flat chain, which writes the same text as the nested one). `Step`
# writes its variant's name, as Rust's `Debug` does.
# =============================================================================

from ._text import debug_quoted
from .source import LabelError


struct Step(Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The steps of making a tree, in order. A crash hook is asked after
    each."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime FETCHED = Step(_v=0)
    """The blob is fetched and verified in `tmp/`."""
    comptime STAGED = Step(_v=1)
    """The stage directory exists."""
    comptime UNPACKED = Step(_v=2)
    """The layer is extracted into the stage."""
    comptime SEALED = Step(_v=3)
    """The stage is sealed."""
    comptime RENAMED = Step(_v=4)
    """The stage is renamed to the tree's place."""
    comptime RECORDED = Step(_v=5)
    """The record is written; the tree is present from here on."""

    def name(self) -> StaticString:
        """The step's name: `Fetched`, `Staged`, `Unpacked`, `Sealed`,
        `Renamed` or `Recorded`."""
        if self._v == 0:
            return "Fetched"
        elif self._v == 1:
            return "Staged"
        elif self._v == 2:
            return "Unpacked"
        elif self._v == 3:
            return "Sealed"
        elif self._v == 4:
            return "Renamed"
        return "Recorded"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


struct ErrorKind(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which variant of Rust's `Error` a failure is. `CLEANUP` is the kind of
    a `StoreError` that has a `then`; no `Failure` has it."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime FETCH = ErrorKind(_v=0)
    """The source failed."""
    comptime BLOB = ErrorKind(_v=1)
    """The fetched bytes are not the blob that was asked for."""
    comptime LABEL = ErrorKind(_v=2)
    """A name is not a valid label."""
    comptime UNPACK = ErrorKind(_v=3)
    """The layer was refused or could not be extracted."""
    comptime SEAL = ErrorKind(_v=4)
    """Sealing failed."""
    comptime IO = ErrorKind(_v=5)
    """A file-system call failed."""
    comptime ABSENT = ErrorKind(_v=6)
    """The tree is not present (or was made by an older extractor)."""
    comptime BUSY = ErrorKind(_v=7)
    """The tree is pinned and cannot be replaced."""
    comptime ALREADY_PINNED = ErrorKind(_v=8)
    """The run already pins the tree."""
    comptime NO_SPACE = ErrorKind(_v=9)
    """The budget or the free-space low-water cannot be met."""
    comptime LOCKED = ErrorKind(_v=10)
    """Another store holds the directory."""
    comptime CONFLICT = ErrorKind(_v=11)
    """A tree is in place that this store does not hold as current."""
    comptime CLEANUP = ErrorKind(_v=12)
    """An operation failed, and putting things right afterwards failed too."""
    comptime CRASHED = ErrorKind(_v=13)
    """The crash hook stopped the operation after a step."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        var names: List[StaticString] = [
            "Fetch", "Blob", "Label", "Unpack", "Seal", "Io", "Absent", "Busy",
            "AlreadyPinned", "NoSpace", "Locked", "Conflict", "Cleanup", "Crashed",
        ]
        writer.write(names[Int(self._v)])


struct Failure(Copyable, Movable, Writable):
    """One failure: a `kind` and the fields that kind uses (the others are
    empty or 0). It writes the text of the Rust variant's `Display`."""

    var kind: ErrorKind
    var what: String
    """`IO`: what was being done. `LABEL`: what was being parsed."""
    var text: String
    """`FETCH`, `UNPACK`, `SEAL`: the message of the failure; `IO`: the
    system's words; `LABEL`: the text given; `ABSENT`, `CONFLICT`: the tree's
    diff id; `LOCKED`: the directory."""
    var digest: String
    """`BLOB`: the digest asked for."""
    var got: String
    """`BLOB`: the digest of what arrived."""
    var got_size: UInt64
    """`BLOB`: the size of what arrived."""
    var needed: UInt64
    """`NO_SPACE`: the bytes of the tree being added."""
    var used: UInt64
    """`NO_SPACE`: the bytes trees use now."""
    var budget: UInt64
    """`NO_SPACE`: the budget."""
    var step: Step
    """`CRASHED`: the step the operation stopped after."""

    def __init__(
        out self,
        kind: ErrorKind,
        what: String = "",
        text: String = "",
        digest: String = "",
        got: String = "",
        got_size: UInt64 = 0,
        needed: UInt64 = 0,
        used: UInt64 = 0,
        budget: UInt64 = 0,
        step: Step = Step.FETCHED,
    ):
        self.kind = kind
        self.what = what
        self.text = text
        self.digest = digest
        self.got = got
        self.got_size = got_size
        self.needed = needed
        self.used = used
        self.budget = budget
        self.step = step

    def write_to(self, mut writer: Some[Writer]):
        var k = self.kind
        if k == ErrorKind.FETCH:
            writer.write("fetch: ", self.text)
        elif k == ErrorKind.BLOB:
            writer.write(
                "blob ", self.digest, " arrived as ", self.got_size,
                " bytes hashing to ", self.got,
            )
        elif k == ErrorKind.LABEL:
            writer.write("invalid ", self.what, ": ", debug_quoted(self.text))
        elif k == ErrorKind.UNPACK:
            writer.write("layer: ", self.text)
        elif k == ErrorKind.SEAL:
            writer.write("seal: ", self.text)
        elif k == ErrorKind.IO:
            writer.write(self.what, ": ", self.text)
        elif k == ErrorKind.ABSENT:
            writer.write("tree ", self.text, " is not present")
        elif k == ErrorKind.BUSY:
            writer.write("tree is pinned")
        elif k == ErrorKind.ALREADY_PINNED:
            writer.write("run already pins the tree")
        elif k == ErrorKind.NO_SPACE:
            writer.write(
                "no space: ", self.needed, " bytes needed, ", self.used,
                " used of ", self.budget,
            )
        elif k == ErrorKind.LOCKED:
            writer.write("the directory ", self.text, " is held by another tree store")
        elif k == ErrorKind.CONFLICT:
            writer.write("tree ", self.text, " is in place but is not one this store holds")
        else:
            writer.write("stopped after ", self.step)


struct StoreError(Copyable, Movable, Writable):
    """Why an operation failed: a `head` and, for a `Cleanup`, what failed in
    putting it right (`then`). It writes `<head>; then: <next>` for each."""

    var head: Failure
    """What failed (first)."""
    var then: List[Failure]
    """What failed in putting it right; empty unless this is a `Cleanup`."""

    def __init__(out self, var head: Failure):
        self.head = head^
        self.then = List[Failure]()

    def __init__(out self, var head: Failure, var then: List[Failure]):
        self.head = head^
        self.then = then^

    def kind(self) -> ErrorKind:
        """`ErrorKind.CLEANUP` for a `Cleanup`, the head's kind otherwise."""
        if len(self.then) > 0:
            return ErrorKind.CLEANUP
        return self.head.kind

    def is_cleanup(self) -> Bool:
        """Whether this is a `Cleanup`."""
        return len(self.then) > 0

    @staticmethod
    def fetch(var message: String) -> StoreError:
        """The source failed."""
        return StoreError(Failure(ErrorKind.FETCH, text=message^))

    @staticmethod
    def blob(var digest: String, var got: String, got_size: UInt64) -> StoreError:
        """The fetched bytes are not the blob that was asked for."""
        return StoreError(
            Failure(ErrorKind.BLOB, digest=digest^, got=got^, got_size=got_size)
        )

    @staticmethod
    def label(error: LabelError) -> StoreError:
        """A name is not a valid label."""
        return StoreError(Failure(ErrorKind.LABEL, what=error.what, text=error.text))

    @staticmethod
    def unpack(var message: String) -> StoreError:
        """The layer was refused or could not be extracted."""
        return StoreError(Failure(ErrorKind.UNPACK, text=message^))

    @staticmethod
    def seal(var message: String) -> StoreError:
        """Sealing failed."""
        return StoreError(Failure(ErrorKind.SEAL, text=message^))

    @staticmethod
    def io(var what: String, var text: String) -> StoreError:
        """A file-system call failed: `what` was being done, `text` is the
        system's answer."""
        return StoreError(Failure(ErrorKind.IO, what=what^, text=text^))

    @staticmethod
    def absent(var diff_id: String) -> StoreError:
        """The tree is not present."""
        return StoreError(Failure(ErrorKind.ABSENT, text=diff_id^))

    @staticmethod
    def busy() -> StoreError:
        """The tree is pinned and cannot be replaced."""
        return StoreError(Failure(ErrorKind.BUSY))

    @staticmethod
    def already_pinned() -> StoreError:
        """The run already pins the tree."""
        return StoreError(Failure(ErrorKind.ALREADY_PINNED))

    @staticmethod
    def no_space(needed: UInt64, used: UInt64, budget: UInt64) -> StoreError:
        """The budget or the free-space low-water cannot be met."""
        return StoreError(
            Failure(ErrorKind.NO_SPACE, needed=needed, used=used, budget=budget)
        )

    @staticmethod
    def locked(var dir: String) -> StoreError:
        """Another store holds the directory."""
        return StoreError(Failure(ErrorKind.LOCKED, text=dir^))

    @staticmethod
    def conflict(var diff_id: String) -> StoreError:
        """A tree is in place that this store does not hold as current."""
        return StoreError(Failure(ErrorKind.CONFLICT, text=diff_id^))

    @staticmethod
    def crashed(step: Step) -> StoreError:
        """The crash hook stopped the operation after `step`."""
        return StoreError(Failure(ErrorKind.CRASHED, step=step))

    @staticmethod
    def cleanup(cause: StoreError, cleanup: StoreError) -> StoreError:
        """`cause` failed, and then `cleanup` failed in putting it right."""
        var rest = List[Failure]()
        for i in range(len(cause.then)):
            rest.append(cause.then[i].copy())
        rest.append(cleanup.head.copy())
        for i in range(len(cleanup.then)):
            rest.append(cleanup.then[i].copy())
        return StoreError(cause.head.copy(), rest^)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.head)
        for i in range(len(self.then)):
            writer.write("; then: ", self.then[i])
