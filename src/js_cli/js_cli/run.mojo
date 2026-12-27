# =============================================================================
# run.mojo: `js job run`, which submits a job, writes its output as it runs and
# exits with a status that says how it ended.
#
# The port of `crates/js-cli/src/jobs/run.rs`. After the submit (sent again,
# with its id, while its answer is lost) three threads run at once, each with a
# client of its own: one reads the job until it has ended (`wait_for_terminal`),
# one follows its stdout and one its stderr. They share the two output streams
# and the signal source behind one lock (`_Shared`).
#
# A signal is noticed whenever one of the threads asks for a pause, and once
# for each read of the job. The first prints the cancelling line and has the
# next read of the job cancel it, once; the wait goes on until the job has
# ended. The second ends the run: every thread's next call fails at once and
# the status is 128 plus the signal's number. A wait that fails ends the run
# the same way, with status 15, even if the streams are still open. Nothing
# interrupts a call that is in flight; the run ends when it returns.
# =============================================================================

from std.memory import ArcPointer

from atomic_alias import AtomicI64
from fork_join import ForkJoinBody, fork_join
from js_client import (
    CancelWatch,
    JobCalls,
    JobError,
    JobWire,
    LogSink,
    Outcome,
    Piece,
    WaitError,
    Waiter,
    follow_logs,
    submit_retrying,
    wait_for_terminal,
)
from js_proto.service import (
    CancelJobRequest,
    CancelJobResponse,
    GetJobRequest,
    GetJobResponse,
    GetLogsRequest,
    GetLogsResponse,
    GetResultRequest,
    GetResultResponse,
    SubmitJobRequest,
    SubmitJobResponse,
)
from proto_codec import decode_proto
from sync import SpinMutex

from .build import build_request, connection_of
from .commands import connect_to, find_command, mismatch
from .convert import failure_of, follow_failure
from .failure import Failure, failure_line, signal_name
from .follow import log_stream
from .lines import cancelling, ended, gap
from .request import unanswered
from .services import Output, Pause, Services, SignalSource, put, text_bytes
from .tree import CommandLine


struct _Shared[O: Output, E: Output, G: SignalSource](Movable, Deinitable):
    """What the three threads of a run share: the two output streams and the
    signal source behind one lock, the signals seen, and the flag that ends
    the run early."""

    var to_out: Self.O
    var to_err: Self.E
    var source: Self.G
    var lock: SpinMutex
    var stop: AtomicI64
    var cancel_asked: Bool
    var second: Int
    var job: String
    var json: Bool

    def __init__(out self, var to_out: Self.O, var to_err: Self.E, var source: Self.G, job: String, json: Bool):
        self.to_out = to_out^
        self.to_err = to_err^
        self.source = source^
        self.lock = SpinMutex()
        self.stop = AtomicI64(Int64(0))
        self.cancel_asked = False
        self.second = 0
        self.job = job.copy()
        self.json = json

    def stopped(self) -> Bool:
        """Whether the run is to end now."""
        return self.stop.load() != Int64(0)

    def end_now(mut self):
        """Ends the run: every call after this fails at once."""
        _ = self.stop.fetch_add(Int64(1))

    def write_out(mut self, data: List[UInt8]) raises:
        """Writes to the run's stdout, whole, between two other writes."""
        self.lock.lock()
        try:
            self.to_out.write(data)
        finally:
            self.lock.unlock()

    def write_err(mut self, data: List[UInt8]) raises:
        """Writes to the run's stderr, whole, between two other writes."""
        self.lock.lock()
        try:
            self.to_err.write(data)
        finally:
            self.lock.unlock()

    def note(mut self, text: String):
        """Writes `text` to the run's stderr; a write that fails is not
        reported."""
        try:
            self.write_err(text_bytes(text))
        except:
            pass

    def poll(mut self):
        """Takes at most one signal from the source. The first prints the
        cancelling line and asks for the job to be cancelled; the second ends
        the run, and is the one the status names."""
        self.lock.lock()
        var number = self.source.next()
        var first = False
        var last = False
        if number != 0:
            if not self.cancel_asked:
                self.cancel_asked = True
                first = True
            elif self.second == 0:
                self.second = number
                last = True
        self.lock.unlock()
        if first:
            self.note(cancelling(self.job, signal_name(number), self.json))
        if last:
            self.end_now()


