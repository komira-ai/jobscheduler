# =============================================================================
# io_error.mojo: `IoError`, a failed call on a file or a program, the way the Rust crate carries `std::io::Error`.
#
# The Rust crate keeps an `io::Error` in `ProvisionError::Run` and `State`, and tells a missing file (`NotFound`)
# from any other failure in `agent_flags::read`. `IoError` holds that kind and the message; it is not an `Error`
# the language raises by itself.
# =============================================================================

from libc.sys_error import Errno, SysError


struct IoError(Copyable, Movable, Equatable, Writable):
    """Why a file or a program could not be used: its `kind` (`NOT_FOUND`, `PERMISSION_DENIED` or `OTHER`) and the
    `message` the system or the caller gave. It writes the message."""

    # The file or program is not there.
    comptime NOT_FOUND: UInt8 = 0
    # The caller may not use it.
    comptime PERMISSION_DENIED: UInt8 = 1
    # Any other failure.
    comptime OTHER: UInt8 = 2

    var kind: UInt8
    var message: String

    def __init__(out self, kind: UInt8, var message: String):
        self.kind = kind
        self.message = message^

    @staticmethod
    def of_sys(error: SysError) -> Self:
        """The `IoError` of a failed system call: its kind from the errno, its message the call's own text."""
        var kind = Self.OTHER
        if error.errno == Errno.ENOENT:
            kind = Self.NOT_FOUND
        elif error.errno == Errno.EACCES or error.errno == Errno.EPERM:
            kind = Self.PERMISSION_DENIED
        return Self(kind, String(error))

    def is_not_found(self) -> Bool:
        """Whether this is `NOT_FOUND`."""
        return self.kind == Self.NOT_FOUND

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)
