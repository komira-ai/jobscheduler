# =============================================================================
# js_job_service/callback_check.mojo -- the check of a submitted job's
# completion callback
# =============================================================================
#
# The port of crates/js-lease-server/src/job_api/callback_check.rs, the check
# of `spec.callback` for `SubmitJob` (`docs/design/job-retry-and-completion-
# callback.md`, sections 5.2 and 5.3). Pure, as the rest of the validation is:
# it reads the request and the address rule, and looks no name up.
#
# | rule | refused as |
# |---|---|
# | the URL is https, names a host, has no userinfo and no fragment, and is at most 2048 bytes of printable ASCII with no space, its port 1 to 65535 (`js_callback.check_url`) | `field: spec.callback.url: <code>`, the code one of `too-long`, `not-printable-ascii`, `not-https`, `fragment`, `userinfo`, `no-host`, `bad-port` |
# | a host that is an address literal (`203.0.113.9`, `[2001:db8::1]`, `2130706433`, `0x7f.1`) names an address the address rule admits: not loopback, link-local, a metadata address, the cluster's own, or any other the rule denies | `field: spec.callback.url: refused-address` |
# | the signing key is 32 to 64 bytes | `field: spec.callback.signingKey: bad-length` |
#
# A host that is a name is not resolved here: the sender resolves it and
# judges every address at each try, so a name that turns inward later is
# refused then. The deadline is not checked: absent is a day, and any value is
# cut to the job's retention end.
#
# A refusal repeats nothing of the callback: not the URL, whose path or query
# may carry the receiver's own reference, and not the key or its length. The
# callback recorded holds the key as given.
#
# Differences from the Rust code: the signing key is `js_types.SigningKey`
# (Rust's `js_callback::SigningKey`); `Fault` is raised, not returned.
# =============================================================================

from js_callback import AddressRule, IpAddr, check_url
from js_jobs import CallbackKey, JobCallback
from js_proto.job import Callback as CallbackMsg
from js_types import SigningKey

from js_job_service.validate_fault import Fault

comptime URL_FIELD = "spec.callback.url"
"""The field a refused URL is named by."""

comptime KEY_FIELD = "spec.callback.signingKey"
"""The field a refused signing key is named by."""


def callback(
    given: Optional[CallbackMsg], rule: AddressRule
) raises Fault -> Optional[JobCallback]:
    """The callback `given` asks for, checked against `rule`: none when the
    job asks for none. Raises the `Fault` of the first rule of the table above
    that `given` breaks."""
    if not given:
        return None
    var asked = given.value().copy()
    var literal = Optional[IpAddr]()
    try:
        literal = check_url(asked.url).literal()
    except e:
        raise Fault.wire(URL_FIELD, e.code())
    if Bool(literal) and not rule.admits(literal.value()):
        raise Fault.wire(URL_FIELD, "refused-address")
    var key: SigningKey
    try:
        key = SigningKey.new(asked.signing_key.copy())
    except:
        raise Fault.wire(KEY_FIELD, "bad-length")
    return JobCallback(
        url=asked.url.copy(),
        key=CallbackKey.Key(key^),
        deadline_seconds=asked.deadline_seconds.copy(),
    )