def _stopped() -> JobError:
    return JobError.flag_error(String("--run"), String("stopped"))


struct _Guard[C: JobWire, O: Output, E: Output, G: SignalSource](JobCalls, Movable, Deinitable):
    """A client whose every call fails at once once the run has ended, with
    a failure that is not worth another try."""

    var inner: Self.C
    var shared: ArcPointer[_Shared[Self.O, Self.E, Self.G]]

    def __init__(out self, var inner: Self.C, shared: ArcPointer[_Shared[Self.O, Self.E, Self.G]]):
        self.inner = inner^
        self.shared = shared.copy()

    def _live(self) raises JobError:
        if self.shared[].stopped():
            raise _stopped()

    def submit_job(mut self, request: SubmitJobRequest) raises JobError -> SubmitJobResponse:
        self._live()
        return self.inner.submit_job(request)

    def get_job(mut self, request: GetJobRequest) raises JobError -> GetJobResponse:
        self._live()
        return self.inner.get_job(request)

    def cancel_job(mut self, request: CancelJobRequest) raises JobError -> CancelJobResponse:
        self._live()
        return self.inner.cancel_job(request)

    def get_result(mut self, request: GetResultRequest) raises JobError -> GetResultResponse:
        self._live()
        return self.inner.get_result(request)

    def get_logs(mut self, request: GetLogsRequest) raises JobError -> GetLogsResponse:
        self._live()
        return self.inner.get_logs(request)


struct _Pacer[W: Pause, O: Output, E: Output, G: SignalSource](Waiter, Movable, Deinitable):
    """A pause that looks for a signal first."""

    var inner: Self.W
    var shared: ArcPointer[_Shared[Self.O, Self.E, Self.G]]

    def __init__(out self, var inner: Self.W, shared: ArcPointer[_Shared[Self.O, Self.E, Self.G]]):
        self.inner = inner^
        self.shared = shared.copy()

    def wait(mut self, seconds: Int):
        self.shared[].poll()
        self.inner.wait(seconds)


struct _Cancel[O: Output, E: Output, G: SignalSource](CancelWatch, Movable, Deinitable):
    """Asks for a cancel once a first signal has been seen."""

    var shared: ArcPointer[_Shared[Self.O, Self.E, Self.G]]

    def __init__(out self, shared: ArcPointer[_Shared[Self.O, Self.E, Self.G]]):
        self.shared = shared.copy()

    def requested(mut self) -> Bool:
        self.shared[].poll()
        return self.shared[].cancel_asked


struct _RunSink[O: Output, E: Output, G: SignalSource](LogSink, Movable, Deinitable):
    """Where a followed stream goes: its bytes to js's stdout or, when
    `to_err`, to its stderr; its gaps, as lines, to stderr."""

    var shared: ArcPointer[_Shared[Self.O, Self.E, Self.G]]
    var stream: String
    var to_err: Bool

    def __init__(out self, shared: ArcPointer[_Shared[Self.O, Self.E, Self.G]], stream: String, to_err: Bool):
        self.shared = shared.copy()
        self.stream = stream.copy()
        self.to_err = to_err

    def piece(mut self, piece: Piece) raises:
        if self.shared[].stopped():
            raise Error("the run has ended")
        if piece.kind == Piece.DATA:
            if self.to_err:
                self.shared[].write_err(piece.data)
            else:
                self.shared[].write_out(piece.data)
        else:
            self.shared[].write_err(
                text_bytes(gap(self.stream, piece.offset, piece.length, self.shared[].json))
            )


