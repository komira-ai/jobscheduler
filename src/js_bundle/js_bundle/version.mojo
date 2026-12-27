# =============================================================================
# version.mojo: a dotted numeric version, `major.minor[.patch]`.
#
# The port of crates/js-bundle/src/version.rs. `String::from(version)` is
# `DottedVersion.text`; `DottedVersion::parse` is `DottedVersion.parse`.
# =============================================================================

from .names import FieldParseError


def _part(text: StringSlice) -> Optional[UInt32]:
    """One part: 1 to 9 decimal digits, no leading zero unless it is `0`."""
    var b = text.as_bytes()
    var n = len(b)
    if n == 0 or n > 9:
        return None
    var value: UInt32 = 0
    for c in b:
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            return None
        value = value * 10 + UInt32(c - UInt8(ord("0")))
    if n > 1 and b[0] == UInt8(ord("0")):
        return None
    return value


struct DottedVersion(ImplicitlyCopyable, Copyable, Comparable, Equatable, Movable, Writable):
    """A macOS or Xcode version, compared numerically (`14.10` is above
    `14.9`). The text form is `major.minor` or `major.minor.patch`, each part
    decimal digits without a leading zero, at most nine digits. A missing patch
    is zero, so `14.0` and `14.0.0` are equal and both are written back as
    `14.0`; a patch other than zero is written."""

    var _major: UInt32
    var _minor: UInt32
    var _patch: UInt32

    def __init__(out self, *, major: UInt32, minor: UInt32, patch: UInt32):
        self._major = major
        self._minor = minor
        self._patch = patch

    @staticmethod
    def parse(text: String) raises FieldParseError -> Self:
        """Parses `major.minor[.patch]`."""
        var parts = List[Optional[UInt32]]()
        for piece in text.split("."):
            parts.append(_part(piece))
        if len(parts) == 2 and parts[0] and parts[1]:
            return Self(major=parts[0].value(), minor=parts[1].value(), patch=0)
        if len(parts) == 3 and parts[0] and parts[1] and parts[2]:
            return Self(major=parts[0].value(), minor=parts[1].value(), patch=parts[2].value())
        raise FieldParseError("version", text)

    def major(self) -> UInt32:
        """The major number."""
        return self._major

    def minor(self) -> UInt32:
        """The minor number."""
        return self._minor

    def patch(self) -> UInt32:
        """The patch number, zero when the text had none."""
        return self._patch

    def text(self) -> String:
        """The normalised text: the patch is written only when it is not
        zero."""
        if self._patch != 0:
            return String(self._major, ".", self._minor, ".", self._patch)
        return String(self._major, ".", self._minor)

    def _cmp(self, other: Self) -> Int:
        if self._major != other._major:
            return -1 if self._major < other._major else 1
        if self._minor != other._minor:
            return -1 if self._minor < other._minor else 1
        if self._patch != other._patch:
            return -1 if self._patch < other._patch else 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._cmp(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self._cmp(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self._cmp(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._cmp(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._cmp(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._cmp(other) >= 0

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text())
