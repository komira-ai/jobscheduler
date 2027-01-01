# =============================================================================
# scripted.mojo: `Services` that answer from a script, for the tests of a
# program built on `run_with`.
#
# `ScriptedClient` answers each call of the job service from a list of
# `Reply`s (a message, or a failure) and keeps every request it was sent;
# `ScriptedServices` hands out scripted clients, pauses that only record how
# long they were asked for, signals from a list, standard input, files and
# random bytes it holds. Nothing here dials, sleeps or reads the host.
# =============================================================================

from std.memory import ArcPointer

from js_client import JobError, JobWire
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
from proto_codec import Serializable, decode_json, decode_proto, encode_proto

from .request import FileSource, RandomSource
from .services import Pause, Services, SignalSource


struct Reply(Copyable, Movable):
    """One scripted answer to a call: the bytes of a message, or a failure."""

    var bytes: List[UInt8]
    var error: Optional[JobError]

    def __init__(out self, var bytes: List[UInt8], var error: Optional[JobError]):
        """A reply of `bytes`, or of `error` when there is one."""
        self.bytes = bytes^
        self.error = error^

    @staticmethod
    def of[M: Serializable & Deinitable](json: String) raises -> Self:
        """The reply holding the message of type `M` that `json` names, in
        proto3 JSON."""
        return Self(encode_proto(decode_json[M](json)), None)

    @staticmethod
    def message[M: Serializable](value: M) raises -> Self:
        """The reply holding `value`."""
        return Self(encode_proto(value), None)

    @staticmethod
    def raw(var bytes: List[UInt8]) -> Self:
        """The reply holding `bytes` as they are."""
        return Self(bytes^, None)

    @staticmethod
    def failure(error: JobError) -> Self:
        """The reply that raises `error`."""
        return Self(List[UInt8](), Optional[JobError](error.copy()))


struct _Book(Movable):
    """What a scripted client was told to answer and what it was asked."""

    var rpcs: List[String]
    var replies: List[List[Reply]]
    var taken: List[Int]
    var calls: List[String]
    var requests: List[List[UInt8]]

    def __init__(out self):
        self.rpcs = List[String]()
        self.replies = List[List[Reply]]()
        self.taken = List[Int]()
        self.calls = List[String]()
        self.requests = List[List[UInt8]]()

    def answer(mut self, rpc: String, request: List[UInt8]) raises JobError -> List[UInt8]:
        self.calls.append(rpc.copy())
        self.requests.append(request.copy())
        for k in range(len(self.rpcs)):
            if self.rpcs[k] != rpc:
                continue
            var at = self.taken[k]
            if at >= len(self.replies[k]):
                at = len(self.replies[k]) - 1
            else:
                self.taken[k] = at + 1
            ref reply = self.replies[k][at]
            if reply.error:
                raise reply.error.value().copy()
            return reply.bytes.copy()
        raise JobError.unreached("no answer is scripted for " + rpc)


struct ScriptedClient(Copyable, JobWire):
    """A client that answers from a script. A call takes the next reply of
    its call's list, and the last one again when the list has run out. A copy
    shares the script and the record of what it was asked."""

    var _book: ArcPointer[_Book]

    def __init__(out self):
        """A client with no script: every call fails as unreached."""
        self._book = ArcPointer[_Book](_Book())

    def script(mut self, rpc: String, var replies: List[Reply]):
        """Sets the replies of the call `rpc` (`GetJob`)."""
        self._book[].rpcs.append(rpc.copy())
        self._book[].replies.append(replies^)
        self._book[].taken.append(0)

    def calls(self) -> List[String]:
        """The name of every call made, in order."""
        return self._book[].calls.copy()

    def count(self, rpc: String) -> Int:
        """How many times the call `rpc` was made."""
        var n = 0
        for k in range(len(self._book[].calls)):
            if self._book[].calls[k] == rpc:
                n += 1
        return n

    def request(self, rpc: String, nth: Int) -> List[UInt8]:
        """The bytes of the `nth` (from 0) request of the call `rpc`; empty
        when there was no such one."""
        var seen = 0
        for k in range(len(self._book[].calls)):
            if self._book[].calls[k] == rpc:
                if seen == nth:
                    return self._book[].requests[k].copy()
                seen += 1
        return List[UInt8]()

    def call(mut self, path: String, request: List[UInt8]) raises JobError -> List[UInt8]:
        """The next scripted reply of the call named by the last word of
        `path`."""
        var rpc = String(path)
        var at = path.rfind("/").or_else(-1)
        if at >= 0:
            rpc = String(path[byte = at + 1 : path.byte_length()])
        return self._book[].answer(rpc, request)

    def _typed[Q: Serializable, A: Serializable & Deinitable](mut self, rpc: String, request: Q) raises JobError -> A:
        var bytes = List[UInt8]()
        try:
            bytes = encode_proto(request)
        except e:
            raise JobError.unreached(String(e))
        var reply = self.call("/jobscheduler.v1.JobService/" + rpc, bytes)
        try:
            return decode_proto[A](reply^)
        except e:
            raise JobError.unreached("cannot decode the reply: " + String(e))

    def submit_job(mut self, request: SubmitJobRequest) raises JobError -> SubmitJobResponse:
        """`SubmitJob`."""
        return self._typed[SubmitJobRequest, SubmitJobResponse]("SubmitJob", request)

    def get_job(mut self, request: GetJobRequest) raises JobError -> GetJobResponse:
        """`GetJob`."""
        return self._typed[GetJobRequest, GetJobResponse]("GetJob", request)

    def cancel_job(mut self, request: CancelJobRequest) raises JobError -> CancelJobResponse:
        """`CancelJob`."""
        return self._typed[CancelJobRequest, CancelJobResponse]("CancelJob", request)

    def get_result(mut self, request: GetResultRequest) raises JobError -> GetResultResponse:
        """`GetResult`."""
        return self._typed[GetResultRequest, GetResultResponse]("GetResult", request)

    def get_logs(mut self, request: GetLogsRequest) raises JobError -> GetLogsResponse:
        """`GetLogs`."""
        return self._typed[GetLogsRequest, GetLogsResponse]("GetLogs", request)


