# =============================================================================
# test_refusal.mojo: what a failed insert means for the acquire that made it.
#
# The port of every_listed_cloud_error_maps_to_its_constant
# (crates/js-provider-gce/tests/offline/refusal.rs), the table half: the
# function `launch_answer` is called on the error directly. The acquire-level
# half of that file (a refused insert frees the room, an unknown one keeps it)
# is test_acquire_refusals.mojo.
#
# Catches: a table that maps by HTTP status or by an error's kind, which would
# turn an insert that may have landed into a refusal, a denial that carries
# the wrong reason, and a reason that is not carried as the refusal's text.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import Acquired, Reason, Refusal, RefusalCode

from js_provider_gce.error import ApiError, ErrorReason
from js_provider_gce.refusal import launch_answer


def _refused(code: RefusalCode, text: String) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=Reason.Api(text)))


def _answer_is(reason: String, code: RefusalCode) raises:
    assert_equal(launch_answer(ApiError.answered(reason)), _refused(code, reason), reason)


def test_every_listed_cloud_error_maps_to_its_constant() raises:
    """Every error reason and operation code the table lists is refused with
    its constant (capacity, quota, shape or denied) and carries the reason as
    the refusal's text."""
    _answer_is("ZONE_RESOURCE_POOL_EXHAUSTED", RefusalCode.Capacity)
    _answer_is("ZONE_RESOURCE_POOL_EXHAUSTED_WITH_DETAILS", RefusalCode.Capacity)
    _answer_is("QUOTA_EXCEEDED", RefusalCode.Quota)
    _answer_is("quotaExceeded", RefusalCode.Quota)
    _answer_is("INVALID_FIELD_VALUE", RefusalCode.Shape)
    _answer_is("RESOURCE_NOT_FOUND", RefusalCode.Shape)
    _answer_is("invalid", RefusalCode.Shape)
    _answer_is("notFound", RefusalCode.Shape)
    _answer_is("forbidden", RefusalCode.Denied)
    _answer_is("PERMISSION_DENIED", RefusalCode.Denied)
    _answer_is("authError", RefusalCode.Denied)
    _answer_is("UNAUTHENTICATED", RefusalCode.Denied)


def test_a_denial_and_no_credential_are_denied() raises:
    """A denial is refused as denied under its own reason, whichever error
    builds it; a missing credential is refused as denied under
    `NoCredential`, a code the cloud never sends."""
    assert_equal(
        launch_answer(ApiError.Denied(ErrorReason.new("forbidden"))),
        _refused(RefusalCode.Denied, "forbidden"),
    )
    assert_equal(
        launch_answer(ApiError.Denied(ErrorReason.new("SomethingNew"))),
        _refused(RefusalCode.Denied, "SomethingNew"),
    )
    assert_equal(
        launch_answer(ApiError.NoCredential()),
        _refused(RefusalCode.Denied, "NoCredential"),
    )


def test_an_unlisted_error_is_unknown() raises:
    """A rate limit on operations, a throttle, a server fault, a reason no row
    lists, a name already taken, a reason in another case than the table's and
    every error with no reason (a transport error, a timeout, an unreadable
    and an incomplete answer) is unknown: the insert may have landed."""
    var unknown = List[ApiError]()
    unknown.append(ApiError.answered("RESOURCE_OPERATION_RATE_EXCEEDED"))
    unknown.append(ApiError.answered("rateLimitExceeded"))
    unknown.append(ApiError.answered("RATE_LIMIT_EXCEEDED"))
    unknown.append(ApiError.answered("backendError"))
    unknown.append(ApiError.answered("alreadyExists"))
    unknown.append(ApiError.answered("SomethingNew"))
    unknown.append(ApiError.answered("quotaexceeded"))
    unknown.append(ApiError.answered("zone_resource_pool_exhausted"))
    unknown.append(ApiError.answered(""))
    unknown.append(ApiError.Transport("reset"))
    unknown.append(ApiError.Timeout())
    unknown.append(ApiError.Unreadable("x"))
    unknown.append(ApiError.Incomplete())
    for error in unknown:
        assert_equal(launch_answer(error), Acquired.Unknown(), String(error))
    assert_true(launch_answer(ApiError.Timeout()).is_unknown())


def main() raises:
    test_every_listed_cloud_error_maps_to_its_constant()
    test_a_denial_and_no_credential_are_denied()
    test_an_unlisted_error_is_unknown()
    print("test_refusal: PASS")
