# =============================================================================
# wait.mojo: `js job wait`, which reads a job until it has ended and exits
# with a status that says how it ended.
#
# The port of `crates/js-cli/src/jobs/wait.rs`.
# =============================================================================

from js_client import CancelWatch, Outcome, wait_for_terminal

from .build import connection_of, last_value
from .commands import connect_to
from .failure import Failure
from .lines import ended
from .services import Output, Services, put
from .tree import CommandLine


struct NeverCancel(CancelWatch):
    """A cancel watch that never asks for a cancel: `job wait` only reads."""

    def __init__(out self):
        """A watch that never asks."""
        pass

    def requested(mut self) -> Bool:
        """Never."""
        return False


def run_wait[
    Sv: Services, O: Output, E: Output
](line: CommandLine, mut services: Sv, mut stdout: O, mut err: E) raises Failure -> Int:
    """`js job wait --job-id <id>`: reads the job until it has ended and
    prints `job <id> <end>` on `stdout` (a JSON object with `--json`). Returns
    the exit status of the end. A read that fails, or a job in a state this
    program does not know, is `undetermined`: the job's end is not told."""
    var connection = connection_of(line)
    var job = last_value(line, "job-id")
    var client = connect_to(services, connection)
    var waiter = services.waiter()
    var never = NeverCancel()
    var outcome = Outcome.SUCCEEDED
    try:
        outcome = wait_for_terminal(client, waiter, job, never)
    except e:
        raise Failure.undetermined("cannot tell how job " + job + " ended: " + e.message())
    try:
        put(stdout, ended(job, outcome.name(), line.json))
    except:
        pass
    return outcome.code
