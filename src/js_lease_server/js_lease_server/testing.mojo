# =============================================================================
# testing.mojo: what the tests of the program stand on: the files of a start
# held in memory, the command line of a valid start, a scripted update hook and
# a non-blocking loopback client.
# =============================================================================

from std.memory import ArcPointer

from async_rt.reactor.socket_io import try_io_connect, try_io_read, try_io_write
from async_rt.reactor.socket_setup import (
    close_fd,
    inet_loopback_be,
    sockaddr_in_bytes,
    socket_tcp_nonblocking,
)
from atomic_alias import AtomicI64

from js_config.refusal import BadValue
from js_config.secret import SecretFiles

from .program import UpdateHook

comptime TOKEN = "abcdefghijklmnopqrstuvwxyz-0123456789\r\n"
"""The text of the client token file of a valid start."""
comptime POOL = 'name = "burst"\nclass = "burst-host"\nmax_machines = 2\n\n[shape]\ncpu_millis = 8000\nmemory_bytes = 17179869184\n\n[capabilities]\narch = "x86_64"\n'
"""The text of the agent pool file of a valid start."""


struct MemoryFiles(SecretFiles, Copyable, Movable):
    """The token file and the pool file of a valid start, in memory."""

    def __init__(out self):
        pass

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        """The bytes of the token at `/p/tok`; any other path is missing."""
        if path == "/p/tok":
            return List[UInt8](String(TOKEN).as_bytes())
        if path == "/p/store":
            return List[UInt8](String("sqlite:/var/js/s.db\n").as_bytes())
        if path == "/p/key" or path == "/p/cert":
            return List[UInt8](String("-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n").as_bytes())
        raise BadValue(path + ": No such file or directory (os error 2)")

    def read_plain(self, path: String) raises BadValue -> String:
        """The text of the pool file at `/p/pool.toml`; any other path is
        missing."""
        if path == "/p/pool.toml":
            return String(POOL)
        raise BadValue(String("No such file or directory (os error 2)"))


def start_args(extra: List[String], listen: String = "127.0.0.1:0") -> List[String]:
    """The command line of a valid start on an ephemeral loopback port with no
    drain hold, followed by `extra`."""
    var args = List[String]()
    for word in [
        "--state-file",
        "/var/js/state",
        "--boot",
        "initialise",
        "--token-file",
        "/p/tok",
        "--agent-pool-config",
        "/p/pool.toml",
        "--drain-hold",
        "1ms",
    ]:
        args.append(String(word))
    args.append(String("--listen"))
    args.append(listen.copy())
    for word in extra:
        args.append(word.copy())
    return args^


struct ScriptedHook(UpdateHook, Copyable):
    """A hook that counts its calls and answers 75."""

    var calls: ArcPointer[AtomicI64]
    """How many times it ran."""

    def __init__(out self):
        self.calls = ArcPointer[AtomicI64](AtomicI64(Int64(0)))

    def run(self, args: List[String]) -> Int:
        """Counts the call and answers 75."""
        _ = self.calls[].fetch_add(Int64(1))
        return 75

    def count(self) -> Int:
        """How many times it ran."""
        return Int(self.calls[].load())


struct Client(Movable):
    """A non-blocking loopback client, for a test that steps a server on its
    own thread."""

    var fd: Int32
    """The connected socket."""
    var got: List[UInt8]
    """The bytes read so far."""
    var eof: Bool
    """Whether the server closed its end."""

    def __init__(out self, port: UInt16) raises:
        """Connects to `127.0.0.1:port`."""
        self.fd = socket_tcp_nonblocking()
        self.got = List[UInt8]()
        self.eof = False
        var addr = sockaddr_in_bytes(inet_loopback_be(), port)
        var r = try_io_connect(self.fd, Span[UInt8](addr))
        if not (r.is_ready() or r.is_in_progress()):
            close_fd(self.fd)
            self.fd = Int32(-1)
            raise Error("connect() failed")

    def __deinit__(deinit self):
        if self.fd >= 0:
            close_fd(self.fd)

    def send(mut self, text: String) raises:
        """Sends `text` whole."""
        var bytes = List[UInt8](text.as_bytes())
        var r = try_io_write(self.fd, Span(bytes))
        if not r.is_ready() or Int(r.value()) != len(bytes):
            raise Error("the client could not send its bytes")

    def pull(mut self):
        """Reads what has arrived; notes the end of the stream."""
        if self.fd < 0:
            return
        var buf = List[UInt8](length=65536, fill=UInt8(0))
        while True:
            var r = try_io_read(self.fd, Span(buf))
            if r.is_would_block():
                return
            if not r.is_ready() or Int(r.value()) == 0:
                self.eof = True
                return
            for i in range(Int(r.value())):
                self.got.append(buf[i])

    def text(self) -> String:
        """What has arrived, as text."""
        var out = String()
        for i in range(len(self.got)):
            out += chr(Int(self.got[i]))
        return out^

    def answered(self) raises -> Bool:
        """Whether a whole answer (head and body) has arrived."""
        var text = self.text()
        var at = text.find("\r\n\r\n").or_else(-1)
        if at < 0:
            return False
        var want = text.find("content-length: ").or_else(-1)
        if want < 0:
            want = text.find("Content-Length: ").or_else(-1)
        if want < 0:
            return True
        var end = text.find("\r\n", want).or_else(-1)
        var n = atol(String(text[byte = want + 16 : end]))
        return text.byte_length() - (at + 4) >= n


def get(path: String) -> String:
    """The text of `GET path`."""
    return "GET " + path + " HTTP/1.1\r\nHost: t\r\n\r\n"


def body_of(text: String) -> String:
    """The body of the answer `text`."""
    var at = text.find("\r\n\r\n").or_else(-1)
    if at < 0:
        return String()
    return String(text[byte = at + 4 :])
