# =============================================================================
# process.mojo: the server process's own figures, the four families of the
# standard process collector: the CPU time, the open file descriptors, the
# resident memory and the start time.
#
# The port of crates/js-lease-server/src/metrics/process.rs. The figures come
# from four places of the procfs mounted at the collector's root (`/proc` in the
# server), as proc(5) describes them: `self/stat` (the CPU time in clock ticks,
# its fields 14 and 15, and the start in clock ticks after boot, field 22),
# `self/status` (the `VmRSS` line, in KiB), `stat` (the `btime` line) and the
# entries of `self/fd`. A clock tick is Linux's user tick, `USER_HZ` a second.
# The start time is read once, when the collector starts. A figure that cannot
# be read is a header with no sample, and never 0.
#
# Differences from the Rust code:
# - A `Duration` is `Span`, whole seconds and nanoseconds, so that an overflow
#   is refused where Rust's `checked_add` refuses it.
# - `Process.of_this_process` is `Process.start(PROCFS)`; the root is the
#   argument the program gives, and the tests give a scratch directory.
# =============================================================================

from std.os import listdir

from .help import (
    PROCESS_CPU_SECONDS_TOTAL_HELP,
    PROCESS_OPEN_FDS_HELP,
    PROCESS_RESIDENT_MEMORY_BYTES_HELP,
    PROCESS_START_TIME_SECONDS_HELP,
)
from .text import family, seconds_parts

comptime PROCFS = "/proc"
"""Where the host mounts its procfs."""

comptime USER_HZ: UInt64 = 100
"""The clock ticks of a second: Linux's user tick, on every architecture."""


@fieldwise_init
struct Span(Copyable, Equatable, Movable):
    """A length of time: whole seconds and the nanoseconds past them."""

    var secs: UInt64
    """Whole seconds."""
    var nanos: UInt64
    """Nanoseconds past the seconds, under a billion."""

    def __eq__(self, other: Self) -> Bool:
        return self.secs == other.secs and self.nanos == other.nanos


@fieldwise_init
struct Reading(Copyable, Movable):
    """What one read of the procfs gave; none for a figure not read."""

    var cpu: Optional[Span]
    """The CPU time the process spent, user and system."""
    var open_fds: Optional[UInt64]
    """The file descriptors it holds open."""
    var resident_bytes: Optional[UInt64]
    """Its resident memory, in bytes."""
    var started: Optional[Span]
    """When it started, since the Unix epoch."""


