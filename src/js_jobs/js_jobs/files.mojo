# =============================================================================
# files.mojo: the files handed to a job (`JobFiles`) and the digest of one
# (`FileDigest`).
#
# The port of `FileDigest` and `JobFiles` of crates/js-jobs/src/record.rs.
#
# Differences from the Rust code:
# - `JobFiles` is a tagged struct: `kind` says whether `contents_map` (the
#   files as submitted) or `digest_map` (their SHA-256) is the one that
#   counts; the other is empty. Build one with `JobFiles.of_contents` or
#   `JobFiles.of_digests`; `JobFiles()` holds no files, as Rust's `Default`.
# - Rust's `BTreeMap` is an `OrderedMap`; `JobFiles.contents()` answers a
#   copy of the map where Rust answers a reference.
# - A digest holds its 32 bytes as a `List[UInt8]`; `FileDigest.from_bytes`
#   (crate-private in Rust, public here for the row codec and the tests)
#   aborts when the list is not 32 bytes long, where Rust's array type makes
#   that unwritable.
# - `JobFiles.digests()` (private in Rust, `BTreeMap<&str, FileDigest>`) is
#   `_digest_map_of`, a map of owned names.
# =============================================================================

from std.os import abort

from crypto import sha256

from ._ordered import OrderedMap, map_eq

comptime DIGEST_LEN: Int = 32


struct FileDigest(Comparable, Copyable, Equatable, Movable):
    """The SHA-256 of a file's contents: what an ended job keeps of each of its files."""

    var _bytes: List[UInt8]

    def __init__(out self, *, _checked: List[UInt8]):
        """A digest of the 32 bytes `_checked` (not checked: use `from_bytes`)."""
        self._bytes = _checked.copy()

    @staticmethod
    def of(contents: List[UInt8]) -> FileDigest:
        """The digest of `contents`."""
        var sum = sha256(Span(contents))
        var bytes = List[UInt8]()
        for i in range(DIGEST_LEN):
            bytes.append(sum[i])
        return FileDigest(_checked=bytes)

    @staticmethod
    def from_bytes(bytes: List[UInt8]) -> FileDigest:
        """The digest as a row stored it: 32 bytes. Aborts on any other length."""
        if len(bytes) != DIGEST_LEN:
            abort("a file digest is 32 bytes")
        return FileDigest(_checked=bytes)

    def bytes(self) -> List[UInt8]:
        """The 32 bytes of the digest."""
        return self._bytes.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._bytes == other._bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        for i in range(DIGEST_LEN):
            if self._bytes[i] != other._bytes[i]:
                return self._bytes[i] < other._bytes[i]
        return False

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)


struct JobFiles(Copyable, Equatable, Movable):
    """The files handed to a job, by name. Their contents are secret (a read
    token, an upload URL): a job keeps them while it is live, so its host can
    be sent them, and when it ends they are replaced by their digests in the
    same write that ends it, so an ended job's record holds the names and no
    contents."""

    # `kind` of a job that has not ended: `contents_map` holds the files.
    comptime CONTENTS: UInt8 = 0
    # `kind` of a job that has ended: `digest_map` holds the SHA-256 of each file.
    comptime DIGESTS: UInt8 = 1

    # Which variant: `CONTENTS` or `DIGESTS`.
    var kind: UInt8
    # CONTENTS: the contents by name, as submitted. Empty for `DIGESTS`.
    var contents_map: OrderedMap[String, List[UInt8]]
    # DIGESTS: the digest of each file's contents by name. Empty for `CONTENTS`.
    var digest_map: OrderedMap[String, FileDigest]

    def __init__(out self):
        """No files: the empty `CONTENTS`, Rust's `Default`."""
        self.kind = Self.CONTENTS
        self.contents_map = OrderedMap[String, List[UInt8]]()
        self.digest_map = OrderedMap[String, FileDigest]()

    @staticmethod
    def of_contents(var files: OrderedMap[String, List[UInt8]]) -> JobFiles:
        """The contents, as submitted: a job that has not ended."""
        var out = JobFiles()
        out.contents_map = files^
        return out^

    @staticmethod
    def of_digests(var files: OrderedMap[String, FileDigest]) -> JobFiles:
        """The SHA-256 of each file's contents: a job that has ended."""
        var out = JobFiles()
        out.kind = Self.DIGESTS
        out.digest_map = files^
        return out^

    def is_contents(self) -> Bool:
        """Whether these are the contents as submitted."""
        return self.kind == Self.CONTENTS

    def is_digests(self) -> Bool:
        """Whether these are digests: the job has ended."""
        return self.kind == Self.DIGESTS

    def names(self) -> List[String]:
        """The files' names, in order."""
        if self.is_contents():
            return self.contents_map.keys()
        return self.digest_map.keys()

    def contents(self) -> Optional[OrderedMap[String, List[UInt8]]]:
        """The contents by name; nothing once they were replaced by their digests."""
        if self.is_contents():
            return Optional[OrderedMap[String, List[UInt8]]](self.contents_map.copy())
        return Optional[OrderedMap[String, List[UInt8]]]()

    def digested(self) -> JobFiles:
        """These files with each content replaced by its digest; files already
        digested are returned as they are. For the store, which digests a job's
        files when it ends."""
        if self.is_digests():
            return self.copy()
        return JobFiles.of_digests(_digest_map_of(self))

    def same_as(self, other: JobFiles) -> Bool:
        """Whether these are the same files as `other`: the same names, and for
        each the same contents, compared byte for byte when both sides hold
        contents and by digest when either holds digests."""
        if self.is_contents() and other.is_contents():
            return map_eq(self.contents_map, other.contents_map)
        return map_eq(_digest_map_of(self), _digest_map_of(other))

    def __eq__(self, other: Self) -> Bool:
        """Strict equality: the same variant and the same entries (a contents
        value is never equal to a digests value; `same_as` is the lenient one)."""
        if self.kind != other.kind:
            return False
        if self.is_contents():
            return map_eq(self.contents_map, other.contents_map)
        return map_eq(self.digest_map, other.digest_map)


def _digest_map_of(files: JobFiles) -> OrderedMap[String, FileDigest]:
    """The digest of each file by name, computed from the contents or as stored."""
    if files.is_digests():
        return files.digest_map.copy()
    var out = OrderedMap[String, FileDigest]()
    for i in range(len(files.contents_map)):
        _ = out.insert(
            files.contents_map.key_at(i),
            FileDigest.of(files.contents_map.value_at(i)),
        )
    return out^
