# =============================================================================
# vm_image.mojo: the guest image of a VM job: `<name>@sha256:<64 hex>`, the
# one grammar the job service checks a job's `vm.image` with and the agent
# reports its store's images in (`vm.image` of the hello).
#
# The port of `js_types::vm_image` (crates/js-types/src/vm_image.rs).
#
# The digest is the SHA-256 of the image's manifest; the name is a label, and
# two references with the same digest name the same image whatever their names
# (js-caps matches `vm.image` by digest alone). The name is held to the image
# target's grammar, `[a-z0-9][a-z0-9._-]*`, and to at most
# `MAX_VM_IMAGE_NAME_LEN` bytes, so that a whole reference fits the hello's
# 128-byte capability value. It never holds a comma, a space or an `@`.
# `VmImage` orders by its text (then by where its `@` is), as the Rust derive
# does.
# =============================================================================

# The longest name of a guest image, in bytes: 56, so that
# `<name>@sha256:<64 hex>` is at most 128 bytes, the most a hello capability
# value holds.
comptime MAX_VM_IMAGE_NAME_LEN: Int = 56

# The most guest paths a VM job may name to be copied out of its VM after it
# stops.
comptime MAX_VM_OUTPUTS: Int = 64

# What comes between the name and the hex digits.
comptime _DIGEST_PREFIX: StaticString = "@sha256:"
# Hex digits in the digest.
comptime _DIGEST_HEX_LEN: Int = 64


@fieldwise_init
struct VmImageError(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why text is not a guest image reference."""

    var _v: UInt8

    # There is no `@sha256:` and so no digest.
    comptime NoDigest = VmImageError(_v=0)
    # The digest is not 64 lower-case hex digits.
    comptime BadDigest = VmImageError(_v=1)
    # The name is empty, too long, or not `[a-z0-9][a-z0-9._-]*`.
    comptime BadName = VmImageError(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message."""
        if self == Self.NoDigest:
            writer.write(
                "a guest image needs a digest: <name>@sha256:<64 lower-case hex digits>"
            )
        elif self == Self.BadDigest:
            writer.write("the digest of a guest image must be 64 lower-case hex digits")
        else:
            writer.write(
                "the name of a guest image must be 1 to 56 bytes of a-z, 0-9, dot,"
                " underscore and dash, starting with a letter or digit"
            )


def _part(text: String, start: Int, end: Int) -> String:
    """The bytes of `text` from `start` up to `end` (both at character
    boundaries: each is next to an ASCII byte or an end)."""
    var out = List[UInt8]()
    var b = text.as_bytes()
    for i in range(start, end):
        out.append(b[i])
    return String(unsafe_from_utf8=Span(out))


def _is_lower_or_digit(b: UInt8) -> Bool:
    """Whether `b` is `a-z` or `0-9`."""
    return (b >= UInt8(ord("a")) and b <= UInt8(ord("z"))) or (
        b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
    )


def _is_hex(b: UInt8) -> Bool:
    """Whether `b` is `0-9` or `a-f`."""
    return (b >= UInt8(ord("0")) and b <= UInt8(ord("9"))) or (
        b >= UInt8(ord("a")) and b <= UInt8(ord("f"))
    )


def _is_name(name: String) -> Bool:
    """Whether `name` is an image name: 1 to `MAX_VM_IMAGE_NAME_LEN` bytes of
    `[a-z0-9][a-z0-9._-]*`."""
    var b = name.as_bytes()
    if len(b) == 0 or len(b) > MAX_VM_IMAGE_NAME_LEN:
        return False
    if not _is_lower_or_digit(b[0]):
        return False
    for i in range(len(b)):
        var c = b[i]
        if not (
            _is_lower_or_digit(c)
            or c == UInt8(ord("."))
            or c == UInt8(ord("_"))
            or c == UInt8(ord("-"))
        ):
            return False
    return True


struct VmImage(Copyable, Movable, Equatable, Comparable, Writable):
    """A guest image named by its digest: `<name>@sha256:<64 hex>`. Writes
    its whole reference."""

    var _text: String
    var _at: Int

    def __init__(out self, var text: String, at: Int):
        self._text = text^
        self._at = at

    @staticmethod
    def parse(text: String) raises VmImageError -> Self:
        """The reference `text`. Raises `VmImageError` naming what is missing
        or malformed; never a byte of the text. The first `@sha256:` splits
        name from digest."""
        var at = text.find(_DIGEST_PREFIX).or_else(-1)
        if at < 0:
            raise VmImageError.NoDigest
        var hex = _part(text, at + _DIGEST_PREFIX.byte_length(), text.byte_length())
        var hex_bytes = hex.as_bytes()
        var hex_ok = len(hex_bytes) == _DIGEST_HEX_LEN
        for i in range(len(hex_bytes)):
            if not _is_hex(hex_bytes[i]):
                hex_ok = False
        if not hex_ok:
            raise VmImageError.BadDigest
        if not _is_name(_part(text, 0, at)):
            raise VmImageError.BadName
        return Self(text.copy(), at)

    @staticmethod
    def of(name: String, hex: String) raises VmImageError -> Self:
        """The image `name` with the digest `hex` (64 lower-case hex digits,
        without `sha256:`). Raises as `VmImage.parse` of
        `<name>@sha256:<hex>`."""
        return Self.parse(name + String(_DIGEST_PREFIX) + hex)

    def name(self) -> String:
        """The name, before the `@`."""
        return _part(self._text, 0, self._at)

    def digest(self) -> String:
        """The digest, as `sha256:<hex>`: what two references are compared
        on."""
        return _part(self._text, self._at + 1, self._text.byte_length())

    def as_str(self) -> String:
        """The whole reference, `<name>@sha256:<hex>`."""
        return self._text.copy()

    def same_image(self, other: VmImage) -> Bool:
        """Whether `self` and `other` name the same image: the same digest,
        whatever the names."""
        return self.digest() == other.digest()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text and self._at == other._at

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self._text != other._text:
            return self._text < other._text
        return self._at < other._at

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the whole reference."""
        writer.write(self._text)
