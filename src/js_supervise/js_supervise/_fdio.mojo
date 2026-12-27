# =============================================================================
# _fdio.mojo: reading a descriptor to its end, at most so many bytes.
#
# komira's `libc` opens and checks a descriptor (`openat`, `fstat`) and writes
# one (`write_all_fd`) but has no read of one; `supervisor.proc_ffi.proc_read`
# is komira's read of a descriptor, and this module loops over it. It makes no
# call of its own.
# =============================================================================

from supervisor.proc_ffi import proc_read

# How many bytes one read asks for.
comptime _CHUNK: Int = 65536


struct FdRead(Movable):
    """What `read_fd` got: the bytes, and the errno of the read that failed
    (0 when none did)."""

    var bytes: List[UInt8]
    var errno: Int

    def __init__(out self, var bytes: List[UInt8], errno: Int):
        self.bytes = bytes^
        self.errno = errno

    def into_bytes(deinit self) -> List[UInt8]:
        """The bytes, consuming the result."""
        return self.bytes^


def read_fd(fd: Int32, cap: Int) -> FdRead:
    """The bytes of the descriptor `fd` up to its end, at most `cap` of them
    (what is read is the first `cap` bytes). A read that fails ends the loop
    with its errno, and the bytes before it."""
    var out = List[UInt8]()
    var chunk = List[UInt8](length=_CHUNK, fill=UInt8(0))
    while len(out) < cap:
        var want = min(_CHUNK, cap - len(out))
        var n = proc_read(fd, chunk, want)
        if n < 0:
            return FdRead(out^, -n)
        if n == 0:
            break
        out.extend(Span(chunk)[0:n])
    return FdRead(out^, 0)


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^
