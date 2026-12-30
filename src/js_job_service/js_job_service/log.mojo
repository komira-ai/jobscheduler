# =============================================================================
# js_job_service/log.mojo -- the line each call of the job service writes
# =============================================================================
#
# The port of `logged`, `line`, `Target` and `QUIET_CALLS` of crates/js-lease-
# server/src/job_api/mod.rs, and of the `tracing::warn!` lines of the job
# service's groups. A call writes one line, `job service call`: the method
# (`call`), the client (`client`) and its role (`role`), the job or host the
# request names (`target`; `job` holds the job alone), the outcome (`outcome`:
# `ok`, `denied`, `not-found`, `refused` or `failed`) and the gRPC code
# (`code`, as tonic's `Debug` writes it: `Ok`, `NotFound`, ...). It is the
# audit line of the calls that change state. The line is at info, except for a
# read call or a `SubmitJob` that answered, and a call of any kind answered
# `not-found`: that line is at debug. No line holds a token or its digest.
#
# Differences from the Rust code:
#
#   - There is no global subscriber: a `CallLog` is a handle the service
#     holds, and its copies share one list of lines, as js_jobs' `LogSink`
#     does. A log made by `CallLog()` writes the lines of info and above to
#     stderr; one made by `CallLog.capturing()` also keeps every line,
#     debug included, for `lines()` (a test reads them back).
#   - A line is `<LEVEL> <message>` and then ` <name>=<value>` for each field,
#     in the order given, as tracing's `fmt` writes them.
# =============================================================================

from std.memory import ArcPointer
from std.sys import stderr

from connect import (
    GRPC_STATUS_ABORTED,
    GRPC_STATUS_ALREADY_EXISTS,
    GRPC_STATUS_CANCELLED,
    GRPC_STATUS_DATA_LOSS,
    GRPC_STATUS_DEADLINE_EXCEEDED,
    GRPC_STATUS_FAILED_PRECONDITION,
    GRPC_STATUS_INTERNAL,
    GRPC_STATUS_INVALID_ARGUMENT,
    GRPC_STATUS_NOT_FOUND,
    GRPC_STATUS_OK,
    GRPC_STATUS_OUT_OF_RANGE,
    GRPC_STATUS_PERMISSION_DENIED,
    GRPC_STATUS_RESOURCE_EXHAUSTED,
    GRPC_STATUS_UNAUTHENTICATED,
    GRPC_STATUS_UNAVAILABLE,
    GRPC_STATUS_UNIMPLEMENTED,
)
from sync import SpinMutex

from js_job_service.caller import Caller, outcome
from js_job_service.status import CallStatus

comptime QUIET_CALL_COUNT = 9
"""How many calls write their answered line at debug."""


def is_quiet_call(call: String) -> Bool:
    """True for a call whose line is at debug when it answered: the job reads
    and the fleet reads, which change nothing, and `SubmitJob`, which clients
    make once per job."""
    return (
        call == "SubmitJob"
        or call == "GetJob"
        or call == "ListJobs"
        or call == "GetResult"
        or call == "GetLogs"
        or call == "ListHosts"
        or call == "ListPools"
        or call == "ListProviders"
        or call == "GetUsage"
    )


def code_name(code: UInt8) -> String:
    """The gRPC code as tonic's `Debug` writes it (`NotFound`)."""
    if code == GRPC_STATUS_OK:
        return "Ok"
    if code == GRPC_STATUS_CANCELLED:
        return "Cancelled"
    if code == GRPC_STATUS_INVALID_ARGUMENT:
        return "InvalidArgument"
    if code == GRPC_STATUS_DEADLINE_EXCEEDED:
        return "DeadlineExceeded"
    if code == GRPC_STATUS_NOT_FOUND:
        return "NotFound"
    if code == GRPC_STATUS_ALREADY_EXISTS:
        return "AlreadyExists"
    if code == GRPC_STATUS_PERMISSION_DENIED:
        return "PermissionDenied"
    if code == GRPC_STATUS_RESOURCE_EXHAUSTED:
        return "ResourceExhausted"
    if code == GRPC_STATUS_FAILED_PRECONDITION:
        return "FailedPrecondition"
    if code == GRPC_STATUS_ABORTED:
        return "Aborted"
    if code == GRPC_STATUS_OUT_OF_RANGE:
        return "OutOfRange"
    if code == GRPC_STATUS_UNIMPLEMENTED:
        return "Unimplemented"
    if code == GRPC_STATUS_INTERNAL:
        return "Internal"
    if code == GRPC_STATUS_UNAVAILABLE:
        return "Unavailable"
    if code == GRPC_STATUS_DATA_LOSS:
        return "DataLoss"
    if code == GRPC_STATUS_UNAUTHENTICATED:
        return "Unauthenticated"
    return "Unknown"


