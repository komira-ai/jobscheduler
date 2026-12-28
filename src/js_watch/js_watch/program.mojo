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


trait MillisecondSleep(Copyable, Movable, Deinitable):
    """The call that makes the thread wait, in whole milliseconds."""

    def sleep_ms(mut self, ms: Int):
        """Waits `ms` milliseconds."""
        ...


struct ThreadMillis(Copyable, MillisecondSleep, Movable):
    """The real call: the thread sleeps."""

    def __init__(out self):
        """A backend that sleeps."""
        pass

    def sleep_ms(mut self, ms: Int):
        """Sleeps `ms` milliseconds."""
        sleep_backoff_ms(ms)


def wait_millis(ns: UInt64) -> Int:
    """The milliseconds that cover `ns` nanoseconds: `ns` rounded up."""
    return Int((ns + 999_999) // 1_000_000)


def sleep_through[B: MillisecondSleep](mut backend: B, ns: UInt64):
    """Asks `backend` to wait the milliseconds that cover `ns` nanoseconds."""
    backend.sleep_ms(wait_millis(ns))


struct ThreadSleeper[B: MillisecondSleep = ThreadMillis](Sleeper):
    """The wait between ticks: `ns` asked of the backend `B` in milliseconds.
    The program's backend is `ThreadMillis`, which sleeps."""

    var backend: Self.B
    """The call that waits."""

    def __init__(out self, var backend: Self.B):
        """A sleeper that waits through `backend`."""
        self.backend = backend^

    def sleep(mut self, ns: UInt64):
        """Waits `ns` nanoseconds, to the millisecond above."""
        sleep_through(self.backend, ns)


def program_args_from(argv: List[String]) -> List[String]:
    """The arguments after the program name, from the whole argv."""
    var rest = List[String]()
    for i in range(1, len(argv)):
        rest.append(argv[i])
    return rest^


def program_args() -> List[String]:
    """The arguments of the running program, after its name."""
    var args = argv()
    var all = List[String]()
    for i in range(len(args)):
        all.append(String(args[i]))
    return program_args_from(all)


def main_program():
    """Runs `js-watch` over the process's arguments and standard streams and
    exits with its status."""
    survive_closed_pipes()
    var sleeper = ThreadSleeper(ThreadMillis())
    exit(run_with(program_args(), FdOutput(1), FdOutput(2), sleeper))
