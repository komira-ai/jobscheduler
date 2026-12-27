# =============================================================================
# convert.mojo: the `Failure` of what the client reports, as
# `From<JobError> for Failure` and `From<FollowError> for Failure` of
# `crates/js-cli/src/failure.rs`.
# =============================================================================

from js_client import CODE_INVALID_ARGUMENT, FollowError, JobError

from .failure import Failure


def failure_of(error: JobError) -> Failure:
    """The failure of a call that failed: a flag that is unusable is a usage
    failure naming it; a request that never reached the server is `not-sent`
    (so is a refused token); a refusal is a contract failure for
    `invalid-argument` and a refusal for every other code, with the server's
    reason; a lost answer is unconfirmed."""
    if error.kind == JobError.FLAG:
        return Failure.usage(error.message())
    if error.kind == JobError.REJECTED:
        if error.code == CODE_INVALID_ARGUMENT:
            return Failure.contract(error.text.copy())
        return Failure.refused(error.text.copy())
    if error.kind == JobError.MAY_HAVE_ACTED:
        return Failure.unanswered(error.text.copy())
    return Failure.not_sent(error.message())


def follow_failure(error: FollowError) -> Failure:
    """The failure of a follow that stopped: its call's, or a server failure
    `cannot write the log: <why>`."""
    if error.kind == FollowError.CALL:
        return failure_of(error.call.value())
    return Failure.server(error.message())