struct _WaitRole[C: JobWire, W: Pause, O: Output, E: Output, G: SignalSource](Movable, Deinitable):
    """The thread that reads the job until it has ended."""

    var client: _Guard[Self.C, Self.O, Self.E, Self.G]
    var waiter: _Pacer[Self.W, Self.O, Self.E, Self.G]
    var cancel: _Cancel[Self.O, Self.E, Self.G]
    var job: String
    var shared: ArcPointer[_Shared[Self.O, Self.E, Self.G]]
    var outcome: Optional[Outcome]
    var failure: Optional[WaitError]

    def __init__(
        out self,
        var client: _Guard[Self.C, Self.O, Self.E, Self.G],
        var waiter: _Pacer[Self.W, Self.O, Self.E, Self.G],
        var cancel: _Cancel[Self.O, Self.E, Self.G],
        job: String,
        shared: ArcPointer[_Shared[Self.O, Self.E, Self.G]],
    ):
        self.client = client^
        self.waiter = waiter^
        self.cancel = cancel^
        self.job = job.copy()
        self.shared = shared.copy()
        self.outcome = None
        self.failure = None

    def run(mut self):
        """Reads the job to its end. A failure ends the whole run."""
        try:
            self.outcome = Optional[Outcome](
                wait_for_terminal(self.client, self.waiter, self.job, self.cancel)
            )
        except e:
            self.failure = Optional[WaitError](e^)
            self.shared[].end_now()


struct _FollowRole[C: JobWire, W: Pause, O: Output, E: Output, G: SignalSource](Movable, Deinitable):
    """The thread that follows one stream of the job."""

    var client: _Guard[Self.C, Self.O, Self.E, Self.G]
    var waiter: _Pacer[Self.W, Self.O, Self.E, Self.G]
    var sink: _RunSink[Self.O, Self.E, Self.G]
    var job: String
    var name: String
    var shared: ArcPointer[_Shared[Self.O, Self.E, Self.G]]

    def __init__(
        out self,
        var client: _Guard[Self.C, Self.O, Self.E, Self.G],
        var waiter: _Pacer[Self.W, Self.O, Self.E, Self.G],
        var sink: _RunSink[Self.O, Self.E, Self.G],
        job: String,
        name: String,
        shared: ArcPointer[_Shared[Self.O, Self.E, Self.G]],
    ):
        self.client = client^
        self.waiter = waiter^
        self.sink = sink^
        self.job = job.copy()
        self.name = name.copy()
        self.shared = shared.copy()

    def run(mut self):
        """Follows the stream to its end. A stream that cannot be followed is
        said on stderr and changes nothing else, unless the run has ended."""
        try:
            follow_logs(self.client, self.waiter, self.job, log_stream(self.name), self.sink)
        except e:
            if self.shared[].stopped():
                return
            var failure = Failure.server(
                "cannot follow the " + self.name + " of job " + self.job + ": " + follow_failure(e).message()
            )
            self.shared[].note(failure_line(failure, self.shared[].json))


struct _Trio[C: JobWire, W: Pause, O: Output, E: Output, G: SignalSource](ForkJoinBody):
    """The body of the run: thread 0 waits, threads 1 and 2 follow."""

    var waits: ArcPointer[_WaitRole[Self.C, Self.W, Self.O, Self.E, Self.G]]
    var stdout: ArcPointer[_FollowRole[Self.C, Self.W, Self.O, Self.E, Self.G]]
    var stderr: ArcPointer[_FollowRole[Self.C, Self.W, Self.O, Self.E, Self.G]]

    def __init__(
        out self,
        waits: ArcPointer[_WaitRole[Self.C, Self.W, Self.O, Self.E, Self.G]],
        stdout: ArcPointer[_FollowRole[Self.C, Self.W, Self.O, Self.E, Self.G]],
        stderr: ArcPointer[_FollowRole[Self.C, Self.W, Self.O, Self.E, Self.G]],
    ):
        self.waits = waits.copy()
        self.stdout = stdout.copy()
        self.stderr = stderr.copy()

    def run(self, tid: Int) raises:
        if tid == 0:
            self.waits[].run()
        elif tid == 1:
            self.stdout[].run()
        else:
            self.stderr[].run()