struct RecordingPause(Copyable, Pause):
    """A pause that returns at once and records how many seconds it was asked
    for. A copy shares the record."""

    var asked: ArcPointer[List[Int]]

    def __init__(out self):
        """A pause with nothing asked yet."""
        self.asked = ArcPointer[List[Int]](List[Int]())

    def wait(mut self, seconds: Int):
        """Records `seconds`."""
        self.asked[].append(seconds)


struct ScriptedSignals(SignalSource):
    """Signals from a list: the nth ask answers the nth number, 0 once the
    list has run out."""

    var _script: List[Int]
    var _asked: Int

    def __init__(out self, var script: List[Int]):
        """A source that answers `script`."""
        self._script = script^
        self._asked = 0

    def next(mut self) -> Int:
        """The next number of the script, 0 after the last."""
        var number = 0
        if self._asked < len(self._script):
            number = self._script[self._asked]
        self._asked += 1
        return number


struct ScriptedServices(Services):
    """Services that answer from what they hold. Set the public fields before
    a run; read them after."""

    comptime Client = ScriptedClient
    comptime Paces = RecordingPause
    comptime Source = ScriptedSignals

    # The clients `connect` hands out, in order; one is a copy of the listed one.
    var clients: List[ScriptedClient]
    # How many have been handed out.
    var connected: Int
    # What every `connect` was given, in order.
    var servers: List[String]
    var token_files: List[String]
    var ca_certs: List[Optional[String]]
    # A failure `connect` raises instead of handing out a client.
    var connect_error: Optional[JobError]
    # The pauses handed out, in order.
    var pauses: List[RecordingPause]
    # The numbers `signals` answers, and the reason it fails.
    var signal_script: List[Int]
    var signals_error: Optional[String]
    # What standard input holds, and the reason it cannot be read.
    var stdin: String
    var stdin_error: Optional[String]
    # The files: `paths[k]` holds `texts[k]`.
    var paths: List[String]
    var texts: List[String]
    # The bytes `fill` writes, repeated; and the reason it fails.
    var random: List[UInt8]
    var random_error: Optional[String]

    def __init__(out self):
        """Services with no client, no file, no signal and zero bytes."""
        self.clients = List[ScriptedClient]()
        self.connected = 0
        self.servers = List[String]()
        self.token_files = List[String]()
        self.ca_certs = List[Optional[String]]()
        self.connect_error = None
        self.pauses = List[RecordingPause]()
        self.signal_script = List[Int]()
        self.signals_error = None
        self.stdin = String()
        self.stdin_error = None
        self.paths = List[String]()
        self.texts = List[String]()
        self.random = List[UInt8]()
        self.random_error = None

    def add_file(mut self, path: String, text: String):
        """Makes the file at `path` hold `text`."""
        self.paths.append(path.copy())
        self.texts.append(text.copy())

    def read_text(self, path: String) raises -> String:
        """The text of the file at `path`, or `No such file or directory (os
        error 2)`."""
        for k in range(len(self.paths)):
            if self.paths[k] == path:
                return self.texts[k].copy()
        raise Error("No such file or directory (os error 2)")

    def fill(mut self, mut bytes: List[UInt8]) raises:
        """Writes the random bytes it holds, repeated, or raises the reason
        it was given."""
        if self.random_error:
            raise Error(self.random_error.value())
        for k in range(len(bytes)):
            bytes[k] = UInt8(0)
            if len(self.random) > 0:
                bytes[k] = self.random[k % len(self.random)]

    def connect(
        mut self, server: String, token_file: String, ca_cert: Optional[String]
    ) raises JobError -> ScriptedClient:
        """Records the flags, then raises the failure it holds, or hands out
        the next client (the last one again when they have run out)."""
        self.servers.append(server.copy())
        self.token_files.append(token_file.copy())
        self.ca_certs.append(ca_cert.copy())
        if self.connect_error:
            raise self.connect_error.value().copy()
        if len(self.clients) == 0:
            raise JobError.unreached("no client is scripted")
        var at = self.connected
        if at >= len(self.clients):
            at = len(self.clients) - 1
        self.connected += 1
        return self.clients[at].copy()

    def waiter(mut self) -> RecordingPause:
        """A new recording pause, kept in `pauses`."""
        var pause = RecordingPause()
        self.pauses.append(pause.copy())
        return pause^

    def signals(mut self) raises -> ScriptedSignals:
        """The scripted signals, or raises the reason it was given."""
        if self.signals_error:
            raise Error(self.signals_error.value())
        return ScriptedSignals(self.signal_script.copy())

    def stdin_text(mut self) raises -> String:
        """What standard input holds, or raises the reason it was given."""
        if self.stdin_error:
            raise Error(self.stdin_error.value())
        return self.stdin.copy()
