# =============================================================================
# program.mojo: the program `js-bundle`: its arguments in, its two streams out, its exit status.
#
# The port of crates/js-bundle-cli/src/lib.rs. `run_with` is the whole program over what it takes from outside
# (`Services`) and the two streams it writes; `main_program` is that over the real ones, and the only thing
# `main.mojo` calls.
# =============================================================================

from std.sys import argv, exit

from async_rt.reactor.graceful_shutdown import ignore_sigpipe

from .command import INSPECT, PACK, PUSH, VERIFY, Command, parse_command
from .error import BundleError
from .inspect import run_inspect
from .pack import run_pack
from .push import run_push
from .services import FdOutput, Output, Services, SystemServices, put
from .verify import run_verify


def execute[Sv: Services, O: Output](command: Command, mut services: Sv, mut stdout: O) raises BundleError:
    """Runs one command, writing its results to `stdout`."""
    if command.verb == PACK:
        run_pack(command.pack, stdout)
    elif command.verb == INSPECT:
        run_inspect(command.layout, stdout)
    elif command.verb == VERIFY:
        run_verify(command.verify.value(), stdout)
    else:
        run_push(command.push.value(), services, stdout)


def run_with[
    Sv: Services, O: Output, E: Output
](args: List[String], var stdout: O, var stderr: E, mut services: Sv) -> Int:
    """The program `js-bundle` with the arguments `args` (those after its name): it writes to `stdout` and `stderr`,
    takes what is outside it from `services` and returns its exit status. The help and the version go to stdout and
    exit 0; a command line clap-style parsing refuses goes to stderr and exits 2; a failure is one `js-bundle: ` line
    on stderr and exits 1. A stream that cannot be written does not change the status."""
    var command: Command
    try:
        command = parse_command(args)
    except early:
        try:
            if early.to_stdout:
                put(stdout, early.text)
            else:
                put(stderr, early.text)
        except:
            pass
        return early.status
    try:
        execute(command, services, stdout)
    except failure:
        try:
            put(stderr, "js-bundle: " + failure.text + "\n")
        except:
            pass
        return 1
    return 0


def arguments_after_name(argv: List[String]) -> List[String]:
    """The arguments of a command line `argv` (the program's name first): all but the first."""
    var rest = List[String]()
    for i in range(1, len(argv)):
        rest.append(argv[i].copy())
    return rest^


def program_args() -> List[String]:
    """The arguments of the running program, after its name."""
    var args = argv()
    var all = List[String]()
    for i in range(len(args)):
        all.append(String(args[i]))
    return arguments_after_name(all)


def main_program():
    """Runs `js-bundle` over the real services and exits with its status."""
    _ = ignore_sigpipe()
    var services = SystemServices()
    exit(run_with(program_args(), FdOutput(1), FdOutput(2), services))
