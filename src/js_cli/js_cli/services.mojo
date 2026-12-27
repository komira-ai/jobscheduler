# =============================================================================
# services.mojo: what `js` takes from the world outside it, as values a test
# can replace.
#
# `Services` is the bundle: the client of the job service (`connect`), the
# pause between two reads (`waiter`), the signals `job run` listens for
# (`signals`), standard input (`stdin_text`), the files the flags name
# (`FileSource`) and the random source of a drawn id (`RandomSource`). The
# Rust program injects the same four things: the waiter, the signal source, the
# dialer and standard input. `Output` is where `js` writes its stdout and its
# stderr, every write whole and flushed.
#
# `SystemServices`, `FdOutput`, `SleepWaiter` and `FlagSignals` are the real
# ones; `MemoryOutput` is an output that keeps what it is given.
# =============================================================================

from std.ffi import ErrNo
from std.memory import ArcPointer

from async_rt.reactor.graceful_shutdown import install_sigterm_handler, shutdown_requested
from grpc import sleep_backoff_ms
from js_client import REQUEST_LIMIT_SECONDS, JobClient, JobError, JobWire, Waiter
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.fd_write_all import write_all_fd

from .failure import SIGNAL_INTERRUPT
from .request import FileSource, RandomSource, SystemRandom
from .text import lossy_utf8


trait Output(Copyable, Movable, Deinitable):
    """Where `js` writes: one of its two output streams. A copy writes to the
    same stream."""

    def write(mut self, data: List[UInt8]) raises:
        """Writes all of `data` and flushes it, or raises why it cannot."""
        ...


trait Pause(Waiter, Movable, Deinitable):
    """A `Waiter` that can be held and moved: how a command lets time pass."""

    pass


trait SignalSource(Movable, Deinitable):
    """The signals `job run` listens for, one asked at a time."""

    def next(mut self) -> Int:
        """The number of the next signal that arrived since the last one was
        taken (1 SIGHUP, 2 SIGINT, 15 SIGTERM), or 0 when none is waiting."""
        ...


trait Services(FileSource, RandomSource):
    """Everything `run_with` takes from outside the program besides its
    arguments and its two output streams."""

    # The client a command makes its calls with.
    comptime Client: JobWire
    # What a loop waits with.
    comptime Paces: Pause
    # The signals `job run` takes.
    comptime Source: SignalSource

    def connect(
        mut self, server: String, token_file: String, ca_cert: Optional[String]
    ) raises JobError -> Self.Client:
        """A client of the job service at `server` with the token in
        `token_file`; raises the `JobError` of a flag that is unusable."""
        ...

    def waiter(mut self) -> Self.Paces:
        """A new pause."""
        ...

    def signals(mut self) raises -> Self.Source:
        """Starts listening for signals; raises why it cannot."""
        ...

    def stdin_text(mut self) raises -> String:
        """All of standard input as text, or raises the reason it cannot be
        read as text (`stream did not contain valid UTF-8`)."""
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
    """An output that writes to a file descriptor (1 for stdout, 2 for
    stderr)."""

    var _fd: Int32

    def __init__(out self, fd: Int32):
        """An output on descriptor `fd`."""
        self._fd = fd

    def write(mut self, data: List[UInt8]) raises:
        """Writes all of `data` to the descriptor."""
        _ = write_all_fd(self._fd, Span(data), "js")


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
        return String(unsafe_from_utf8=Span(bytes))


struct SleepWaiter(Pause):
    """The real pause: the thread sleeps."""

    def __init__(out self):
        """A pause that sleeps."""
        pass

    def wait(mut self, seconds: Int):
        """Sleeps `seconds` seconds."""
        sleep_backoff_ms(seconds * 1000)


struct FlagSignals(SignalSource):
    """The process's signals, as komira's handler reports them: one flag set
    by SIGINT or SIGTERM, which is told once, as SIGINT. SIGHUP is not caught
    and a second signal is not told apart."""

    var _told: Bool

    def __init__(out self):
        """A source that has told nothing."""
        self._told = False

    def next(mut self) -> Int:
        """`SIGNAL_INTERRUPT` the first time a signal has arrived, else 0."""
        if self._told or not shutdown_requested():
            return 0
        self._told = True
        return SIGNAL_INTERRUPT


def _os_error(code: Int) -> String:
    """An errno as Rust's `io::Error` writes it:
    `No such file or directory (os error 2)`."""
    return String(ErrNo(code)) + " (os error " + String(code) + ")"


def _slurp(fd: Int32, mut into: List[UInt8]) -> String:
    """Reads all of the file open as `fd` into `into`, through
    `/dev/fd/<fd>`. Answers the reason it could not, empty when it did."""
    try:
        with open("/dev/fd/" + String(Int(fd)), "r") as file:
            into = file.read_bytes()
    except e:
        var why = String(e)
        # Reading a directory fails after the open succeeds; Rust says it
        # with the errno text.
        if "Is a directory" in why:
            return _os_error(21)
        return why
    return String()


def _text_of(bytes: List[UInt8]) raises -> String:
    """The text `bytes` hold, or raises `stream did not contain valid
    UTF-8`."""
    if lossy_utf8(bytes) != bytes:
        raise Error("stream did not contain valid UTF-8")
    return String(unsafe_from_utf8=Span(bytes))


def read_file_text(path: String) raises -> String:
    """The whole text of the file at `path`. Raises the words Rust's
    `io::Error` has for what went wrong (`No such file or directory (os error
    2)`), or `stream did not contain valid UTF-8`."""
    var bytes = List[UInt8]()
    var problem = String()
    try:
        var opened = openat(at_cwd(), path, OpenFlags.READ_ONLY)
        problem = _slurp(opened.raw(), bytes)
        # The descriptor stays open until the bytes are read.
        _ = opened^
    except failed:
        raise Error(_os_error(Int(failed.code)))
    if problem.byte_length() > 0:
        raise Error(problem)
    return _text_of(bytes)


struct SystemServices(Services):
    """The real services: the job client over TCP and TLS, the sleeping pause,
    the process's signals, standard input, the files of the file system and
    the system's random source."""

    comptime Client = JobClient
    comptime Paces = SleepWaiter
    comptime Source = FlagSignals

    var _random: SystemRandom

    def __init__(out self):
        """The real services."""
        self._random = SystemRandom()

    def read_text(self, path: String) raises -> String:
        """The text of the file at `path` (`read_file_text`)."""
        return read_file_text(path)

    def fill(mut self, mut bytes: List[UInt8]) raises:
        """Overwrites `bytes` with random ones."""
        self._random.fill(bytes)

    def connect(
        mut self, server: String, token_file: String, ca_cert: Optional[String]
    ) raises JobError -> JobClient:
        """A `JobClient` with the limit of one call the Rust client has."""
        return JobClient.connect(server, token_file, ca_cert, REQUEST_LIMIT_SECONDS)

    def waiter(mut self) -> SleepWaiter:
        """A pause that sleeps."""
        return SleepWaiter()

    def signals(mut self) raises -> FlagSignals:
        """Installs komira's handler for SIGINT and SIGTERM."""
        if not install_sigterm_handler():
            raise Error("the signal handler cannot be installed")
        return FlagSignals()

    def stdin_text(mut self) raises -> String:
        """All of standard input."""
        var bytes = List[UInt8]()
        var problem = _slurp(0, bytes)
        if problem.byte_length() > 0:
            raise Error(problem)
        return _text_of(bytes)
