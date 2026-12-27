# =============================================================================
# loops.mojo: the loops a client of the job service runs over its calls.
#
# The port of `jobs/loops.rs` of the Rust crate js-client, written by hand
# over the calls: waiting for a job to end (`wait_for_terminal`), following
# one of its output streams to its end (`follow_logs`), and submitting with
# retries that cannot make a second job (`submit_retrying`).
#
# They make their calls through `JobCalls`, which `JobClient` conforms to, so
# a test drives them with a fake; and every pause is asked of a `Waiter`, the
# only thing that lets time pass, so nothing here reads a clock or sleeps on
# its own. A wait that can be cancelled asks a `CancelWatch`, once for each
# read of a job that has not ended, and cancels the job (`CancelJob`, once)
# when it says so, without pausing on that round; it then goes on reading until
# the job has ended. The Rust loop takes a future that completes while it
# pauses; a program that must stop a pause early gives a waiter whose pause
# ends when the cancel is requested.
# =============================================================================

from js_proto.service import (
    CancelJobRequest,
    CancelJobResponse,
    GetJobRequest,
    GetJobResponse,
    GetLogsRequest,
    GetLogsResponse,
    GetResultRequest,
    GetResultResponse,
    LogStream,
    SubmitJobRequest,
    SubmitJobResponse,
)

from .error import CODE_RESOURCE_EXHAUSTED, JobError

comptime POLL_EVERY_SECONDS: Int = 2
"""The pause between two reads of a job that has not ended, in seconds."""
comptime FOLLOW_IDLE: Int = 1
"""The pause after a follow answered no data and the stream has not ended, in seconds."""
comptime FOLLOW_BUSY: Int = 5
"""The pause after the server refused a follow because as many as it allows wait already, in seconds."""
comptime FOLLOW_TRIES: Int = 3
"""How many times in a row a follow is sent when its answer is lost, or its connection failed."""
comptime FOLLOW_LOST: Int = 2
"""The pause before a follow whose answer was lost is sent again, in seconds."""
comptime SUBMIT_TRIES: Int = 3
"""How many times a submit with a job id is sent when its answer is lost."""
comptime SUBMIT_PAUSE: Int = 2
"""The pause between two tries of a submit, in seconds."""

# The state numbers of `jobscheduler.v1.JobState` and the result reason that
# tells a job stopped at its wall limit.
comptime _STATE_QUEUED: Int = 1
comptime _STATE_RUNNING: Int = 4
comptime _STATE_SUCCEEDED: Int = 5
comptime _STATE_FAILED: Int = 6
comptime _STATE_CANCELLED: Int = 7
comptime _STATE_LOST: Int = 8
comptime _STATE_FAILED_TO_START: Int = 9
comptime _REASON_WALL_LIMIT: Int = 2


struct Piece(Copyable, Movable):
    """One piece of a stream, in the stream's order: `DATA` (the bytes of the
    stream exactly as the job wrote them, possibly none, in `data`) or `GAP`
    (bytes of the stream that are not in the log store and never will be: the
    `offset` of its first byte and its `length`)."""

    comptime DATA: Int = 1
    comptime GAP: Int = 2

    var kind: Int
    var data: List[UInt8]
    var offset: UInt64
    var length: UInt64

    def __init__(out self, kind: Int, var data: List[UInt8], offset: UInt64, length: UInt64):
        self.kind = kind
        self.data = data^
        self.offset = offset
        self.length = length

    @staticmethod
    def of_data(var data: List[UInt8]) -> Self:
        """Bytes of the stream."""
        return Self(Self.DATA, data^, UInt64(0), UInt64(0))

    @staticmethod
    def of_gap(offset: UInt64, length: UInt64) -> Self:
        """`length` bytes from `offset` that are not in the log store."""
        return Self(Self.GAP, List[UInt8](), offset, length)


