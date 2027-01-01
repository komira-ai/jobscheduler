# =============================================================================
# digest.mojo: a name pinned by content: `name[:tag]@sha256:<hex>`, the one
# parser behind `ImageDigestRef` (module `job`) and `BundleRef`.
#
# The port of `js_types::digest` (crates/js-types/src/digest.rs).
#
# A digest names exactly one manifest, so a value of these types cannot name a
# tag that moves. A digest does not say whether the manifest it names is an
# image manifest or an index; telling them apart needs the manifest, so the
# registry client refuses an index where it fetches, not here.
#
# The Rust `impl From<DigestRefError> for BundleRefError` is the static method
# `BundleRefError.from_digest_ref_error`.
# =============================================================================

# The only digest algorithm a pinned reference may name.
comptime _DIGEST_PREFIX: StaticString = "sha256:"
# Hex digits in a sha256 digest.
comptime _DIGEST_HEX_LEN: Int = 64


@fieldwise_init
struct DigestRefError(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why text is not a reference with a digest. `ImageRefError` and
    `BundleRefError` carry the same three cases under their own names."""

    var _v: UInt8

    # There is no `@` and so no digest.
    comptime NoDigest = DigestRefError(_v=0)
    # The digest is not `sha256:` followed by 64 lower case hex digits.
    comptime BadDigest = DigestRefError(_v=1)
    # The name is empty or holds a character that is not printable ASCII
    # without spaces.
    comptime BadName = DigestRefError(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message."""
        if self == Self.NoDigest:
            writer.write("a reference needs a digest: name@sha256:<64 hex digits>")
        elif self == Self.BadDigest:
            writer.write("the digest must be sha256: followed by 64 lower case hex digits")
        else:
            writer.write("the name must be non-empty printable ASCII without spaces")


def _part(text: String, start: Int, end: Int) -> String:
    """The bytes of `text` from `start` up to `end` (both at character
    boundaries: each is next to an ASCII byte or an end)."""
    var out = List[UInt8]()
    var b = text.as_bytes()
    for i in range(start, end):
        out.append(b[i])
    return String(unsafe_from_utf8=Span(out))


def _is_hex(b: UInt8) -> Bool:
    """Whether `b` is `0-9` or `a-f`."""
    return (b >= UInt8(ord("0")) and b <= UInt8(ord("9"))) or (
        b >= UInt8(ord("a")) and b <= UInt8(ord("f"))
    )


@fieldwise_init
struct DigestRef(Copyable, Movable, Equatable, Writable):
    """A reference that pins its content: `name[:tag]@sha256:<hex>`. The full
    grammar of the name (registry, path, tag) is checked where a run is
    started, not here. Writes as `name@digest`."""

    var _name: String
    var _digest: String

    @staticmethod
    def parse(text: String) raises DigestRefError -> Self:
        """The reference `text`. Raises `DigestRefError` naming what is
        missing or malformed: no `@` is `NoDigest`; a digest after the first
        `@` that is not `sha256:` and 64 lower case hex digits is
        `BadDigest`, judged before the name; an empty name or one with a
        byte that is not printable ASCII without spaces is `BadName`."""
        var at = text.find("@").or_else(-1)
        if at < 0:
            raise DigestRefError.NoDigest
        var name = _part(text, 0, at)
        var digest = _part(text, at + 1, text.byte_length())
        var hex = String()
        if digest.startswith(_DIGEST_PREFIX):
            hex = _part(digest, _DIGEST_PREFIX.byte_length(), digest.byte_length())
        var hex_bytes = hex.as_bytes()
        var hex_ok = len(hex_bytes) == _DIGEST_HEX_LEN
        for i in range(len(hex_bytes)):
            if not _is_hex(hex_bytes[i]):
                hex_ok = False
        if not hex_ok:
            raise DigestRefError.BadDigest
        var name_bytes = name.as_bytes()
        var name_ok = len(name_bytes) > 0
        for i in range(len(name_bytes)):
            if name_bytes[i] < UInt8(0x21) or name_bytes[i] > UInt8(0x7E):
                name_ok = False
        if not name_ok:
            raise DigestRefError.BadName
        return Self(name^, digest^)

    def name(self) -> String:
        """The name, with its tag if it has one. The tag is kept and not
        interpreted."""
        return self._name.copy()

    def digest(self) -> String:
        """The digest, as `sha256:<hex>`."""
        return self._digest.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name and self._digest == other._digest

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `name@digest`."""
        writer.write(self._name, "@", self._digest)


@fieldwise_init
struct BundleRefError(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why text is not a bundle reference with a digest."""

    var _v: UInt8

    # There is no `@` and so no digest.
    comptime NoDigest = BundleRefError(_v=0)
    # The digest is not `sha256:` followed by 64 lower case hex digits.
    comptime BadDigest = BundleRefError(_v=1)
    # The name before the `@` is empty or holds a character that is not
    # printable ASCII without spaces.
    comptime BadName = BundleRefError(_v=2)

    @staticmethod
    def from_digest_ref_error(fault: DigestRefError) -> Self:
        """The bundle error of the same case as `fault`."""
        if fault == DigestRefError.NoDigest:
            return Self.NoDigest
        elif fault == DigestRefError.BadDigest:
            return Self.BadDigest
        return Self.BadName

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message."""
        if self == Self.NoDigest:
            writer.write("a bundle reference needs a digest: name@sha256:<64 hex digits>")
        elif self == Self.BadDigest:
            writer.write("the digest must be sha256: followed by 64 lower case hex digits")
        else:
            writer.write("the bundle name must be non-empty printable ASCII without spaces")


struct BundleRef(Copyable, Movable, Equatable, Writable):
    """A bundle a job pins: `name[:tag]@sha256:<manifest hex>`, the digest of
    one darwin bundle manifest."""

    var _v: DigestRef

    def __init__(out self, var inner: DigestRef):
        self._v = inner^

    @staticmethod
    def parse(text: String) raises BundleRefError -> Self:
        """The reference `text`. Raises `BundleRefError` naming what is
        missing or malformed."""
        try:
            return Self(DigestRef.parse(text))
        except e:
            raise BundleRefError.from_digest_ref_error(e)

    def name(self) -> String:
        """The name, with its tag if it has one."""
        return self._v.name()

    def digest(self) -> String:
        """The digest, as `sha256:<hex>`."""
        return self._v.digest()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `name@digest`."""
        self._v.write_to(writer)
