# =============================================================================
# running.mojo: the built `js-lease-server` as a child of the test.
#
# `Running.start` spawns the program the BUCK file stages (its `[runnable]`
# directory: the binary beside the runtime libraries it loads) in a process
# group of its own, on two pipes of the test's: its standard output (`ready
# on`, `listening on`) and its standard error (the log lines). Every wait is
# on a condition and bounded by a count of polls, each at most `POLL_MS`
# long: a line that never comes, or a program that never ends, fails the test
# once the count is spent instead of holding it up. Nothing here reads the
# time. A `Running` dropped while the program runs kills its group.
# =============================================================================

from supervisor import ChildSpec, ChildStdio, ExitInfo, Launch, LaunchedChild, SIGKILL
from supervisor.proc_ffi import (
    SIGTERM,
    proc_close,
    proc_pipe,
    proc_read_avail,
    proc_set_nonblocking,
    proc_wait_readable,
)

comptime POLL_MS = 50
"""The longest one poll of the two pipes waits."""

comptime LINE_POLLS = 6_000
"""The most polls a wait for a line makes: far more than a start takes."""

comptime SIGHUP = Int32(1)
"""The signal that asks the program to read its certificate again."""

comptime _CHUNK = 65_536


def _complete_lines(text: String) -> List[String]:
    """The lines of `text` that end with a line break, without it."""
    var out = List[String]()
    var parts = text.split("\n")
    for i in range(len(parts) - 1):
        out.append(String(parts[i]))
    return out^


def value_after(line: String, key: String) raises -> String:
    """The value of `key` in the log line `line` (`key` is `addr=` or the
    like): the text after it up to the next space, its quotes taken off.
    Raises when the line has no `key`."""
    var at = line.find(key).or_else(-1)
    if at < 0:
        raise Error("no " + key + " in the line: " + line)
    var rest = String(line[byte = at + key.byte_length() :])
    var end = rest.find(" ").or_else(-1)
    if end < 0:
        return String(rest.strip('"'))
    var word = String(rest[byte=0:end])
    return String(word.strip('"'))


def port_of(address: String) raises -> UInt16:
    """The port of `ip:port`."""
    var parts = address.split(":")
    return UInt16(atol(String(parts[len(parts) - 1])))


def _drain(fd: Int32, mut text: String) -> Bool:
    """Reads what `fd` holds now into `text`; whether it is closed."""
    var buf = List[UInt8](length=_CHUNK, fill=UInt8(0))
    while True:
        var got = proc_read_avail(fd, buf, _CHUNK)
        if got.bytes > 0:
            text += String(unsafe_from_utf8=Span(buf)[0 : got.bytes])
            continue
        return got.eof or got.error


