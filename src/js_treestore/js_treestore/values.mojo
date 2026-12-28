# =============================================================================
# values.mojo: the values the tree store speaks: the run id, the config, the
# tree wanted, the tree ready, the pin handle, the counters, and the store's own
# table entry and sink.
#
# The port of the types of crates/js-treestore/src/store.rs. `Config` has no
# `clock`, `free_space` or `crash`: the store owns those as values of its type
# parameters (`TreeStore`, `seams.mojo`). `TreeStats` has no `in_flight` and no
# `waiting`: with one caller nothing is in flight and nobody waits.
# =============================================================================

from crypto import Sha256, hex_lower
from js_bundle import DiffId, LayerEncoding, Limits
from libc.owned_fd import OwnedFd

from ._disk import write_fd
from .record import Record
from .source import BlobRef, BlobSink, LabelError, SinkError


comptime EXTRACTOR_VERSION: UInt32 = 1
"""The version of the extractor's rules. Tightening a rule bumps it, and trees
made under an older version are extracted again."""


struct RunId(Comparable, Copyable, Equatable, Movable, Writable):
    """A run that pins trees: `[a-z0-9][a-z0-9._-]{0,127}`, so it is a file
    name."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def new(text: String) raises LabelError -> RunId:
        """Validates a run id. Raises the `LabelError` of a text that is empty,
        over 128 bytes, starts with `.`, `_` or `-`, or has another character."""
        var bytes = text.as_bytes()
        var ok = len(bytes) > 0 and len(bytes) <= 128
        if ok:
            var first = bytes[0]
            var alnum = (first >= UInt8(ord("0")) and first <= UInt8(ord("9"))) or (
                first >= UInt8(ord("a")) and first <= UInt8(ord("z"))
            )
            ok = alnum
        if ok:
            for b in bytes:
                var good = (
                    (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
                    or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
                    or b == UInt8(ord("."))
                    or b == UInt8(ord("_"))
                    or b == UInt8(ord("-"))
                )
                if not good:
                    ok = False
                    break
        if not ok:
            raise LabelError("run id", text)
        return RunId(_checked=text)

    def as_str(self) -> String:
        """The id as text."""
        return self._v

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
        writer.write(self._v)


struct Config(Copyable, Movable):
    """How a tree store behaves. The default has no budget, no low-water mark,
    no minimum age and the current extractor version."""

    var budget_bytes: UInt64
    """The most bytes trees may take together."""
    var low_water_free_bytes: UInt64
    """Eviction also runs while the volume's free bytes are under this."""
    var min_age_ms: UInt64
    """A tree used within this many milliseconds is not evicted, so one
    submitter cannot force the eviction of another's warm trees."""
    var extractor_version: UInt32
    """The extractor version trees must have."""
    var keep: List[DiffId]
    """Trees that are never evicted."""

    def __init__(
        out self,
        budget_bytes: UInt64 = UInt64.MAX,
        low_water_free_bytes: UInt64 = 0,
        min_age_ms: UInt64 = 0,
        extractor_version: UInt32 = EXTRACTOR_VERSION,
        keep: List[DiffId] = List[DiffId](),
    ):
        self.budget_bytes = budget_bytes
        self.low_water_free_bytes = low_water_free_bytes
        self.min_age_ms = min_age_ms
        self.extractor_version = extractor_version
        self.keep = keep.copy()


struct TreeWanted(Copyable, Movable):
    """A tree to have: its diff id, the blob it comes from and how to read
    it."""

    var diff_id: DiffId
    """The digest of the uncompressed layer, which names the tree."""
    var blob: BlobRef
    """The layer blob."""
    var encoding: LayerEncoding
    """How the blob is stored."""
    var limits: Limits
    """The ceilings the layer is extracted under."""
    var expected_bytes: Optional[UInt64]
    """The bytes the tree is expected to take (the layer's declared file
    bytes), when the caller knows them. A tree that cannot fit the budget is
    refused before the fetch."""

    def __init__(
        out self,
        var diff_id: DiffId,
        var blob: BlobRef,
        encoding: LayerEncoding,
        limits: Limits,
        expected_bytes: Optional[UInt64] = None,
    ):
        self.diff_id = diff_id^
        self.blob = blob^
        self.encoding = encoding
        self.limits = limits
        self.expected_bytes = expected_bytes