def _same_span(a: Optional[Span], b: Optional[Span]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    return not a or a.value() == b.value()


def _same_count(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    return not a or a.value() == b.value()


def same_reading(a: Reading, b: Reading) -> Bool:
    """Whether the two readings hold the same figures."""
    return (
        _same_span(a.cpu, b.cpu)
        and _same_count(a.open_fds, b.open_fds)
        and _same_count(a.resident_bytes, b.resident_bytes)
        and _same_span(a.started, b.started)
    )


def parse_u64(text: String) -> Optional[UInt64]:
    """`text` as an unsigned number: its digits, with one leading `+` allowed
    and nothing else; none when it is empty, has another byte or overflows."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and bytes[0] == 43:
        at = 1
    if at >= len(bytes):
        return None
    var value = UInt64(0)
    for i in range(at, len(bytes)):
        var byte = bytes[i]
        if byte < 48 or byte > 57:
            return None
        var digit = UInt64(byte - 48)
        if value > (UInt64.MAX - digit) // 10:
            return None
        value = value * 10 + digit
    return Optional[UInt64](value)


def _read_text(path: String) -> Optional[String]:
    """The whole text of the file at `path`; none when it cannot be read."""
    try:
        with open(path, "r") as f:
            return Optional[String](f.read())
    except e:
        pass
    return None


def _blank(byte: UInt8) -> Bool:
    """Whether `byte` is white space."""
    return byte == 32 or byte == 9 or byte == 10 or byte == 13


def _words(text: String) -> List[String]:
    """`text` split on white space."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = -1
    for i in range(len(bytes)):
        var space = _blank(bytes[i])
        if space and start >= 0:
            out.append(String(StringSlice(unsafe_from_utf8=bytes[start:i])))
            start = -1
        elif not space and start < 0:
            start = i
    if start >= 0:
        out.append(String(StringSlice(unsafe_from_utf8=bytes[start : len(bytes)])))
    return out^


def _ticks(ticks: UInt64) -> Optional[Span]:
    """`ticks` clock ticks as a length of time; none when the milliseconds
    overflow."""
    var per_tick = 1000 // USER_HZ
    if ticks > UInt64.MAX // per_tick:
        return None
    var millis = ticks * per_tick
    return Optional[Span](Span(millis // 1000, (millis % 1000) * 1_000_000))


struct Process(Copyable, Movable):
    """The collector of the process's figures over a procfs root."""

    var root: String
    """The procfs root: `PROCFS`, or a scratch directory in a test."""
    var started: Optional[Span]
    """When the process started, read once when the collector started."""

    def __init__(out self, root: String, started: Optional[Span]):
        """A collector of `root` that took `started` as the process's start."""
        self.root = root
        self.started = started.copy()

    @staticmethod
    def start(root: String) -> Process:
        """The collector of the procfs at `root`, with the process's start
        time read now."""
        var process = Process(root, None)
        process.started = process._read_started()
        return process^

    @staticmethod
    def of_this_process() -> Process:
        """The collector of this process's own procfs, `PROCFS`."""
        return Process.start(String(PROCFS))

    def read(self) -> Reading:
        """The figures now; the start time is the one read at the start."""
        var cpu = Optional[Span]()
        var fields = self._stat()
        if fields:
            var utime = self._field(fields.value(), 14)
            var stime = self._field(fields.value(), 15)
            if utime and stime:
                var sum = utime.value() + stime.value()
                if sum >= utime.value():
                    cpu = _ticks(sum)
        return Reading(
            cpu^,
            self._open_fds(),
            self._resident_bytes(),
            self.started.copy(),
        )

    def _read_started(self) -> Optional[Span]:
        var fields = self._stat()
        if not fields:
            return None
        var ticks = self._field(fields.value(), 22)
        if not ticks:
            return None
        var after = _ticks(ticks.value())
        if not after:
            return None
        var line = self._line("stat", "btime ")
        if not line:
            return None
        var boot = parse_u64(line.value())
        if not boot:
            return None
        var seconds = after.value().secs
        if seconds > UInt64.MAX - boot.value():
            return None
        return Optional[Span](Span(boot.value() + seconds, after.value().nanos))

    def _stat(self) -> Optional[List[String]]:
        """The fields of `self/stat` after the last `)`."""
        var text = _read_text(self.root + "/self/stat")
        if not text:
            return None
        var bytes = text.value().as_bytes()
        var close = -1
        for i in range(len(bytes)):
            if bytes[i] == 41:
                close = i
        if close < 0:
            return None
        return Optional[List[String]](
            _words(String(StringSlice(unsafe_from_utf8=bytes[close + 1 : len(bytes)])))
        )

    def _field(self, fields: List[String], number: Int) -> Optional[UInt64]:
        """The field numbered `number` as proc(5) numbers them, as a number."""
        if number - 3 >= len(fields):
            return None
        return parse_u64(fields[number - 3])

    def _line(self, file: String, key: String) -> Optional[String]:
        """What follows `key` on the first line of `file` that starts with it,
        trimmed."""
        var text = _read_text(self.root + "/" + file)
        if not text:
            return None
        var bytes = text.value().as_bytes()
        var key_bytes = key.as_bytes()
        var start = 0
        while start <= len(bytes):
            var end = start
            while end < len(bytes) and bytes[end] != 10:
                end += 1
            if end - start >= len(key_bytes):
                var same = True
                for i in range(len(key_bytes)):
                    if bytes[start + i] != key_bytes[i]:
                        same = False
                        break
                if same:
                    var from_at = start + len(key_bytes)
                    var to_at = end
                    while from_at < to_at and _blank(bytes[from_at]):
                        from_at += 1
                    while to_at > from_at and _blank(bytes[to_at - 1]):
                        to_at -= 1
                    return Optional[String](
                        String(StringSlice(unsafe_from_utf8=bytes[from_at:to_at]))
                    )
            start = end + 1
        return None

    def _resident_bytes(self) -> Optional[UInt64]:
        var line = self._line("self/status", "VmRSS:")
        if not line:
            return None
        var text = line.value()
        if not text.endswith(" kB"):
            return None
        var bytes = text.as_bytes()
        var kib = parse_u64(String(StringSlice(unsafe_from_utf8=bytes[0 : len(bytes) - 3])))
        if not kib:
            return None
        if kib.value() > UInt64.MAX // 1024:
            return None
        return Optional[UInt64](kib.value() * 1024)

    def _open_fds(self) -> Optional[UInt64]:
        try:
            return Optional[UInt64](UInt64(len(listdir(self.root + "/self/fd"))))
        except e:
            pass
        return None


def write_process(mut out: String, reading: Reading):
    """Appends the four families of `reading`, each with no sample for a figure
    not read."""
    var name = "process_cpu_seconds_total"
    family(out, name, "counter", PROCESS_CPU_SECONDS_TOTAL_HELP)
    if reading.cpu:
        out += name + " " + seconds_parts(reading.cpu.value().secs, reading.cpu.value().nanos) + "\n"
    name = "process_open_fds"
    family(out, name, "gauge", PROCESS_OPEN_FDS_HELP)
    if reading.open_fds:
        out += name + " " + String(reading.open_fds.value()) + "\n"
    name = "process_resident_memory_bytes"
    family(out, name, "gauge", PROCESS_RESIDENT_MEMORY_BYTES_HELP)
    if reading.resident_bytes:
        out += name + " " + String(reading.resident_bytes.value()) + "\n"
    name = "process_start_time_seconds"
    family(out, name, "gauge", PROCESS_START_TIME_SECONDS_HELP)
    if reading.started:
        out += (
            name + " " + seconds_parts(reading.started.value().secs, reading.started.value().nanos) + "\n"
        )
