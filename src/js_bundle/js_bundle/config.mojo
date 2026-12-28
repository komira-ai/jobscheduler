# =============================================================================
# config.mojo: the closed vocabularies of the config document that the Mac
# crates use: `ReadGrantKind` and `XcodeComponent`.
#
# The port of those two enums of crates/js-bundle/src/config.rs. The rest of
# the config document stays for step J33. Rust gets the wire names from serde
# (`kebab-case` and `lowercase`); here `as_str` names them and `parse` reads
# them, raising `FieldParseError` (the Rust enums have no `parse`: serde
# refuses an unknown name). Order is declaration order, as the derived `Ord`.
# =============================================================================

from .names import FieldParseError


struct ReadGrantKind(ImplicitlyCopyable, Copyable, Comparable, Equatable, Movable, Writable):
    """A read a bundle may ask the agent for: the closed vocabulary. The agent
    maps each to a fixed set of paths or a sysctl class; a bundle names no
    path, no pattern and no profile text."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # Certificate stores.
    comptime SystemCerts = ReadGrantKind(_v=0)
    # The time zone database.
    comptime Timezone = ReadGrantKind(_v=1)
    # The resolver configuration.
    comptime ResolverConfig = ReadGrantKind(_v=2)
    # The sysctl information class (no file).
    comptime SysctlInfo = ReadGrantKind(_v=3)
    # Locale data.
    comptime Locale = ReadGrantKind(_v=4)

    @staticmethod
    def all() -> List[ReadGrantKind]:
        """Every kind, in the order of the format."""
        return [Self.SystemCerts, Self.Timezone, Self.ResolverConfig, Self.SysctlInfo, Self.Locale]

    def as_str(self) -> StaticString:
        """The name in the config."""
        if self == Self.SystemCerts:
            return "system-certs"
        elif self == Self.Timezone:
            return "timezone"
        elif self == Self.ResolverConfig:
            return "resolver-config"
        elif self == Self.SysctlInfo:
            return "sysctl-info"
        return "locale"

    @staticmethod
    def parse(text: String) raises FieldParseError -> Self:
        """The kind named `text`, or the `FieldParseError` of any other
        text."""
        for kind in Self.all():
            if kind.as_str() == text:
                return kind
        raise FieldParseError("read grant", text)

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
        writer.write(self.as_str())


struct XcodeComponent(ImplicitlyCopyable, Copyable, Comparable, Equatable, Movable, Writable):
    """A component of Xcode a bundle's tools call."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # The C compiler.
    comptime Clang = XcodeComponent(_v=0)
    # The Swift compiler.
    comptime Swift = XcodeComponent(_v=1)
    # The Metal compiler.
    comptime Metal = XcodeComponent(_v=2)
    # The simulator control tool.
    comptime Simctl = XcodeComponent(_v=3)

    @staticmethod
    def all() -> List[XcodeComponent]:
        """Every component, in declaration order (the order the canonical
        JSON writes a set of them)."""
        return [Self.Clang, Self.Swift, Self.Metal, Self.Simctl]

    def as_str(self) -> StaticString:
        """The name in the config."""
        if self == Self.Clang:
            return "clang"
        elif self == Self.Swift:
            return "swift"
        elif self == Self.Metal:
            return "metal"
        return "simctl"

    @staticmethod
    def parse(text: String) raises FieldParseError -> Self:
        """The component named `text`, or the `FieldParseError` of any other
        text."""
        for component in Self.all():
            if component.as_str() == text:
                return component
        raise FieldParseError("xcode component", text)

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
        writer.write(self.as_str())