struct Running(Movable):
    """The program, running, and what it has written so far."""

    var child: LaunchedChild
    """The program's process, the leader of its group."""
    var out_fd: Int32
    """The read end of its standard output."""
    var err_fd: Int32
    """The read end of its standard error."""
    var stdout: String
    """What it has written to standard output."""
    var stderr: String
    """What it has written to standard error."""
    var out_done: Bool
    """Whether its standard output is closed."""
    var err_done: Bool
    """Whether its standard error is closed."""
    var reaped: Bool
    """Whether its exit has been collected."""

    def __init__(out self, var child: LaunchedChild, out_fd: Int32, err_fd: Int32):
        self.child = child^
        self.out_fd = out_fd
        self.err_fd = err_fd
        self.stdout = String()
        self.stderr = String()
        self.out_done = False
        self.err_done = False
        self.reaped = False

    @staticmethod
    def start(program: String, args: List[String]) raises -> Running:
        """Starts `program` with `args` in a process group of its own, its
        standard input closed and its two output streams on pipes."""
        var out_read = Int32(-1)
        var out_write = Int32(-1)
        var err_read = Int32(-1)
        var err_write = Int32(-1)
        var in_read = Int32(-1)
        var in_write = Int32(-1)
        if proc_pipe(out_read, out_write) != 0 or proc_pipe(err_read, err_write) != 0 or proc_pipe(in_read, in_write) != 0:
            raise Error("the pipes of the program could not be made")  # cov: unreachable a test process has descriptors for four pipe ends
        var spec = ChildSpec(program)
        for arg in args:
            spec.with_arg(arg)
        # The launcher refuses a negative descriptor, so standard input is a
        # pipe whose write end is closed at once: the program reads its end.
        var launch = Launch(ChildStdio(in_read, out_write, err_write))
        launch.set_new_session()
        var child = LaunchedChild()
        var pid = child.spawn(spec, launch)
        proc_close(in_read)
        proc_close(in_write)
        proc_close(out_write)
        proc_close(err_write)
        if pid <= 0:
            proc_close(out_read)
            proc_close(err_read)
            raise Error(program + " could not be started: " + String(pid))
        _ = proc_set_nonblocking(out_read)
        _ = proc_set_nonblocking(err_read)
        return Running(child^, out_read, err_read)

    def poll(mut self):
        """One poll: waits up to `POLL_MS` for either stream, then reads what
        both hold."""
        if not self.out_done:
            _ = proc_wait_readable(self.out_fd, POLL_MS // 2)
        if not self.err_done:
            _ = proc_wait_readable(self.err_fd, POLL_MS // 2)
        if not self.out_done:
            self.out_done = _drain(self.out_fd, self.stdout)
        if not self.err_done:
            self.err_done = _drain(self.err_fd, self.stderr)

    def ended(self) -> Bool:
        """Whether both streams are closed: the program has ended."""
        return self.out_done and self.err_done

    def stdout_line(mut self, needle: String) raises -> String:
        """The first line of standard output that holds `needle`, waiting for
        it. Raises with what the program wrote when it ends first, or when
        `LINE_POLLS` polls pass without it."""
        for _ in range(LINE_POLLS):
            for line in _complete_lines(self.stdout):
                if needle in line:
                    return line
            if self.ended():
                break
            self.poll()
        raise Error(self._missing("standard output", needle))

    def stderr_line(mut self, needle: String) raises -> String:
        """The first line of standard error that holds `needle`, waiting for
        it, as `stdout_line` waits."""
        for _ in range(LINE_POLLS):
            for line in _complete_lines(self.stderr):
                if needle in line:
                    return line
            if self.ended():
                break
            self.poll()
        raise Error(self._missing("standard error", needle))

    def _missing(self, stream: String, needle: String) -> String:
        return (
            "the program wrote no line holding `"
            + needle
            + "` to its "
            + stream
            + "\n--- stdout:\n"
            + self.stdout
            + "--- stderr:\n"
            + self.stderr
        )

    def stderr_lines(self) -> List[String]:
        """Every complete line of standard error so far."""
        return _complete_lines(self.stderr)

    def terminate(self):
        """Sends SIGTERM to the program: the orderly stop."""
        _ = self.child.signal(SIGTERM)

    def hang_up(self):
        """Sends SIGHUP to the program."""
        _ = self.child.signal(SIGHUP)

    def wait(mut self) raises -> ExitInfo:
        """Waits until the program ends and collects its exit. Raises, having
        killed its group, when `LINE_POLLS` polls pass and it still runs."""
        for _ in range(LINE_POLLS):
            if self.ended():
                break
            self.poll()
        if not self.ended():
            _ = self.child.signal_group(SIGKILL)
            _ = self.child.wait_exit()
            self.reaped = True
            raise Error(self._missing("streams", "(the end of the program)"))
        self.reaped = True
        return self.child.wait_exit()

    def __del__(deinit self):
        if not self.reaped:
            _ = self.child.signal_group(SIGKILL)
            _ = self.child.wait_exit()
        proc_close(self.out_fd)
        proc_close(self.err_fd)
