# =============================================================================
# call.mojo: `js call`, one call of the job service named in full, its request
# the JSON of a file, sent as read, its answer printed as one JSON line.
#
# The port of `crates/js-cli/src/jobs/call.rs`.
# =============================================================================

from js_job_surface import Command
from js_types import debug_quoted

from .build import connection_of, request_text
from .commands import SERVICE_PATH, connect_to, find_rpc, mismatch
from .convert import failure_of
from .dispatch import answer, request_bytes
from .failure import Failure
from .request import RetryKey, not_a_message, unanswered
from .services import Output, Services, put
from .tree import CommandLine

comptime _SERVICE_NAME: StaticString = "jobscheduler.v1.JobService/"


def called(name: String) raises Failure -> Command:
    """The command of the job service's call `name`
    (`jobscheduler.v1.JobService/GetJob`); a name that is not one of its
    calls is a usage failure."""
    var prefix = String(_SERVICE_NAME)
    if name.startswith(prefix):
        var found = find_rpc(String(name[byte = prefix.byte_length() : name.byte_length()]))
        if found:
            return found.value().copy()
    raise Failure.usage(
        debug_quoted(name)
        + " is not a call of the job service: name one as PACKAGE.SERVICE/METHOD, such as"
        " jobscheduler.v1.JobService/GetJob"
    )


def run_call[
    Sv: Services, O: Output, E: Output
](line: CommandLine, mut services: Sv, mut stdout: O, mut err: E) raises Failure -> Int:
    """`js call`: the call `line` names, with the request of the file
    `--request` names (`-` for standard input) sent as read, its answer
    printed on `stdout` as one JSON line whatever `--json` says. The name is
    checked before the connection. Returns 0."""
    var command = called(line.method.value().copy())
    var connection = connection_of(line)
    if not line.request:
        raise Failure.flag("--request", "is required")
    var path = line.request.value().copy()
    var text = request_text(path, services)
    var bytes = List[UInt8]()
    try:
        bytes = request_bytes(command.rpc, text)
    except e:
        raise not_a_message(path, command.request, String(e))
    var client = connect_to(services, connection)
    var reply = List[UInt8]()
    try:
        reply = client.call(String(SERVICE_PATH) + command.rpc, bytes)
    except e:
        raise unanswered(failure_of(e), command, Optional[RetryKey]())
    var printed = String()
    try:
        printed = answer(command.rpc, reply, True)
    except e:
        raise mismatch(String(e))
    try:
        put(stdout, printed)
    except e:
        raise Failure.server("cannot write the answer: " + String(e))
    return 0
