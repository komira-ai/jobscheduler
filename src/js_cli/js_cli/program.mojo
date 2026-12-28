# =============================================================================
# program.mojo: the program `js`: its arguments in, its two streams out, its
# exit status.
#
# The port of `crates/js-cli/src/lib.rs`. `run_with` is the whole program over
# what it takes from outside (`Services`) and the two streams it writes;
# `main_program` is that over the real ones, and the only thing `main.mojo`
# calls.
# =============================================================================

from std.sys import argv, exit

from async_rt.reactor.graceful_shutdown import ignore_sigpipe

from .call import run_call
from .commands import find_command, run_command
from .failure import EXIT_OK, Failure, failure_line
from .follow import run_follow
from .run import run_job
from .services import FdOutput, Output, Services, SystemServices, put
from .tree import CommandLine, parse_command_line
from .wait import run_wait


def execute[
    Sv: Services, O: Output, E: Output
](line: CommandLine, mut services: Sv, mut stdout: O, mut err: E) raises Failure -> Int:
    """Runs the command `line` names: `call`, `job wait`, `job follow`,
    `job run`, or a command of the job service's table. Returns its exit
    status."""
    var words = line.words.copy()
    if len(words) == 1 and words[0] == "call":
        return run_call(line, services, stdout, err)
    if len(words) == 2 and words[0] == "job":
        if words[1] == "wait":
            return run_wait(line, services, stdout, err)
        if words[1] == "follow":
            return run_follow(line, services, stdout, err)
        if words[1] == "run":
            return run_job(line, services, stdout, err)
    var command = find_command(words)
    if not command:
        raise Failure.usage("not a command")
    return run_command(command.value(), line, services, stdout, err)


def run_with[
    Sv: Services, O: Output, E: Output
](args: List[String], var stdout: O, var stderr: E, mut services: Sv) -> Int:
    """The program `js` with the arguments `args` (those after its name): it
    writes to `stdout` and `stderr`, takes what is outside it from `services`
    and returns its exit status. The help and the version go to stdout and
    exit 0; a command line clap-style parsing refuses goes to stderr and
    exits 2; a failure is one line on stderr (a JSON object with `--json`)
    and exits with its status."""
    var line: CommandLine
    try:
        line = parse_command_line(args)
    except e:
        try:
            if e.to_stdout():
                put(stdout, e.text)
            else:
                put(stderr, e.text)
        except:
            pass
        return e.exit_status
    var status = EXIT_OK
    try:
        status = execute(line, services, stdout, stderr)
    except failure:
        try:
            put(stderr, failure_line(failure, line.json))
        except:
            pass
        status = failure.exit_status()
    return status


def program_args() -> List[String]:
    """The arguments of the running program, after its name."""
    var args = argv()
    var rest = List[String]()
    for i in range(1, len(args)):
        rest.append(String(args[i]))
    return rest^


def main_program():
    """Runs `js` over the real services and exits with its status."""
    _ = ignore_sigpipe()
    var services = SystemServices()
    exit(run_with(program_args(), FdOutput(1), FdOutput(2), services))
