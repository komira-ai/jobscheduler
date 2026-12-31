# =============================================================================
# services.mojo: what `js-bundle` takes from the world outside it, as values a test can replace.
#
# `Services` is the bundle: the text of the files the flags name (`--password-file`, which may be `/dev/stdin`) and
# the registry a `push` reaches. The Rust program has neither seam (it reads the file with `std::fs` and dials
# through hyper); here a test hands the program a registry in memory and the files it names. `Output` is where the
# program writes its stdout and its stderr, every write whole and flushed.
#
# `SystemServices` and `FdOutput` are the real ones; `MemoryOutput` is an output that keeps what it is given.
# =============================================================================

from std.memory import ArcPointer

from http_client import AddressGuard, SchemeConnector, TlsConnector
from http_client.tls_connector import build_unpinned_public_ca_tls_connector
from http_core.tls import tls_init
from http_core.transport.kernel_tcp import KernelTcpConnector
from libc.fd_write_all import write_all_fd
from oci.oci_transport import OciTransport

from js_oci import Allow, Authority, RegistryTransport

from ._fs import read_whole


trait Output(Copyable, Movable, Deinitable):
    """Where `js-bundle` writes: one of its two output streams. A copy writes to the same stream."""

    def write(mut self, data: List[UInt8]) raises:
        """Writes all of `data` and flushes it, or raises why it cannot."""
        ...


trait Services:
    """Everything `run_with` takes from outside the program besides its arguments and its two output streams."""

    # What a registry is reached over.
    comptime Transport: OciTransport

    def read_text(self, path: String) raises -> String:
        """The text of the file `path`, or raises the words Rust's `io::Error` has for what went wrong
        (`No such file or directory (os error 2)`), or `stream did not contain valid UTF-8`."""
        ...

    def open_registry(mut self, authority: String, plain: Bool, allow: Allow) raises -> Self.Transport:
        """The transport to the registry at `authority` (`host[:port]`), over plain http when `plain`, under the
        allow-list entry `allow`; raises why it cannot be made."""
        ...

    def release_registry(mut self, mut transport: Self.Transport):
        """Takes back a transport `open_registry` made, when a push is over (on every path of it): the transport is
        in the caller's repository and cannot be moved out of it, so the services swap their own for it."""
        ...


def text_bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var data = List[UInt8]()
    data.extend(Span(text.as_bytes()))
    return data^


def put[O: Output](mut output: O, text: String) raises:
    """Writes `text` to `output`; raises why it cannot."""
    output.write(text_bytes(text))


# --- the real services ---------------------------------------------------------


struct FdOutput(Output):
    """An output that writes to a file descriptor (1 for stdout, 2 for stderr)."""

    var _fd: Int32

    def __init__(out self, fd: Int):
        """An output on descriptor `fd`."""
        self._fd = Int32(fd)

    def write(mut self, data: List[UInt8]) raises:
        """Writes all of `data` to the descriptor."""
        _ = write_all_fd(self._fd, Span(data), "js-bundle")


struct MemoryOutput(Output):
    """An output that keeps what it is given. Its copies share the bytes; one made with `closed` refuses every write
    with a reason."""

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


def _same_bytes(a: List[UInt8], b: Span[UInt8, _]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def read_file_text(path: String) raises -> String:
    """The whole text of the file at `path`. Raises the words Rust's `io::Error` has for what went wrong (`No such
    file or directory (os error 2)`, `Is a directory (os error 21)`), or `stream did not contain valid UTF-8`."""
    var bytes = read_whole(path)
    var text = String(from_utf8_lossy=Span(bytes))
    if not _same_bytes(bytes, text.as_bytes()):
        raise Error("stream did not contain valid UTF-8")
    return text^


comptime _Plain = AddressGuard[KernelTcpConnector]
comptime _Tls = AddressGuard[TlsConnector[KernelTcpConnector]]
comptime _Conn = SchemeConnector[_Plain, _Tls]
"""The real connector: a kernel TCP dial, plain or under TLS with the public roots, either one behind the address
guard."""


def _guarded_plain(registry: String) -> _Conn:
    """The plain connector for the registry `registry`: the address guard lets a loopback address through for that
    host and port alone (a plain-http entry is a registry on this machine, named with its port)."""
    var `guard` = _Plain(KernelTcpConnector.new())
    var authority = Authority.parse(registry)
    if authority:
        `guard`.allow_loopback(authority.value().host(), authority.value().port())
    return _Conn(plain=`guard`^)


def _guarded_tls(registry: String) -> _Conn:
    """The TLS connector with the public roots behind the address guard; where the roots cannot be loaded the
    connector is a plain one that refuses every address, so the request fails as a transport error."""
    try:
        tls_init()
        return _Conn(tls=_Tls(build_unpinned_public_ca_tls_connector()))
    except:
        return _Conn(plain=_Plain(KernelTcpConnector.new()))


struct SystemServices(Services):
    """The real services: files of the file system and registries over TCP, under TLS unless an entry says plain http
    for a loopback address."""

    comptime Transport = RegistryTransport[_Conn]

    def __init__(out self):
        """The real services."""
        pass

    def read_text(self, path: String) raises -> String:
        """The text of the file at `path` (`read_file_text`)."""
        return read_file_text(path)

    def open_registry(mut self, authority: String, plain: Bool, allow: Allow) raises -> RegistryTransport[_Conn]:
        """A transport that dials the registry the way `plain` says, each request through the address guard."""
        if plain:
            return RegistryTransport[_Conn](_guarded_plain, True)
        return RegistryTransport[_Conn](_guarded_tls, False)

    def release_registry(mut self, mut transport: RegistryTransport[_Conn]):
        """Keeps nothing of the transport: the real services open a new one for each push."""
        pass