trait JobCalls:
    """The calls of the job service the loops make. `JobClient` makes them
    over its connection; a test implements them with a fake that answers from
    a script."""

    def submit_job(
        mut self, request: SubmitJobRequest
    ) raises JobError -> SubmitJobResponse:
        """`SubmitJob`."""
        ...

    def get_job(mut self, request: GetJobRequest) raises JobError -> GetJobResponse:
        """`GetJob`."""
        ...

    def cancel_job(
        mut self, request: CancelJobRequest
    ) raises JobError -> CancelJobResponse:
        """`CancelJob`."""
        ...

    def get_result(
        mut self, request: GetResultRequest
    ) raises JobError -> GetResultResponse:
        """`GetResult`."""
        ...

    def get_logs(mut self, request: GetLogsRequest) raises JobError -> GetLogsResponse:
        """`GetLogs`."""
        ...


trait Waiter:
    """How a loop lets time pass. A loop never sleeps on its own: it asks the
    waiter, so a test hands in one that records the pause and returns at
    once."""

    def wait(mut self, seconds: Int):
        """Returns once `seconds` have passed."""
        ...


trait CancelWatch:
    """Whether the caller wants the job cancelled, asked at each round of
    `wait_for_terminal`."""

    def requested(mut self) -> Bool:
        """Whether a cancel is wanted now."""
        ...


trait LogSink:
    """Where `follow_logs` puts what it reads."""

    def piece(mut self, piece: Piece) raises:
        """Takes one piece of a stream, in order. Raises the reason it cannot,
        which ends the follow with `cannot write the log: <reason>`."""
        ...


@fieldwise_init
struct Outcome(Equatable, ImplicitlyCopyable, Movable, Writable):
    """How an ended job ended. `code` is the exit status `js job wait` gives
    for it. It writes `name()`."""

    var code: Int

    comptime SUCCEEDED = Outcome(0)
    """It exited with code 0."""
    comptime FAILED = Outcome(10)
    """It exited with a nonzero code, or was stopped because it passed its
    memory."""
    comptime CANCELLED = Outcome(11)
    """It was cancelled."""
    comptime TIMED_OUT = Outcome(12)
    """It was stopped at its wall limit."""
    comptime LOST = Outcome(13)
    """Its host lost it and no result exists."""
    comptime FAILED_TO_START = Outcome(14)
    """It did not get to run."""

    def name(self) -> String:
        """The name `js` prints for the end: `succeeded`, `failed`,
        `cancelled`, `timed-out`, `lost` or `failed-to-start`."""
        if self.code == 0:
            return String("succeeded")
        if self.code == 10:
            return String("failed")
        if self.code == 11:
            return String("cancelled")
        if self.code == 12:
            return String("timed-out")
        if self.code == 13:
            return String("lost")
        return String("failed-to-start")

    def meaning(self) -> String:
        """What the help says of the end's exit status."""
        if self.code == 0:
            return String("the job succeeded: it exited with code 0")
        if self.code == 10:
            return String(
                "the job failed: it exited with another code, or was stopped"
                " for its memory"
            )
        if self.code == 11:
            return String("the job was cancelled")
        if self.code == 12:
            return String("the job timed out: it was stopped at its wall limit")
        if self.code == 13:
            return String(
                "the job was lost: its container is gone and no result exists"
            )
        return String("the job failed to start")

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


struct WaitError(Copyable, Movable, Writable):
    """Why `wait_for_terminal` could not say how the job ended: a call failed
    (`CALL`, with the `JobError` in `call`), or a read found the job in a
    state this client does not know (`UNKNOWN_STATE`, with the job id and the
    state's number): one a newer server added, or none. It writes
    `message()`."""

    comptime CALL: Int = 1
    comptime UNKNOWN_STATE: Int = 2

    var kind: Int
    var call: Optional[JobError]
    var job_id: String
    var state: Int

    def __init__(
        out self,
        kind: Int,
        var call: Optional[JobError],
        job_id: String,
        state: Int,
    ):
        self.kind = kind
        self.call = call^
        self.job_id = job_id.copy()
        self.state = state

    @staticmethod
    def call_failed(error: JobError) -> Self:
        """A call failed with `error`."""
        return Self(Self.CALL, Optional[JobError](error.copy()), String(""), 0)

    @staticmethod
    def unknown_state(job_id: String, state: Int) -> Self:
        """The job `job_id` is in state number `state`, which this client does
        not know."""
        return Self(Self.UNKNOWN_STATE, Optional[JobError](), job_id, state)

    def message(self) -> String:
        """The text of the error: the call's, or `job <id> is in a state this
        client does not know (<state>)`."""
        if self.kind == Self.CALL:
            return self.call.value().message()
        return (
            "job "
            + self.job_id
            + " is in a state this client does not know ("
            + String(self.state)
            + ")"
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message())


