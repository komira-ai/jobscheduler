# =============================================================================
# follow.mojo: `js job follow`, which writes a job's output as the job writes
# it, until the job has ended and every byte is written.
#
# The port of `crates/js-cli/src/jobs/follow.rs`.
# =============================================================================

from js_client import LogSink, Piece, follow_logs
from js_proto.service import LogStream

from .build import connection_of, last_value
from .commands import connect_to
from .convert import follow_failure
from .failure import Failure
from .lines import gap
from .services import Output, Services, put
from .tree import CommandLine


struct PutSink[D: Output, N: Output](LogSink):
    """Where a followed stream goes: its bytes to `data`, unchanged, and a
    line for each gap (bytes the log store does not hold) to `notes`."""

    var data: Self.D
    var notes: Self.N
    var stream: String
    var json: Bool

    def __init__(out self, var data: Self.D, var notes: Self.N, stream: String, json: Bool):
        """A sink that writes the bytes of the stream named `stream` to
        `data` and its gaps to `notes`, as JSON lines when `json`."""
        self.data = data^
        self.notes = notes^
        self.stream = stream.copy()
        self.json = json

    def piece(mut self, piece: Piece) raises:
        """Writes the piece: the bytes of a `DATA`, the line of a `GAP`."""
        if piece.kind == Piece.DATA:
            self.data.write(piece.data)
        else:
            put(self.notes, gap(self.stream, piece.offset, piece.length, self.json))


def log_stream(name: String) -> LogStream:
    """The stream `name` (`stdout` or `stderr`) names."""
    if name == "stderr":
        return LogStream(LogStream.LOG_STREAM_STDERR)
    return LogStream(LogStream.LOG_STREAM_STDOUT)


def run_follow[
    Sv: Services, O: Output, E: Output
](line: CommandLine, mut services: Sv, mut stdout: O, mut err: E) raises Failure -> Int:
    """`js job follow --job-id <id> [--stream stdout|stderr]`: writes the
    stream's bytes on `stdout`, whichever stream it is, and a line on `err` for
    each gap. Returns 0 at the end of the stream."""
    var connection = connection_of(line)
    var job = last_value(line, "job-id")
    var name = last_value(line, "stream")
    var client = connect_to(services, connection)
    var waiter = services.waiter()
    var sink = PutSink[O, E](stdout.copy(), err.copy(), name, line.json)
    try:
        follow_logs(client, waiter, job, log_stream(name), sink)
    except e:
        raise follow_failure(e)
    return 0
