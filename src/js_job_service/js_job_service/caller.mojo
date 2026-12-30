# =============================================================================
# js_job_service/caller.mojo -- who makes a call, and what that caller may do
# =============================================================================
#
# The port of crates/js-lease-server/src/job_api/roles.rs and the token check
# of crates/js-lease-server/src/config/tokens.rs (`Clients::identify`) and
# api.rs (`bearer`).
#
# A call is made as the client whose token the bearer check admitted: its
# name and its role. A `client` submits, and reads, lists and cancels only
# its own jobs (another client's job is answered `unknown-job`, `hidden`); a
# `reader` reads and lists every job, sees no secret (env values, the
# callback's URL), and is answered PERMISSION_DENIED `read-only` for a submit
# or a cancel; only an `operator` makes the fleet calls (the others are
# answered PERMISSION_DENIED `operator-only`). A call no bearer check
# admitted is UNAUTHENTICATED with an empty message.
#
# `identify` compares the SHA-256 digest of the presented token with the
# digest of every client's token, each comparison in constant time and every
# client compared (no early exit), and answers the last client that matched:
# the order of the clients and the place of the match take the same time.
# =============================================================================

from crypto import constant_time_eq_32, sha256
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
    GRPC_STATUS_UNKNOWN,
)

from js_config.clients import Clients, Role
from js_jobs import JobRecord

from js_job_service.status import CallStatus

comptime OPERATOR_ONLY = "operator-only"
"""The message of PERMISSION_DENIED for a fleet call of a client or a reader."""

comptime READ_ONLY = "read-only"
"""The message of PERMISSION_DENIED for a submit or a cancel of a reader."""


struct Caller(Copyable, Movable, Equatable, Writable):
    """The client a call is made as: the name and the role the bearer check
    gave it."""

    var name: String
    """The client's name: the name a job it submits records."""
    var role: Role
    """What it may call."""

    def __init__(out self, var name: String, role: Role):
        self.name = name^
        self.role = role

    def owns(self, job: JobRecord) -> Bool:
        """True when the caller may cancel `job`, and see it as its owner:
        an operator owns every job, a client and a reader the jobs that
        record their name."""
        if self.role == Role.Operator:
            return True
        if job.client:
            return job.client.value().as_str() == self.name
        return False

    def reads(self, job: JobRecord) -> Bool:
        """True when the caller may read `job`: a reader reads every job,
        the others the jobs they own."""
        return self.role == Role.Reader or self.owns(job)

    def sees_secrets(self) -> Bool:
        """True when the caller is shown a job's env values and its
        callback's URL: a client and an operator, never a reader."""
        return self.role != Role.Reader

    def only_jobs_of(self) -> Optional[String]:
        """The name a listing is limited to: a client's own, none for an
        operator or a reader."""
        if self.role == Role.Client:
            return self.name.copy()
        return None

    def operator(self) raises CallStatus:
        """Passes for an operator; raises PERMISSION_DENIED `operator-only`
        for a client or a reader."""
        if self.role != Role.Operator:
            raise CallStatus.permission_denied(String(OPERATOR_ONLY))

    def writes(self) raises CallStatus:
        """Passes for a client or an operator; raises PERMISSION_DENIED
        `read-only` for a reader."""
        if self.role == Role.Reader:
            raise CallStatus.permission_denied(String(READ_ONLY))

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.role == other.role

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `name (role)`."""
        writer.write(self.name, " (", self.role, ")")


def admitted(caller: Optional[Caller]) raises CallStatus -> Caller:
    """The caller of a call a bearer check admitted; raises UNAUTHENTICATED
    with an empty message for a call none admitted."""
    if not caller:
        raise CallStatus.unauthenticated()
    return caller.value().copy()


def operator(caller: Optional[Caller]) raises CallStatus:
    """Passes for a fleet call of an operator; raises UNAUTHENTICATED for a
    call no bearer check admitted, PERMISSION_DENIED `operator-only` for a
    client or a reader."""
    admitted(caller).operator()


def writer(caller: Optional[Caller]) raises CallStatus -> Caller:
    """The caller of a submit or a cancel, when it may make one; raises
    UNAUTHENTICATED for a call no bearer check admitted, PERMISSION_DENIED
    `read-only` for a reader."""
    var who = admitted(caller)
    who.writes()
    return who^


def outcome(failed: Optional[CallStatus]) -> StaticString:
    """The outcome a call's log line names: `ok` for an answer; `denied` for
    a hidden job, PERMISSION_DENIED and UNAUTHENTICATED; `not-found`;
    `refused` for INVALID_ARGUMENT, ALREADY_EXISTS, FAILED_PRECONDITION and
    OUT_OF_RANGE; `failed` for every other code."""
    if not failed:
        return "ok"
    ref status = failed.value()
    if status.hidden:
        return "denied"
    var code = status.code
    if code == GRPC_STATUS_OK:
        return "ok"
    if code == GRPC_STATUS_PERMISSION_DENIED or code == GRPC_STATUS_UNAUTHENTICATED:
        return "denied"
    if code == GRPC_STATUS_NOT_FOUND:
        return "not-found"
    if (
        code == GRPC_STATUS_INVALID_ARGUMENT
        or code == GRPC_STATUS_ALREADY_EXISTS
        or code == GRPC_STATUS_FAILED_PRECONDITION
        or code == GRPC_STATUS_OUT_OF_RANGE
    ):
        return "refused"
    return "failed"


def bearer(value: String) -> Optional[String]:
    """The token of an `authorization` header value: what follows the first
    space when the scheme before it is `Bearer`, in any case (`Bearer a b`
    gives `a b`, `Bearer ` gives the empty token); none for another scheme
    or a value without a space."""
    var bytes = value.as_bytes()
    var space = -1
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord(" ")):
            space = i
            break
    if space != 6:
        return None
    comptime scheme = "bearer"
    var want = scheme.as_bytes()
    for i in range(6):
        var b = bytes[i]
        if b >= UInt8(ord("A")) and b <= UInt8(ord("Z")):
            b = b + 32
        if b != want[i]:
            return None
    return String(value[byte = 7 :])


def identify(clients: Clients, given: Span[UInt8, _]) -> Optional[Caller]:
    """The client whose token is `given`, as a caller; none when no client's
    is. Every client's digest is compared, each in constant time, and the
    last match wins."""
    var presented = sha256(given)
    var found = Optional[Caller]()
    for i in range(len(clients.each)):
        ref client = clients.each[i]
        var known = sha256(Span(client.token.bytes))
        if constant_time_eq_32(known, presented):
            found = Caller(client.name.copy(), client.role)
    return found^