struct FollowError(Copyable, Movable, Writable):
    """Why `follow_logs` stopped before the stream's end: a call failed
    (`CALL`, with the `JobError` in `call`), or the sink refused a piece
    (`WRITE`, with the sink's reason in `why`). It writes `message()`."""

    comptime CALL: Int = 1
    comptime WRITE: Int = 2

    var kind: Int
    var call: Optional[JobError]
    var why: String

    def __init__(out self, kind: Int, var call: Optional[JobError], why: String):
        self.kind = kind
        self.call = call^
        self.why = why.copy()

    @staticmethod
    def call_failed(error: JobError) -> Self:
        """A call failed with `error`."""
        return Self(Self.CALL, Optional[JobError](error.copy()), String(""))

    @staticmethod
    def write_failed(why: String) -> Self:
        """The sink refused a piece for `why`."""
        return Self(Self.WRITE, Optional[JobError](), why)

    def message(self) -> String:
        """The text of the error: the call's, or `cannot write the log:
        <why>`."""
        if self.kind == Self.CALL:
            return self.call.value().message()
        return "cannot write the log: " + self.why

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message())


# What a read of a job says: live, ended in a state, or a state not known.
comptime _LIVE: Int = 0
comptime _ENDED: Int = 1
comptime _UNKNOWN: Int = 2


def _seen(state: Int) -> Int:
    """Whether the state numbered `state` is live, ended or unknown."""
    if state >= _STATE_QUEUED and state <= _STATE_RUNNING:
        return _LIVE
    if state >= _STATE_SUCCEEDED and state <= _STATE_FAILED_TO_START:
        return _ENDED
    return _UNKNOWN


def _ended(state: Int) -> Outcome:
    """The outcome of the ended state numbered `state` (a failed job is read
    further, for its wall limit)."""
    if state == _STATE_SUCCEEDED:
        return Outcome.SUCCEEDED
    if state == _STATE_CANCELLED:
        return Outcome.CANCELLED
    if state == _STATE_LOST:
        return Outcome.LOST
    if state == _STATE_FAILED_TO_START:
        return Outcome.FAILED_TO_START
    return Outcome.FAILED


def _state_of[C: JobCalls](mut client: C, job_id: String) raises WaitError -> Int:
    """The state number of job `job_id`, 0 when the answer holds no job."""
    var state = 0
    try:
        var read = client.get_job(GetJobRequest(job_id.copy()))
        if read.job:
            state = read.job.value().state.number()
    except error:
        raise WaitError.call_failed(error)
    return state


def _cancel[C: JobCalls](mut client: C, job_id: String) raises WaitError:
    """Sends `CancelJob` for `job_id`."""
    try:
        _ = client.cancel_job(CancelJobRequest(job_id.copy()))
    except error:
        raise WaitError.call_failed(error)


def _failed[C: JobCalls](mut client: C, job_id: String) raises WaitError -> Outcome:
    """How failed job `job_id` failed: its result's reason tells a wall limit
    from the rest."""
    var outcome = Outcome.FAILED
    try:
        var answer = client.get_result(GetResultRequest(job_id.copy()))
        if answer.result and answer.result.value().reason.number() == _REASON_WALL_LIMIT:
            outcome = Outcome.TIMED_OUT
    except error:
        raise WaitError.call_failed(error)
    return outcome


def wait_for_terminal[
    C: JobCalls, W: Waiter, X: CancelWatch
](
    mut client: C, mut waiter: W, job_id: String, mut cancel: X
) raises WaitError -> Outcome:
    """Reads job `job_id` until it has ended, with a pause of two seconds
    asked of `waiter` after each read that finds it live, and says how it
    ended. A failed job's result is read too, to tell a job stopped at its
    wall limit (`TIMED_OUT`) from one that failed otherwise.

    When `cancel` says a cancel is wanted after a read that found the job
    live, the job is cancelled (`CancelJob`, once, with no pause on that
    round) and the loop goes on reading until the job has ended, so the answer
    is how it really ended: cancelled, or another end it reached first.

    Raises a `WaitError`: `CALL` when a call fails (the loop does not retry,
    so the job's end is then unknown), `UNKNOWN_STATE` when a read finds the
    job in a state this client does not know."""
    var cancelled = False
    while True:
        var state = _state_of(client, job_id)
        var seen = _seen(state)
        if seen == _UNKNOWN:
            raise WaitError.unknown_state(job_id, state)
        if seen == _ENDED:
            if state == _STATE_FAILED:
                return _failed(client, job_id)
            return _ended(state)
        if not cancelled and cancel.requested():
            _cancel(client, job_id)
            cancelled = True
        else:
            waiter.wait(POLL_EVERY_SECONDS)


