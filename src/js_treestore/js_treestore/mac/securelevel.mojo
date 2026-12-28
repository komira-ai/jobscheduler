# =============================================================================
# securelevel.mojo: the securelevel start check.
#
# The port of crates/js-treestore/src/mac/securelevel.rs. The reading is the
# `LevelReader` the caller gives (the real one is `SysctlLevel`, in sys.mojo).
# =============================================================================

from .read import ReadError


struct SecurelevelError(Copyable, Equatable, Movable, Writable):
    """The securelevel check failed: `TOO_HIGH` (the kernel runs above
    securelevel 0, so clearing `uchg` is refused) or `READ` (the level could
    not be read)."""

    comptime TOO_HIGH: UInt8 = 0
    comptime READ: UInt8 = 1

    var kind: UInt8
    """`TOO_HIGH` or `READ`."""
    var level: Int64
    """`TOO_HIGH`: the level the kernel runs at."""
    var message: String
    """`READ`: why the level could not be read."""

    def __init__(out self, kind: UInt8, level: Int64, var message: String):
        self.kind = kind
        self.level = level
        self.message = message^

    @staticmethod
    def too_high(level: Int64) -> SecurelevelError:
        """The kernel runs above securelevel 0."""
        return SecurelevelError(Self.TOO_HIGH, level, String())

    @staticmethod
    def read(var message: String) -> SecurelevelError:
        """The level could not be read."""
        return SecurelevelError(Self.READ, 0, message^)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.level == other.level
            and self.message == other.message
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_HIGH:
            writer.write(
                "kern.securelevel is ",
                self.level,
                ", above 0: immutable flags cannot be cleared",
            )
        else:
            writer.write("cannot read kern.securelevel: ", self.message)


trait LevelReader(Deinitable, Movable):
    """Reads `kern.securelevel`."""

    def read(mut self) raises ReadError -> Int64:
        """The kernel's securelevel."""
        ...


def check_securelevel[R: LevelReader](mut reader: R) raises SecurelevelError:
    """Refuses a kernel whose securelevel is above 0 (-1, the default on
    macOS, and 0 pass). Raises the `SecurelevelError` when the level is above 0
    or `reader` failed."""
    var level = Int64(0)
    try:
        level = reader.read()
    except e:
        raise SecurelevelError.read(e.message)
    if level > 0:
        raise SecurelevelError.too_high(level)
