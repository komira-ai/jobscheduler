# =============================================================================
# commands.mojo: the commands generated from the job service's table: one
# request built from the flags, one call, the answer printed.
#
# The port of `run` and `send` of `crates/js-cli/src/jobs/mod.rs`, for a
# command whose call answers once.
# =============================================================================

from js_job_surface import Command, commands

from .build import Connection, build_request, connection_of
from .convert import failure_of
from .dispatch import answer
from .failure import Failure
from .request import unanswered
from .services import Output, Services, put
from .tree import CommandLine

comptime SERVICE_PATH: StaticString = "/jobscheduler.v1.JobService/"
"""The path every call of the job service starts with."""


def find_command(words: List[String]) -> Optional[Command]:
    """The command of the table whose words are `words`, none when no
    command has them."""
    var table = commands()
    for i in range(len(table)):
        if len(table[i].path) != len(words):
            continue
        var same = True
        for k in range(len(words)):
            if table[i].path[k] != words[k]:
                same = False
        if same:
            return Optional[Command](table[i].copy())
    return None


def mismatch(why: String) -> Failure:
    """The server failure for a table that does not match the job service:
    what was read (`<message>: <why>`) is not what the table says."""
    return Failure.server(
        "the job command table does not match the job service (" + why + "); regenerate it with cargo xtask gen-job-surface"
    )


def find_rpc(rpc: String) -> Optional[Command]:
    """The command whose call is named `rpc`, such as `GetJob`."""
    var table = commands()
    for i in range(len(table)):
        if table[i].rpc == rpc:
            return Optional[Command](table[i].copy())
    return None


def connect_to[Sv: Services](mut services: Sv, connection: Connection) raises Failure -> Sv.Client:
    """A client of the job service for `connection`; a flag it finds unusable
    is a usage failure naming it, a server it cannot reach is `not-sent`."""
    try:
        return services.connect(connection.server, connection.token_file, connection.ca_cert.copy())
    except e:
        raise failure_of(e)


def run_command[
    Sv: Services, O: Output, E: Output
](command: Command, line: CommandLine, mut services: Sv, mut stdout: O, mut err: E) raises Failure -> Int:
    """Makes the call of `command` with the request `line` gives and prints
    the answer on `stdout`, as text lines or, with `--json`, one JSON line.
    Returns 0. A call whose answer was lost says whether it is safe to
    repeat, or names the job to run the command again for."""
    var connection = connection_of(line)
    var built = build_request(command, line, services, err)
    var client = connect_to(services, connection)
    var reply = List[UInt8]()
    try:
        reply = client.call(String(SERVICE_PATH) + command.rpc, built.bytes)
    except e:
        raise unanswered(failure_of(e), command, built.key)
    var text = String()
    try:
        text = answer(command.rpc, reply, line.json)
    except e:
        raise mismatch(String(e))
    try:
        put(stdout, text)
    except e:
        raise Failure.server("cannot write the answer: " + String(e))
    return 0
