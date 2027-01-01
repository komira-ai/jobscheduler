# =============================================================================
# verb.mojo: `js-lease-server update-hook`: the verb as the process runs it, from
# the command line to the last line of standard output and the exit status.
#
# Ports `VERB`, `Host`, `Refusal`, `step_of`, `is_verb` and `run` of
# crates/js-lease-server/src/update_hook/mod.rs. The updater runs one step per
# process and reads two things: the exit status and the last line of standard
# output, a JSON object (`Report`). Exit 0 is success, 1 failure, 75 deferred
# and 76 halt. The verb is answered before the server's flags are parsed and
# before any listener or signal handler.
#
# THE ENTRY POINT of the server program: when `is_verb(args)` (the second word
# of the command line is `update-hook`), the program calls `run_machine(args)`
# before it reads a flag, and exits with the status it returns:
#
#     if is_verb(args):
#         exit(run_machine(args))
#
# `args` is the whole command line, the program's name first. `run` is the same
# over any `StepHost` and any two outputs (a test's steps and strings).
#
# Differences from the Rust code:
# - the streams are `Output`s (`put` cannot fail: a closed standard output
#   cannot be reported anywhere, and the status still is), and the host is a
#   `StepHost` where Rust takes a `&dyn Fn`;
# - `run` returns the exit status as an `Int`;
# - the declaration's path is a parameter of `run_machine` (default
#   `DECLARATION_PATH`), so a test never reads the host's.
# =============================================================================

from hostkeeper_hook import CommandRunner, Outcome, StatFn
from libc.fd_write_all import write_all_fd

from .args import Invocation, quoted
from .declaration import DECLARATION_PATH
from .done import Done
from .machine import HostStat, Machine, SystemRunner
from .params import STAGED_RELEASE_KEY, Params
from .paths import same_path
from .reason import Reason, Report

comptime VERB = "update-hook"
"""The first argument that selects the verb."""


trait Output(Deinitable, Movable):
    """Where a stream of the process goes."""

    def put(mut self, text: String):
        """Writes `text`; a stream that cannot be written is not reported."""
        ...


struct StringOutput(Movable, Output):
    """An output kept in a string, for a test."""

    var text: String
    """Everything written so far."""

    def __init__(out self):
        self.text = String()

    def put(mut self, text: String):
        """Keeps `text`."""
        self.text += text


struct FdOutput(Movable, Output):
    """An output on a file descriptor (1 for standard output, 2 for standard
    error)."""

    var fd: Int32
    """The descriptor."""

    def __init__(out self, fd: Int32):
        self.fd = fd

    def put(mut self, text: String):
        """Writes all of `text`; a closed stream is not reported."""
        try:
            _ = write_all_fd(self.fd, Span(text.as_bytes()), "js-lease-server")
        except:
            pass


trait StepHost:
    """What the verb takes from the machine it runs on: the body of the
    steps."""

    def step(mut self, invocation: Invocation, params: Params) -> Done:
        """Runs the step `invocation` names, with the params already read."""
        ...


struct MachineHost[R: CommandRunner & Copyable, S: StatFn & Copyable](
    Movable, StepHost
):
    """This machine's steps: the real ports, over the declaration the updater
    installed."""

    var machine: Machine[Self.R, Self.S]
    """The seams of the machine."""

    def __init__(out self, var machine: Machine[Self.R, Self.S]):
        self.machine = machine^

    def step(mut self, invocation: Invocation, params: Params) -> Done:
        """Runs the step on this machine."""
        return self.machine.run_step(invocation, params)


struct Refusal(Copyable, Movable, Writable):
    """Why no step ran."""

    var reason: Reason
    """`BAD_ARGS` for a command line or an artifact, `BAD_PARAMS` for the
    params file."""
    var message: String
    """The words."""

    def __init__(out self, reason: Reason, var message: String):
        self.reason = reason
        self.message = message^

    def done(self) -> Done:
        """The failure the updater is told of: nothing was done, so nothing is
        irreversible."""
        return Done.failure(self.reason, self.message.copy())

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


def _step_of[
    H: StepHost
](args: List[String], mut host: H) raises Refusal -> Done:
    """Reads the command line and the params file and runs the step they
    name."""
    var rest = List[String]()
    for i in range(2, len(args)):
        rest.append(args[i])
    var invocation: Invocation
    try:
        invocation = Invocation.parse(rest)
    except e:
        raise Refusal(Reason.BAD_ARGS, String(e))
    var params: Params
    try:
        params = Params.read(invocation.params)
    except e:
        raise Refusal(Reason.BAD_PARAMS, String(e))
    params.with_flags(invocation.flags)
    # `prepare` is given the staged tree twice, by argument and by the table;
    # they must agree.
    if invocation.artifact and not same_path(
        invocation.artifact.value(), params.staged_release
    ):
        raise Refusal(
            Reason.BAD_ARGS,
            "the artifact "
            + quoted(invocation.artifact.value())
            + " is not the staged release "
            + String(STAGED_RELEASE_KEY)
            + " names ("
            + quoted(params.staged_release)
            + ")",
        )
    return host.step(invocation, params)


def is_verb(args: List[String]) -> Bool:
    """Whether `args` (the program name first) select the verb."""
    return len(args) > 1 and args[1] == VERB


def run[
    O: Output, E: Output, H: StepHost
](args: List[String], mut out: O, mut err: E, mut host: H) -> Int:
    """Runs the verb on `args` (the program name and the verb first): the last
    line goes to `out`, the words for a person to `err`. Returns the exit
    status."""
    var done: Done
    try:
        done = _step_of(args, host)
    except refusal:
        err.put("js-lease-server update-hook: " + String(refusal) + "\n")
        done = refusal.done()
    out.put(done.report.to_line() + "\n")
    return done.outcome.code()


def run_machine(args: List[String], declaration: String = DECLARATION_PATH) -> Int:
    """Runs the verb on `args` over this machine's ports and the declaration
    at `declaration`, writing to standard output and standard error. Returns the
    exit status the process is to end with. This is what the server program
    calls when `is_verb(args)`."""
    var out = FdOutput(1)
    var err = FdOutput(2)
    var host = MachineHost(
        Machine(declaration.copy(), HostStat(), SystemRunner())
    )
    return run(args, out, err, host)