def _emit[S: LogSink](mut sink: S, piece: Piece) raises FollowError:
    """Hands `piece` to `sink`; a sink that refuses ends the follow."""
    try:
        sink.piece(piece)
    except why:
        raise FollowError.write_failed(String(why))


def follow_logs[
    C: JobCalls, W: Waiter, S: LogSink
](
    mut client: C,
    mut waiter: W,
    job_id: String,
    stream: LogStream,
    mut sink: S,
) raises FollowError:
    """Reads `stream` of job `job_id` from its first byte to its end and hands
    each piece to `sink`, in order, each byte once: every `GetLogs` asks the
    server to wait for new bytes (`follow`) and starts at the `next_offset`
    the one before it answered. The loop ends only at `eof`, which the server
    sets once the job has ended and every byte was answered, so bytes still
    unread when the job ends are read before it returns.

    An answer with no data that is not the end is followed by a pause of one
    second asked of `waiter`; a follow the server refuses because too many
    wait (`RESOURCE_EXHAUSTED`) by a pause of five seconds and the same read
    again; and a follow whose answer was lost or whose connection failed (the
    call reads only, so a repeat is safe) by a pause of two seconds and the
    same read again, three times in a row at most.

    Raises a `FollowError`: `CALL` when a call fails otherwise, or is lost
    three times in a row, and `WRITE` when `sink` refuses a piece."""
    var from_offset = UInt64(0)
    var lost = 0
    while True:
        var request = GetLogsRequest(
            job_id.copy(),
            stream,
            Optional[UInt64](from_offset),
            Optional[UInt32](),
            Optional[Bool](True),
            Optional[UInt32](),
        )
        var page = Optional[GetLogsResponse]()
        try:
            page = Optional[GetLogsResponse](client.get_logs(request))
        except error:
            if error.kind == JobError.REJECTED and error.code == CODE_RESOURCE_EXHAUSTED:
                waiter.wait(FOLLOW_BUSY)
                continue
            if lost + 1 < FOLLOW_TRIES and error.again():
                lost += 1
                waiter.wait(FOLLOW_LOST)
                continue
            raise FollowError.call_failed(error)
        lost = 0
        ref answer = page.value()
        for i in range(len(answer.gaps)):
            _emit(sink, Piece.of_gap(answer.gaps[i].offset, answer.gaps[i].length))
        _emit(sink, Piece.of_data(answer.data.copy()))
        if answer.eof:
            return
        if len(answer.data) == 0:
            waiter.wait(FOLLOW_IDLE)
        from_offset = answer.next_offset


def submit_retrying[
    C: JobCalls, W: Waiter
](
    mut client: C, mut waiter: W, request: SubmitJobRequest
) raises JobError -> SubmitJobResponse:
    """Submits `request`, sending it again, up to three times in all with a
    pause of two seconds asked of `waiter` between, while its answer is lost
    (the call may have acted) or its connection failed before it was written.
    Only a request whose spec names its job id is sent again: the service
    answers a repeat of that id from the job the first one made, so the
    retries make one job at most. A request without an id is sent once, since
    the service would mint a new id for each try.

    Raises the last try's failure, or the first one that is not worth another
    try (a refusal, a refused token)."""
    var tries = 1
    if request.spec and request.spec.value().job_id.byte_length() > 0:
        tries = SUBMIT_TRIES
    var tried = 1
    while True:
        try:
            return client.submit_job(request)
        except error:
            if tried < tries and error.again():
                waiter.wait(SUBMIT_PAUSE)
                tried += 1
                continue
            raise error^
