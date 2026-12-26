# =============================================================================
# parse_error.mojo: `ParseError`, why capability text could not be parsed.
#
# The `ParseError` of `js_caps::cpu` (crates/js-caps/src/cpu.rs), in a module
# of its own: the Rust crate lets `cpu` and `macos` use each other, which Mojo
# modules cannot, so the error that both raise is below both.
# =============================================================================

from js_types._debug import debug_quoted


struct ParseError(Copyable, Movable, Equatable, Writable):
    """Why capability text could not be parsed. Built by the variant
    functions (`ParseError.NoFeatureLine()`); each message is the Rust
    error's text. `line` is the number of the line of `SysctlLine`, `text`
    the text of `SysctlLine`, `SysctlDuplicate` and `PciValue`; a field a
    variant does not carry is empty."""

    var _tag: UInt8
    var line: Int
    var text: String

    def __init__(out self, tag: UInt8, line: Int, var text: String):
        self._tag = tag
        self.line = line
        self.text = text^

    @staticmethod
    def NoFeatureLine() -> Self:
        """The cpuinfo text has neither an x86-64 `flags` line nor an arm64
        `Features` line."""
        return Self(0, 0, String(""))

    @staticmethod
    def MixedArch() -> Self:
        """The cpuinfo text has both kinds of line."""
        return Self(1, 0, String(""))

    @staticmethod
    def SysctlLine(line: Int, var text: String) -> Self:
        """A sysctl line is not `hw.optional.<key>: <unsigned integer>`."""
        return Self(2, line, text^)

    @staticmethod
    def SysctlDuplicate(var key: String) -> Self:
        """A sysctl key appears twice."""
        return Self(3, 0, key^)

    @staticmethod
    def NotArm64Mac() -> Self:
        """The sysctl text lacks `hw.optional.arm64: 1`: not an Apple silicon
        Mac."""
        return Self(4, 0, String(""))

    @staticmethod
    def PciValue(var text: String) -> Self:
        """A PCI `class` or `vendor` value is not `0x` and hex digits of its
        width."""
        return Self(5, 0, text^)

    def is_no_feature_line(self) -> Bool:
        """Whether this is `NoFeatureLine`."""
        return self._tag == 0

    def is_mixed_arch(self) -> Bool:
        """Whether this is `MixedArch`."""
        return self._tag == 1

    def is_sysctl_line(self) -> Bool:
        """Whether this is `SysctlLine`."""
        return self._tag == 2

    def is_sysctl_duplicate(self) -> Bool:
        """Whether this is `SysctlDuplicate`."""
        return self._tag == 3

    def is_not_arm64_mac(self) -> Bool:
        """Whether this is `NotArm64Mac`."""
        return self._tag == 4

    def is_pci_value(self) -> Bool:
        """Whether this is `PciValue`."""
        return self._tag == 5

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self.line == other.line
            and self.text == other.text
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message."""
        if self._tag == 0:
            writer.write("cpuinfo has no `flags` (x86-64) or `Features` (arm64) line")
        elif self._tag == 1:
            writer.write("cpuinfo has both x86-64 `flags` and arm64 `Features` lines")
        elif self._tag == 2:
            writer.write(
                "sysctl line ",
                self.line,
                ": expected `hw.optional.<key>: <integer>`, got ",
                debug_quoted(self.text),
            )
        elif self._tag == 3:
            writer.write("sysctl key ", debug_quoted(self.text), " appears more than once")
        elif self._tag == 4:
            writer.write(
                "sysctl text has no `hw.optional.arm64: 1`; only Apple silicon Macs are supported"
            )
        else:
            writer.write(
                "PCI value ",
                debug_quoted(self.text),
                " is not `0x` and hex digits of the field's width",
            )
