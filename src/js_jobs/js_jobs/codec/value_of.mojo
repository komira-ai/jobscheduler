# =============================================================================
# value_of.mojo: the readers of the values that name a record: ids, the
# allocation id and the enum codes of a job or allocation row.
#
# The port of the private readers of crates/js-jobs/src/codec.rs from `job_id_of`
# to `reason_of` (`state_code`, `state_of`, `network_code`, `network_of`,
# `step_code`, `step_of`, `reason_code`, `reason_of`) and of its `ports_of`.
#
# Differences from the Rust code:
# - The codes of the enums are the `code()` of the enums of `js_jobs.states`
#   (their `_v` is the byte the row holds), so `state_code` and the like are
#   there; here are the readers, which raise `Newer` for a byte this build does
#   not know, as the Rust ones do.
# - The readers are public (the row modules of this package share them); Rust
#   has them private to `codec`.
# - A reader of a value that is one byte takes the value as a list, so the
#   `byte_of` check (`BadLength`) comes first, as in Rust.
# =============================================================================

from js_types import HostId, JobId

from ..ids import AllocationId, ClientName
from ..states import (
    AllocationStep,
    EndReason,
    JobState,
    NetworkPolicy,
)
from .core import byte_of, text_of
from .error import DecodeError


def job_id_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> JobId:
    """The job id a text value holds. `NotUtf8`, then `BadValue` for a text
    that is not a job id."""
    var text = text_of(tag, value)
    try:
        return JobId.parse(text)
    except:
        raise DecodeError.bad_value(tag)


def client_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> ClientName:
    """The client name a text value holds. `NotUtf8`, then `BadValue` for a
    text that is not a client name."""
    var text = text_of(tag, value)
    try:
        return ClientName.parse(text)
    except:
        raise DecodeError.bad_value(tag)


def host_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> HostId:
    """The host id a text value holds. `NotUtf8`, then `BadValue` for a text
    that is not a host id."""
    var text = text_of(tag, value)
    try:
        return HostId.new(text)
    except:
        raise DecodeError.bad_value(tag)


def allocation_id_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> AllocationId:
    """The allocation id of 16 bytes. `BadLength` for another width."""
    if len(value) != 16:
        raise DecodeError.bad_length(tag)
    return AllocationId.from_bits(value)


def state_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> JobState:
    """The job state of a one-byte value (0 to 12). `BadLength` unless one
    byte; `Newer` for a byte this build does not know."""
    var state = JobState.from_code(byte_of(tag, value))
    if not state:
        raise DecodeError.newer()
    return state.value()


def network_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> NetworkPolicy:
    """The network policy of a one-byte value (0 to 2). `BadLength` unless one
    byte; `Newer` for a byte this build does not know."""
    var network = NetworkPolicy.from_code(byte_of(tag, value))
    if not network:
        raise DecodeError.newer()
    return network.value()


def step_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> AllocationStep:
    """The allocation step of a one-byte value (0 to 2). `BadLength` unless
    one byte; `Newer` for a byte this build does not know."""
    var step = AllocationStep.from_code(byte_of(tag, value))
    if not step:
        raise DecodeError.newer()
    return step.value()


def reason_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> EndReason:
    """The end reason of a one-byte value (0 to 7). `BadLength` unless one
    byte; `Newer` for a byte this build does not know."""
    var reason = EndReason.from_code(byte_of(tag, value))
    if not reason:
        raise DecodeError.newer()
    return reason.value()


def state_code(state: JobState) -> UInt8:
    """The byte of a job state in a row (0 to 12)."""
    return state.code()


def network_code(network: NetworkPolicy) -> UInt8:
    """The byte of a network policy in a row (0 to 2)."""
    return network.code()


def step_code(step: AllocationStep) -> UInt8:
    """The byte of an allocation step in a row (0 to 2)."""
    return step.code()


def reason_code(reason: EndReason) -> UInt8:
    """The byte of an end reason in a row (0 to 7)."""
    return reason.code()
