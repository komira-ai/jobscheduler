# =============================================================================
# js_job_service/status.mojo -- a call the job service refused
# =============================================================================
#
# What the Rust job service answers with `Err(Status)` (crates/js-lease-server/
# src/job_api/): a gRPC code, a message, and, for a refused submit, the
# refusal that `js_proto::refusal::refusal_status` puts in the status's
# details (crates/js-proto/src/refusal.rs). Every call of `JobService`
# raises a `CallStatus` where the Rust call returns `Err(Status)`.
#
# The codes are komira connect's `GRPC_STATUS_*`. The refusal's code picks
# the gRPC code by the table of refusal.rs: `job-id-conflict` ALREADY_EXISTS,
# `no-capable-host` FAILED_PRECONDITION, the two wall-time refusals
# INVALID_ARGUMENT, and the value that is no refusal UNKNOWN.
#
# `details()` is the details of the Rust status: an encoded
# `google.rpc.Status` (code 1, message 2, details 3) whose one detail is a
# `google.protobuf.Any` (type_url 1, value 2) holding the encoded `Refusal`
# under `REFUSAL_TYPE_URL`; empty when the status carries no refusal. The
# fields are written in number order, a field at its default not at all,
# as prost writes them.
#
# `hidden` is the Rust `roles::hidden()`: the answer a client gets for a job
# of another client, the same on the wire as an unknown job (NOT_FOUND
# `unknown-job`), which the call's log line counts as denied.
# =============================================================================

from connect import (
    GRPC_STATUS_ALREADY_EXISTS,
    GRPC_STATUS_FAILED_PRECONDITION,
    GRPC_STATUS_INTERNAL,
    GRPC_STATUS_INVALID_ARGUMENT,
    GRPC_STATUS_NOT_FOUND,
    GRPC_STATUS_OUT_OF_RANGE,
    GRPC_STATUS_PERMISSION_DENIED,
    GRPC_STATUS_RESOURCE_EXHAUSTED,
    GRPC_STATUS_UNAUTHENTICATED,
    GRPC_STATUS_UNAVAILABLE,
    GRPC_STATUS_UNIMPLEMENTED,
    GRPC_STATUS_UNKNOWN,
)
from proto_codec import encode_proto
from protobuf import (
    pb_write_message_field,
    pb_write_string_field,
    pb_write_varint_field,
)

from js_proto.job import Refusal, RefusalCode

comptime REFUSAL_TYPE_URL = "type.googleapis.com/jobscheduler.v1.Refusal"
"""The type URL under which a `Refusal` is packed in a status's details."""

comptime UNKNOWN_JOB = "unknown-job"
"""The message of NOT_FOUND for a job id no job has (and for a hidden job)."""

comptime UNIMPLEMENTED = "unimplemented"
"""The message of UNIMPLEMENTED for a call this server does not serve."""


def refusal_grpc_code(code: RefusalCode) -> UInt8:
    """The gRPC code a refusal of kind `code` is answered with; UNKNOWN for
    the value that is no refusal (and for a value this build does not
    know)."""
    if code.value == RefusalCode.REFUSAL_CODE_JOB_ID_CONFLICT:
        return GRPC_STATUS_ALREADY_EXISTS
    if code.value == RefusalCode.REFUSAL_CODE_NO_CAPABLE_HOST:
        return GRPC_STATUS_FAILED_PRECONDITION
    if (
        code.value == RefusalCode.REFUSAL_CODE_WALL_TIME_NOT_POSITIVE
        or code.value == RefusalCode.REFUSAL_CODE_WALL_TIME_ABOVE_CEILING
    ):
        return GRPC_STATUS_INVALID_ARGUMENT
    return GRPC_STATUS_UNKNOWN