def run_job[
    Sv: Services, O: Output, E: Output
](line: CommandLine, mut services: Sv, mut stdout: O, mut err: E) raises Failure -> Int:
    """`js job run`: submits the job the flags of `job submit` describe,
    writes its stdout to `stdout` and its stderr to `err` as it writes them, and
    prints `job <id> <end>` on `err` once both are written to their end.
    Returns the exit status of the end.

    The submit names its job id (`--id`, or one drawn and printed on `err`
    first), so it is sent again, up to three times in all, while its answer is
    lost, and makes one job at most. A failed submit is a failure as for `js
    job submit`; a wait that fails is `undetermined`; a second signal ends
    the run with status 128 plus its number. A stream that cannot be followed
    is said on `err` and does not change the status."""
    var words = List[String]()
    words.append("job")
    words.append("submit")
    var found = find_command(words)
    if not found:
        raise Failure.server("the job command table has no submit")
    var submit = found.value().copy()
    var connection = connection_of(line)
    var built = build_request(submit, line, services, err)
    var request: SubmitJobRequest
    try:
        request = decode_proto[SubmitJobRequest](built.bytes.copy())
    except e:
        raise mismatch("jobscheduler.v1.SubmitJobRequest: " + String(e))
    var job = String()
    if request.spec:
        job = request.spec.value().job_id.copy()
    var source: Sv.Source
    try:
        source = services.signals()
    except e:
        raise Failure.server("cannot watch for signals: " + String(e))
    var control = connect_to(services, connection)
    var pause = services.waiter()
    try:
        _ = submit_retrying(control, pause, request)
    except e:
        raise unanswered(failure_of(e), submit, built.key)
    var from_stdout = connect_to(services, connection)
    var from_stderr = connect_to(services, connection)
    var shared = ArcPointer[_Shared[O, E, Sv.Source]](
        _Shared[O, E, Sv.Source](stdout.copy(), err.copy(), source^, job, line.json)
    )
    var waits = ArcPointer[_WaitRole[Sv.Client, Sv.Paces, O, E, Sv.Source]](
        _WaitRole[Sv.Client, Sv.Paces, O, E, Sv.Source](
            _Guard[Sv.Client, O, E, Sv.Source](control^, shared),
            _Pacer[Sv.Paces, O, E, Sv.Source](pause^, shared),
            _Cancel[O, E, Sv.Source](shared),
            job,
            shared,
        )
    )
    var follow_out = ArcPointer[_FollowRole[Sv.Client, Sv.Paces, O, E, Sv.Source]](
        _FollowRole[Sv.Client, Sv.Paces, O, E, Sv.Source](
            _Guard[Sv.Client, O, E, Sv.Source](from_stdout^, shared),
            _Pacer[Sv.Paces, O, E, Sv.Source](services.waiter(), shared),
            _RunSink[O, E, Sv.Source](shared, "stdout", False),
            job,
            "stdout",
            shared,
        )
    )
    var follow_err = ArcPointer[_FollowRole[Sv.Client, Sv.Paces, O, E, Sv.Source]](
        _FollowRole[Sv.Client, Sv.Paces, O, E, Sv.Source](
            _Guard[Sv.Client, O, E, Sv.Source](from_stderr^, shared),
            _Pacer[Sv.Paces, O, E, Sv.Source](services.waiter(), shared),
            _RunSink[O, E, Sv.Source](shared, "stderr", True),
            job,
            "stderr",
            shared,
        )
    )
    var trio = _Trio[Sv.Client, Sv.Paces, O, E, Sv.Source](waits, follow_out, follow_err)
    try:
        fork_join(trio, 3)
    except e:
        raise Failure.server("cannot run the job's readers: " + String(e))
    if shared[].second != 0:
        raise Failure.abandoned(shared[].second, job)
    if waits[].failure:
        raise Failure.undetermined(
            "cannot tell how job " + job + " ended: " + waits[].failure.value().message()
        )
    var outcome = waits[].outcome.value()
    try:
        put(err, ended(job, outcome.name(), line.json))
    except:
        pass
    return outcome.code
