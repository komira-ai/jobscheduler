# =============================================================================
# refusal.mojo: what a failed insert means for the acquire that made it. One
# table, one function: the cloud's error reason (of the insert's error answer)
# or error code (of the zone operation the insert started), never its message
# text, picks the constant.
#
# The port of `refusal.rs` of the Rust crate js-provider-gce.
# =============================================================================

from js_elastic import Acquired, Reason, Refusal, RefusalCode

from .error import ApiError

# The code a missing credential is refused under; the cloud never sends it.
comptime NO_CREDENTIAL = "NoCredential"


def _refused(code: RefusalCode, reason: String) -> Acquired:
    """The answer `Refused` under `code`, with `reason` as the cloud's words."""
    return Acquired.Refused(Refusal(code=code, reason=Reason.Api(reason)))


def _listed(reason: String) -> Optional[RefusalCode]:
    """The constant a reason or code the table lists is refused as. The zone
    has no capacity now (zone operation error codes); the project's limits
    (the metric is named only in the message, and the insert's own answer is
    HTTP 403 `quotaExceeded`); the request does not fit (a field the cloud
    refuses, an image, machine type, network or zone the project does not
    have, HTTP 400 `invalid`, HTTP 404 `notFound`)."""
    if reason == "ZONE_RESOURCE_POOL_EXHAUSTED" or reason == "ZONE_RESOURCE_POOL_EXHAUSTED_WITH_DETAILS":
        return Optional[RefusalCode](RefusalCode.Capacity)
    if reason == "QUOTA_EXCEEDED" or reason == "quotaExceeded":
        return Optional[RefusalCode](RefusalCode.Quota)
    if (
        reason == "INVALID_FIELD_VALUE"
        or reason == "RESOURCE_NOT_FOUND"
        or reason == "invalid"
        or reason == "notFound"
    ):
        return Optional[RefusalCode](RefusalCode.Shape)
    return Optional[RefusalCode]()


def launch_answer(error: ApiError) -> Acquired:
    """The answer of an acquire whose insert failed with `error`, or whose
    zone operation finished with an error code (as `ApiError.answered` reads
    the code).

    - `ZONE_RESOURCE_POOL_EXHAUSTED` and `..._WITH_DETAILS`: refused,
      `RefusalCode.Capacity`.
    - `QUOTA_EXCEEDED`, `quotaExceeded`: refused, `RefusalCode.Quota`.
    - `INVALID_FIELD_VALUE`, `RESOURCE_NOT_FOUND`, `invalid`, `notFound`:
      refused, `RefusalCode.Shape`.
    - A denial (`ApiError.DENIED`) and no credential (as `NoCredential`):
      refused, `RefusalCode.Denied`.
    - Everything else is `Acquired.Unknown`: a rate limit on operations, a
      throttle, a server fault, any reason or code not listed, a transport
      error, a timeout, an answer that cannot be read and an incomplete one.
      The insert may have landed, so nothing says it did not.

    A refusal's reason is `Reason.Api` with the reason or code."""
    if error.kind == ApiError.DENIED:
        return _refused(RefusalCode.Denied, error.reason().value().as_str())
    if error.kind == ApiError.NO_CREDENTIAL:
        return _refused(RefusalCode.Denied, NO_CREDENTIAL)
    var reason = error.reason()
    if not reason:
        return Acquired.Unknown()
    var code = _listed(reason.value().as_str())
    if not code:
        return Acquired.Unknown()
    return _refused(code.value(), reason.value().as_str())