struct CallStatus(Copyable, Movable, Writable):
    """A call the job service refused: its gRPC code, its message, and the
    refusal of a refused submit. Raised as a typed error by every call."""

    var code: UInt8
    """The gRPC code (komira connect's `GRPC_STATUS_*`)."""
    var message: String
    """The message, word for word the Rust service's."""
    var refusal: Optional[Refusal]
    """The refusal a refused submit carries in its details; none otherwise."""
    var hidden: Bool
    """True for the answer to a job of another client: NOT_FOUND
    `unknown-job` on the wire, counted as denied in the call's log line."""

    def __init__(out self, code: UInt8, var message: String):
        """The status of `code` with `message`, no refusal, not hidden."""
        self.code = code
        self.message = message^
        self.refusal = None
        self.hidden = False

    @staticmethod
    def refused(code: RefusalCode, var detail: String) -> CallStatus:
        """The status of a refused submit: the refusal's gRPC code, `detail`
        as its message, and the refusal in its details."""
        var status = CallStatus(refusal_grpc_code(code), detail.copy())
        status.refusal = Refusal(code, detail^)
        return status^

    @staticmethod
    def invalid_argument(var message: String) -> CallStatus:
        """INVALID_ARGUMENT with `message`."""
        return CallStatus(GRPC_STATUS_INVALID_ARGUMENT, message^)

    @staticmethod
    def not_found(var message: String) -> CallStatus:
        """NOT_FOUND with `message`."""
        return CallStatus(GRPC_STATUS_NOT_FOUND, message^)

    @staticmethod
    def unknown_job() -> CallStatus:
        """NOT_FOUND `unknown-job`: no job has the id."""
        return CallStatus(GRPC_STATUS_NOT_FOUND, String(UNKNOWN_JOB))

    @staticmethod
    def hidden_job() -> CallStatus:
        """NOT_FOUND `unknown-job` for a job of another client, marked
        hidden."""
        var status = CallStatus(GRPC_STATUS_NOT_FOUND, String(UNKNOWN_JOB))
        status.hidden = True
        return status^

    @staticmethod
    def failed_precondition(var message: String) -> CallStatus:
        """FAILED_PRECONDITION with `message`."""
        return CallStatus(GRPC_STATUS_FAILED_PRECONDITION, message^)

    @staticmethod
    def permission_denied(var message: String) -> CallStatus:
        """PERMISSION_DENIED with `message`."""
        return CallStatus(GRPC_STATUS_PERMISSION_DENIED, message^)

    @staticmethod
    def unauthenticated() -> CallStatus:
        """UNAUTHENTICATED with an empty message: no bearer check admitted
        the call."""
        return CallStatus(GRPC_STATUS_UNAUTHENTICATED, String())

    @staticmethod
    def unavailable(var message: String) -> CallStatus:
        """UNAVAILABLE with `message`."""
        return CallStatus(GRPC_STATUS_UNAVAILABLE, message^)

    @staticmethod
    def internal(var message: String) -> CallStatus:
        """INTERNAL with `message`."""
        return CallStatus(GRPC_STATUS_INTERNAL, message^)

    @staticmethod
    def unimplemented() -> CallStatus:
        """UNIMPLEMENTED `unimplemented`: a call this server does not serve."""
        return CallStatus(GRPC_STATUS_UNIMPLEMENTED, String(UNIMPLEMENTED))

    @staticmethod
    def out_of_range(var message: String) -> CallStatus:
        """OUT_OF_RANGE with `message`."""
        return CallStatus(GRPC_STATUS_OUT_OF_RANGE, message^)

    @staticmethod
    def resource_exhausted(var message: String) -> CallStatus:
        """RESOURCE_EXHAUSTED with `message`."""
        return CallStatus(GRPC_STATUS_RESOURCE_EXHAUSTED, message^)

    def details(self) raises -> List[UInt8]:
        """The status's details: an encoded `google.rpc.Status` with this
        code and message whose one detail is the refusal, or empty when the
        status carries no refusal."""
        if not self.refusal:
            return List[UInt8]()
        var any = List[UInt8]()
        pb_write_string_field(any, 1, String(REFUSAL_TYPE_URL))
        pb_write_message_field(any, 2, encode_proto(self.refusal.value()))
        var out = List[UInt8]()
        if self.code != 0:
            pb_write_varint_field(out, 1, UInt64(self.code))
        if self.message.byte_length() > 0:
            pb_write_string_field(out, 2, self.message)
        pb_write_message_field(out, 3, any)
        return out^

    def write_to(self, mut writer: Some[Writer]):
        """Writes `[code] message`."""
        writer.write("[", Int(self.code), "] ", self.message)