struct Ready(Copyable, Equatable, Movable):
    """A tree that is present."""

    var diff_id: DiffId
    """The tree's diff id."""
    var path: String
    """Its directory."""

    def __init__(out self, var diff_id: DiffId, var path: String):
        self.diff_id = diff_id^
        self.path = path^

    def __eq__(self, other: Self) -> Bool:
        return self.diff_id == other.diff_id and self.path == other.path

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct TreeHandle(Copyable, Equatable, Movable):
    """A run's pin on a tree. Only `TreeStore.pin` and `ensure_pinned` make
    one; `TreeStore.unpin` ends it."""

    var _diff_id: DiffId
    var _run: RunId
    var _path: String

    def __init__(out self, *, var diff_id: DiffId, var run: RunId, var path: String):
        self._diff_id = diff_id^
        self._run = run^
        self._path = path^

    def path(self) -> String:
        """The tree's directory."""
        return self._path

    def diff_id(self) -> DiffId:
        """The tree's diff id."""
        return self._diff_id.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self._diff_id == other._diff_id
            and self._run == other._run
            and self._path == other._path
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct TreeStats(Copyable, Equatable, Movable):
    """Counters, for observation."""

    var trees: Int
    """Trees present."""
    var used: UInt64
    """Bytes they take."""
    var pinned: Int
    """Trees with at least one pin."""

    def __eq__(self, other: Self) -> Bool:
        return self.trees == other.trees and self.used == other.used and self.pinned == other.pinned

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct _Entry(Copyable, Movable):
    """A tree of the table."""

    var diff_id: DiffId
    var bytes: UInt64
    var version: UInt32
    var pins: List[String]
    # Recency: higher is more recent.
    var seq: UInt64
    var last_use_ms: UInt64

    def __init__(
        out self,
        var diff_id: DiffId,
        bytes: UInt64,
        version: UInt32,
        var pins: List[String],
        seq: UInt64,
        last_use_ms: UInt64,
    ):
        self.diff_id = diff_id^
        self.bytes = bytes
        self.version = version
        self.pins = pins^
        self.seq = seq
        self.last_use_ms = last_use_ms


struct _Found(Copyable, Movable):
    """A tree found at start: when its record was made, its id, record and
    live pins."""

    var made_ns: Int
    var diff_id: DiffId
    var record: Record
    var pins: List[String]

    def __init__(
        out self, made_ns: Int, var diff_id: DiffId, var record: Record, var pins: List[String]
    ):
        self.made_ns = made_ns
        self.diff_id = diff_id^
        self.record = record^
        self.pins = pins^


struct _PartSink(BlobSink, Movable):
    """The file the blob is written to, hashed as it arrives."""

    var fd: OwnedFd
    var hasher: Sha256
    var got: UInt64
    var cap: UInt64

    def __init__(out self, var fd: OwnedFd, cap: UInt64):
        self.fd = fd^
        self.hasher = Sha256()
        self.got = 0
        self.cap = cap

    def write(mut self, data: List[UInt8]) raises SinkError:
        self.got += UInt64(len(data))
        if self.got > self.cap:
            raise SinkError("blob over its size cap")
        self.hasher.update(Span(data))
        var failed = String()
        var broke = False
        try:
            write_fd(self.fd.raw(), Span(data), "write blob")
        except e:
            failed = String(e)
            broke = True
        if broke:
            raise SinkError(failed^)

    def digest_text(mut self) -> String:
        """`sha256:<hex>` of what was written."""
        var sum = List[UInt8](length=32, fill=UInt8(0))
        self.hasher.finalize_into(Span(sum))
        return String("sha256:") + hex_lower(Span(sum))
