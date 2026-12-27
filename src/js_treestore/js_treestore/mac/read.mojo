# =============================================================================
# read.mojo: the failure of a reading the start checks take from their caller.
#
# Rust's checks take a closure that answers `io::Result`; here the readings are
# one-method traits (`VolumeReader`, `LevelReader`), and the `io::Error` is
# `ReadError`, a message.
# =============================================================================


struct ReadError(Copyable, Equatable, Movable, Writable):
    """A reading failed. It writes its message."""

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
