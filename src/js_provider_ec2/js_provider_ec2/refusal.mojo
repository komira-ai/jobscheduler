# =============================================================================
# refusal.mojo: what a failed `RunInstances` means for the acquire that made
# it. One table, one function: the cloud's error code, never its message text
# and never the HTTP status (EC2 sends some capacity refusals as server
# errors), picks the constant.
#
# The port of `refusal.rs` of the Rust crate js-provider-ec2.
# =============================================================================

from js_elastic import Acquired, Reason, Refusal, RefusalCode

from .error import ApiError

# The code a refusal for a missing credential carries.
comptime _NO_CREDENTIAL: StaticString = "NoCredential"


def _row(code: String) -> Optional[RefusalCode]:
    """The constant of a listed code."""
    # The zone has no capacity for the type now, or the spot market is above
    # the price.
    if code == "InsufficientInstanceCapacity" or code == "SpotMaxPriceTooLow":
        return Optional[RefusalCode](RefusalCode.Capacity)
    # The account's limits.
    if code == "InstanceLimitExceeded" or code == "VcpuLimitExceeded" or code == "MaxSpotInstanceCountExceeded":
        return Optional[RefusalCode](RefusalCode.Quota)
    # The request does not fit what the account or the zone has.
    if (
        code == "InvalidAMIID.NotFound"
        or code == "InvalidParameterValue"
        or code == "Unsupported"
        or code == "InsufficientFreeAddressesInSubnet"
    ):
        return Optional[RefusalCode](RefusalCode.Shape)
    # The credential may not launch, or there is none.
    if (
        code == "UnauthorizedOperation"
        or code == "AuthFailure"
        or code == "OptInRequired"
        or code == _NO_CREDENTIAL
    ):
        return Optional[RefusalCode](RefusalCode.Denied)
    return Optional[RefusalCode]()


def launch_answer(error: ApiError) -> Acquired:
    """The answer to an acquire whose `RunInstances` failed with `error`: a
    refusal, with the code as the reason, for each of the 13 codes the table
    lists (a missing credential is `NoCredential`, denied); `Unknown` for any
    other error, for which the launch may have landed."""
    var code = String()
    if error.is_no_credential():
        code = String(_NO_CREDENTIAL)
    else:
        var found = error.code()
        if not found:
            return Acquired.Unknown()
        code = found.value().as_str()
    var constant = _row(code)
    if not constant:
        return Acquired.Unknown()
    return Acquired.Refused(Refusal(constant.value(), Reason.Api(code)))