@fieldwise_init
struct CallLevel(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How loudly a line speaks: debug, info or warn."""

    var _v: UInt8

    comptime Debug = CallLevel(_v=0)
    comptime Info = CallLevel(_v=1)
    comptime Warn = CallLevel(_v=2)

    def name(self) -> String:
        """`DEBUG`, `INFO` or `WARN`, as tracing writes the level."""
        if self._v == 0:
            return "DEBUG"
        if self._v == 1:
            return "INFO"
        return "WARN"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes `name()`."""
        writer.write(self.name())


struct Target(Copyable, Movable):
    """What a call names: a job (by the request's text), a host, or nothing."""

    var _kind: UInt8
    var text: String
    """The job's or the host's text; empty for none."""

    def __init__(out self, kind: UInt8, var text: String):
        self._kind = kind
        self.text = text^

    @staticmethod
    def job(var text: String) -> Target:
        """The job the request names, or `SubmitJob` answered; empty when
        there is none."""
        return Target(0, text^)

    @staticmethod
    def host(var text: String) -> Target:
        """The host a cordon or an uncordon names."""
        return Target(1, text^)

    @staticmethod
    def nothing() -> Target:
        """Nothing: a listing, or a fleet read."""
        return Target(2, String())

    def job_text(self) -> String:
        """The `job` field: the job alone."""
        if self._kind == 0:
            return self.text.copy()
        return String()

    def target_text(self) -> String:
        """The `target` field: the job or the host."""
        if self._kind == 2:
            return String()
        return self.text.copy()


struct _LogCell(Movable):
    """The lock and what it guards, shared by the copies of one log."""

    var mutex: SpinMutex
    var capturing: Bool
    var lines: List[String]

    def __init__(out self, capturing: Bool):
        self.mutex = SpinMutex()
        self.capturing = capturing
        self.lines = List[String]()


struct CallLog(Copyable, Movable):
    """Where the job service says what it did. A copy is a handle to the same
    log, so every holder's lines land in the one list."""

    var _cell: ArcPointer[_LogCell]

    def __init__(out self):
        """A log that writes the lines of info and above to stderr."""
        self._cell = ArcPointer[_LogCell](_LogCell(False))

    @staticmethod
    def capturing() -> Self:
        """A log that keeps every line, debug included, for `lines`, and
        writes those of info and above to stderr."""
        var log = Self()
        log._cell = ArcPointer[_LogCell](_LogCell(True))
        return log^

    def say(self, level: CallLevel, line: String):
        """Says `line` at `level`: kept when this log captures, and written
        to stderr unless it is at debug."""
        var full = level.name() + " " + line
        if self._cell[].capturing:
            self._cell[].mutex.lock()
            self._cell[].lines.append(full.copy())
            self._cell[].mutex.unlock()
        if level != CallLevel.Debug:
            print(full, file=stderr)

    def warn(self, message: String, cause: String):
        """Says a warning `message` with the `cause` field after it."""
        self.say(CallLevel.Warn, message + " cause=" + cause)

    def lines(self) -> List[String]:
        """The lines said so far, each as `<LEVEL> <line>`, oldest first;
        empty when this log does not capture."""
        self._cell[].mutex.lock()
        var out = self._cell[].lines.copy()
        self._cell[].mutex.unlock()
        return out^

    def text(self) -> String:
        """The lines said so far, each followed by a newline."""
        var all = self.lines()
        var out = String()
        for i in range(len(all)):
            out += all[i] + "\n"
        return out^

    def call(
        self,
        call: String,
        caller: Optional[Caller],
        target: Target,
        failed: Optional[CallStatus],
    ):
        """Writes the one line of a call, `job service call`: the method
        `call`; the `client` and the `role` the bearer check named (empty when
        none did); the `target`; the `outcome`; and the gRPC `code` of the
        answer (`Ok` when it answered)."""
        var code = GRPC_STATUS_OK
        if failed:
            code = failed.value().code
        var client = String()
        var role = String()
        if caller:
            client = caller.value().name.copy()
            role = String(caller.value().role.name())
        var result = outcome(failed)
        var quiet = False
        if result == "ok":
            quiet = is_quiet_call(call)
        else:
            quiet = result == "not-found"
        var level = CallLevel.Info
        if quiet:
            level = CallLevel.Debug
        self.say(
            level,
            "job service call call="
            + call
            + " client="
            + client
            + " role="
            + role
            + " job="
            + target.job_text()
            + " target="
            + target.target_text()
            + " outcome="
            + String(result)
            + " code="
            + code_name(code),
        )
