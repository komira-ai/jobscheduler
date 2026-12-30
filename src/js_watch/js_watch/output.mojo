# =============================================================================
# output.mojo: where `js-watch` writes, and how it waits.
#
# `Output` is one of the program's two streams; a copy writes to the same
# stream. `Sleeper` is how `run` waits between ticks. The shapes are those of
# the same names in js_cli, which this package does not depend on (its closure
# carries the job service).
# =============================================================================

from std.memory import ArcPointer

from libc.fd_write_all import write_all_fd


trait Output(Copyable, Movable, Deinitable):
    """One output stream of the program. A copy writes to the same stream."""

    def write(mut self, data: List[UInt8]) raises:
        """Writes all of `data`, or raises why it cannot."""
        ...


trait Sleeper(Copyable, Movable, Deinitable):
    """How `run` waits between two ticks. A copy waits like the original, and
    one that records what it was asked shares its record with its copies."""

    def sleep(mut self, ns: UInt64):
        """Waits `ns` nanoseconds."""
        ...


def put[O: Output](mut output: O, text: String) raises:
    """Writes `text` to `output`; raises why it cannot."""
    var data = List[UInt8]()
    data.extend(Span(text.as_bytes()))
    output.write(data)


struct FdOutput(Output):
    """An output that writes to a file descriptor (1 for standard output, 2
    for standard error)."""

    var _fd: Int32

    def __init__(out self, fd: Int32):
        """An output on descriptor `fd`."""
        self._fd = fd

    def write(mut self, data: List[UInt8]) raises:
        """Writes all of `data` to the descriptor."""
        _ = write_all_fd(self._fd, Span(data), "js-watch")


struct MemoryOutput(Output):
    """An output that keeps what it is given. Its copies share the bytes; one
    made with `closed` refuses every write with a reason."""

    var _bytes: ArcPointer[List[UInt8]]
    var _closed: Optional[String]

    def __init__(out self):
        """An output that accepts every write."""
        self._bytes = ArcPointer[List[UInt8]](List[UInt8]())
        self._closed = None

    @staticmethod
    def closed(why: String) -> Self:
        """An output whose every write raises `why`."""
        var output = Self()
        output._closed = Optional[String](why.copy())
        return output^

    def write(mut self, data: List[UInt8]) raises:
        """Keeps `data`, or raises the reason the output is closed."""
        if self._closed:
            raise Error(self._closed.value())
        self._bytes[].extend(Span(data))

    def bytes(self) -> List[UInt8]:
        """Everything written so far."""
        return self._bytes[].copy()

    def text(self) -> String:
        """Everything written so far, as text."""
        var bytes = self._bytes[].copy()
        return String(from_utf8_lossy=Span(bytes))
