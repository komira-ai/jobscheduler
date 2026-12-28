# =============================================================================
# digest.mojo: the one digest algorithm artifacts are pinned by, and the tags
# a publish names them by.
#
# The port of crates/js-oci/src/digest.rs and the `Tag` of
# crates/js-oci/src/push.rs.
# =============================================================================

from crypto import Sha256, hex_lower_array_32, sha256

from .error import OciError, digest_error, tag_error

comptime _PREFIX: String = "sha256:"
comptime _HEX_LEN: Int = 64
comptime MAX_TAG: Int = 128
"""The longest tag the distribution spec allows."""


struct Digest(Copyable, Equatable, Movable, Writable):
    """`sha256:` and 64 lowercase hex digits, so a value is safe as a path
    component and a URL part."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked.copy()

    @staticmethod
    def parse(text: String) raises OciError -> Digest:
        """The digest `text` spells.

        Raises:
            `OciError` of kind `DIGEST` when `text` is not `sha256:` and 64
            lowercase hex digits.
        """
        var bytes = text.as_bytes()
        var prefix = _PREFIX.as_bytes()
        var ok = len(bytes) == len(prefix) + _HEX_LEN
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
            raise digest_error(text)
        return Digest(_checked=text)

    @staticmethod
    def of(bytes: List[UInt8]) -> Digest:
        """The digest of `bytes`."""
        return Digest(_checked=_PREFIX + hex_lower_array_32(sha256(Span(bytes))))

    @staticmethod
    def of_hash(mut hasher: Sha256) -> Digest:
        """The digest a streaming SHA-256 state `hasher` finished at."""
        var out = Array[UInt8, 32](fill=UInt8(0))
        hasher.finalize_into(out)
        return Digest(_checked=_PREFIX + hex_lower_array_32(out))

    def hex(self) -> String:
        """The 64 hex digits, which name the blob in an image-layout directory."""
        return String(self._v[byte = _PREFIX.byte_length() : self._v.byte_length()])

    def as_str(self) -> String:
        """The digest as `sha256:<hex>`."""
        return self._v.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._v)


struct Tag(Copyable, Equatable, Movable, Writable):
    """A tag of a repository: `[A-Za-z0-9_][A-Za-z0-9._-]*`, at most 128
    characters, as the distribution spec allows."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked.copy()

    @staticmethod
    def parse(text: String) raises OciError -> Tag:
        """`text` as a tag.

        Raises:
            `OciError` of kind `TAG` when it is empty, longer than 128
            characters, starts with `.` or `-`, or holds anything but ASCII
            letters, digits, `_`, `.` and `-`.
        """
        var bytes = text.as_bytes()
        var ok = len(bytes) > 0 and len(bytes) <= MAX_TAG
        if ok:
            for i in range(len(bytes)):
                var b = bytes[i]
                var alnum = (
                    (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
                    or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
                    or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
                    or b == UInt8(ord("_"))
                )
                var inner = b == UInt8(ord(".")) or b == UInt8(ord("-"))
                if not (alnum or (inner and i > 0)):
                    ok = False
                    break
        if not ok:
            raise tag_error(text)
        return Tag(_checked=text)

    def as_str(self) -> String:
        """The tag's text."""
        return self._v.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._v)
