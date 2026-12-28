# =============================================================================
# env.mojo: what a verb needs from the outside: the host, the network, a random source and the time, and where the verb
# writes.
#
# The port of `Env` and `system_random` of crates/js-mdm/src/lib.rs. Rust borrows `&dyn` parts; here `Env` owns them, so a
# test builds an `Env`, runs a verb, then reads `env.host` and `env.net` back. `Output` is a `js_host_step.Sink`, so a
# verb passes its own output to `execute`.
# =============================================================================

from crypto import system_entropy
from js_host_step import Host, HostError, Sink
from libc.fd_write_all import write_all_fd


trait Download(Movable, Deinitable):
    """Fetches a URL's body."""

    def get(mut self, url: String, limit: Int) raises -> List[UInt8]:
        """The body of `url`, which must answer 2xx and hold at most `limit` bytes. Raises why the download failed, as
        text."""
        ...


trait RandomSource(Movable, Deinitable):
    """Fills a buffer with random bytes."""

    def fill(mut self, mut buf: List[UInt8]) raises HostError:
        """Fills `buf` with random bytes; raises why the source could not be read."""
        ...


struct SystemRandom(RandomSource):
    """The kernel's random source (AWS-LC's `RAND_bytes`, seeded from the kernel)."""

    def __init__(out self):
        """The system's source."""
        pass

    def fill(mut self, mut buf: List[UInt8]) raises HostError:
        """Fills `buf` with random bytes."""
        try:
            system_entropy(Span(buf))
        except e:
            raise HostError.other(String(e))


trait Output(Sink):
    """Where a verb writes its plan and its report."""

    pass


def text_bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var data = List[UInt8]()
    data.extend(Span(text.as_bytes()))
    return data^


struct StringOutput(Output):
    """An output that keeps what it is given."""

    var _bytes: List[UInt8]

    def __init__(out self):
        """An output with nothing written."""
        self._bytes = List[UInt8]()

    def put(mut self, text: String) raises HostError:
        """Keeps `text`."""
        self._bytes.extend(Span(text.as_bytes()))

    def text(self) -> String:
        """Everything written so far, as text."""
        return String(from_utf8_lossy=self._bytes)

    def bytes(self) -> List[UInt8]:
        """Everything written so far."""
        return self._bytes.copy()


struct FdOutput(Output):
    """An output that writes to a file descriptor (1 for stdout, 2 for stderr)."""

    var _fd: Int32

    def __init__(out self, fd: Int32):
        """An output on descriptor `fd`."""
        self._fd = fd

    def put(mut self, text: String) raises HostError:
        """Writes all of `text` to the descriptor; raises why it cannot."""
        try:
            _ = write_all_fd(self._fd, Span(text.as_bytes()), "js-mdm")
        except e:
            raise HostError.other(String(e))


def put[O: Output](mut out: O, text: String) raises HostError:
    """Writes `text` to `out`; raises why it cannot."""
    out.put(text)


struct Env[H: Host & Deinitable, N: Download, R: RandomSource](Movable, Deinitable):
    """What a verb needs from the outside: the host, the network, a random source and the time."""

    var host: Self.H
    """The host."""
    var net: Self.N
    """Downloads."""
    var random: Self.R
    """Fills a buffer with random bytes."""
    var now: Int
    """Unix seconds now."""

    def __init__(out self, var host: Self.H, var net: Self.N, var random: Self.R, now: Int):
        """An environment of these parts."""
        self.host = host^
        self.net = net^
        self.random = random^
        self.now = now
