# =============================================================================
# program.mojo: the program `js-watch` over the real process: its arguments, its
# two streams, the sleep between ticks, its exit status. `main.mojo` calls
# `main_program` and nothing else.
# =============================================================================

from std.sys import argv, exit

from grpc import sleep_backoff_ms

from .client import survive_closed_pipes
from .cli import run_with
from .output import FdOutput, Sleeper


struct ThreadSleeper(Sleeper):
    """The real wait: the thread sleeps."""

    def __init__(out self):
        """A sleeper that sleeps."""
        pass

    def sleep(mut self, ns: UInt64):
        """Sleeps `ns` nanoseconds, to the millisecond above."""
        sleep_backoff_ms(Int((ns + 999_999) // 1_000_000))


def program_args() -> List[String]:
    """The arguments of the running program, after its name."""
    var args = argv()
    var rest = List[String]()
    for i in range(1, len(args)):
        rest.append(String(args[i]))
    return rest^


def main_program():
    """Runs `js-watch` over the process's arguments and standard streams and
    exits with its status."""
    survive_closed_pipes()
    var sleeper = ThreadSleeper()
    exit(run_with(program_args(), FdOutput(1), FdOutput(2), sleeper))
