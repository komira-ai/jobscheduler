# =============================================================================
# source.mojo: where layer blobs come from: a narrow, blocking trait.
#
# The port of crates/js-treestore/src/source.rs. The shape is that of `js-oci`'s
# `BundleSource::fetch_blob`: a blob named by digest and size goes into a sink
# the caller supplies, and the source finishes the sink only when it sent
# exactly the declared bytes. The tree store does not trust that: its sink
# hashes what it receives and the tree store checks size and digest before any
# byte is parsed.
#
# Differences from the Rust code:
#   - `BlobSink.write` takes a `List[UInt8]` (a Mojo trait method cannot take a
#     span of an unnamed origin) and raises `SinkError`, which is the
#     `io::Error` of Rust's `io::Result<()>`.
#   - `LayerSource.fetch` takes the sink as a type parameter, not as a trait
#     object.
#   - `LabelError.what` is a `String` here, not a `&'static str`; `Digest` and
#     `LabelError` write as the Rust `Display` does (`invalid digest: "md5:00"`).
# =============================================================================

from ._text import debug_quoted


struct LabelError(Copyable, Equatable, Movable, Writable):
    """A text that is not a digest, or a run id. It writes `invalid <what>:
    <text, quoted>`."""

    var what: String
    """What was being parsed: `digest` or `run id`."""
    var text: String
    """The text, as given."""

    def __init__(out self, what: String, text: String):
        self.what = what
        self.text = text

    def __eq__(self, other: Self) -> Bool:
        return self.what == other.what and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("invalid ", self.what, ": ", debug_quoted(self.text))


struct Digest(Comparable, Copyable, Equatable, Movable, Writable):
    """A SHA-256 digest: `sha256:` and 64 lowercase hex digits."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def parse(text: String) raises LabelError -> Self:
        """Parses `sha256:<64 lowercase hex>`; raises the `LabelError` of any
        other form."""
        var bytes = text.as_bytes()
        var prefix = "sha256:".as_bytes()
        var ok = len(bytes) == len(prefix) + 64
        if ok:
            for i in range(len(prefix)):
                if bytes[i] != prefix[i]:
                    ok = False
                    break
        if ok:
            for i in range(len(prefix), len(bytes)):
                var b = bytes[i]
                var digit = b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
                var lower = b >= UInt8(ord("a")) and b <= UInt8(ord("f"))
                if not (digit or lower):
                    ok = False
                    break
        if not ok:
            raise LabelError("digest", text)
        return Self(_checked=text)

    def as_str(self) -> String:
        """The digest as text, with its prefix."""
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


struct BlobRef(Copyable, Equatable, Movable):
    """A blob to fetch: its digest and exact size, which is also the cap on
    what is accepted."""

    var digest: Digest
    """The blob's digest."""
    var size: UInt64
    """Its size in bytes."""

    def __init__(out self, var digest: Digest, size: UInt64):
        self.digest = digest^
        self.size = size

    def __eq__(self, other: Self) -> Bool:
        return self.digest == other.digest and self.size == other.size

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct SinkError(Copyable, Equatable, Movable, Writable):
    """The sink refused: the blob is over its cap, or a write failed. The
    source stops."""

    var message: String
    """Why."""

    def __init__(out self, var message: String):
        self.message = message^

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


trait BlobSink(Deinitable):
    """Where fetched bytes go."""

    def write(mut self, data: List[UInt8]) raises SinkError:
        """Takes the next bytes. Raises when the sink refuses (the blob is
        over its cap, or a write failed); the source stops."""
        ...


struct FetchError(Copyable, Equatable, Movable, Writable):
    """A fetch failed. It writes its message."""

    var message: String
    """Why."""

    def __init__(out self, var message: String):
        self.message = message^

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


trait LayerSource(Deinitable, Movable):
    """A place layer blobs can be fetched from."""

    def fetch[K: BlobSink](mut self, blob: BlobRef, mut sink: K) raises FetchError:
        """Sends the blob's bytes to `sink` in order. It need not verify them;
        the tree store does. Raises when the source cannot be reached or
        refuses, or the sink fails."""
        ...
