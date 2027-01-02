# =============================================================================
# file_clock.mojo: a wall clock ahead of the system's by what a file says.
#
# The job-service suite moves the service's clock (`JobHarness.advance`): a
# retention window passing, a retry's backoff running out. Over the wire the
# service is another process, so its clock is moved through a file: the test
# build of the program (`clocked/main.mojo`) reads time from a `FileClock`,
# whose reading is the Unix epoch's, as the program's own clock gives it, plus
# the nanoseconds the file holds. The test writes a larger number to the file
# (`advance_file`) and every later reading, in the program and in the test's
# own job tables over the same database, is that much later. Nothing sleeps.
#
# The file holds one decimal number. A file that is missing or does not hold a
# number reads as 0: the test writes the file before it starts the program.
# =============================================================================

from std.pathlib import Path

from clock import Clock, now_unix_us

comptime CLOCK_FLAG = "--test-clock-file"
"""The first argument of the test build: the file its clock reads, as
`--test-clock-file=<path>`."""


def _offset(path: String) -> UInt64:
    """The number the file at `path` holds; 0 when it holds none."""
    try:
        var text = String(Path(path).read_text().strip())
        return UInt64(atol(text))
    except:
        return 0


struct FileClock(Clock, Copyable, Movable):
    """The Unix epoch's nanoseconds, as whole microseconds, plus the offset
    the file at `path` holds when read."""

    var path: String
    """The file of the offset."""

    def __init__(out self, path: String):
        """The clock of the offset file `path`."""
        self.path = path.copy()

    def now_ns(self) -> UInt64:
        """The system's wall clock plus the offset the file holds now."""
        var micros = now_unix_us()
        var nanos = UInt64(0)
        if micros > 0:
            nanos = UInt64(micros) * UInt64(1000)
        return nanos + _offset(self.path)


def advance_file(path: String, by_ns: UInt64) raises:
    """Moves every `FileClock` of `path` forward by `by_ns`: the file then
    holds its offset plus `by_ns`."""
    Path(path).write_text(String(_offset(path) + by_ns))


def clock_args(args: List[String]) raises -> Tuple[String, List[String]]:
    """The offset file the first of `args` names (`--test-clock-file=<path>`)
    and the arguments after it, which are the program's. Raises when the first
    argument is not that flag with a path."""
    var prefix = String(CLOCK_FLAG) + "="
    if len(args) == 0 or not args[0].startswith(prefix):
        raise Error("the test build's first argument is " + prefix + "<path>")
    var path = String(args[0][byte = prefix.byte_length() :])
    if path.byte_length() == 0:
        raise Error("the test build's first argument is " + prefix + "<path>")
    var rest = List[String]()
    for i in range(1, len(args)):
        rest.append(args[i].copy())
    return (path^, rest^)
