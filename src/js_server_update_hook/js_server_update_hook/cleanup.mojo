# =============================================================================
# cleanup.mojo: `cleanup`: run only after `verify` succeeded. It deletes the
# hook record; the server's own release directories are the updater's to prune.
#
# Ports crates/js-lease-server/src/update_hook/step/cleanup.rs. A `cleanup` that
# finds no record has finished before. A record without `verify_ok` is kept, and
# the step fails `not_verified`: it is what a `rollback` needs.
# =============================================================================

from hostkeeper_hook import StatFn

from .done import Done
from .params import Params
from .ports import HookPorts
from .reason import Reason
from .step import Env, open_state, point, state_failure


def _run[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], params: Params) raises Done -> Done:
    var opened = open_state(env, params)
    if not opened.record:
        return Done.success_with("there is no record: cleanup has finished")
    if not opened.record.value().verify_ok:
        raise Done.failure(
            Reason.NOT_VERIFIED,
            "the record does not say that verify succeeded",
        )
    point(env)
    try:
        opened.held.delete()
    except e:
        raise state_failure(e)
    return Done.success()


def cleanup[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], params: Params) -> Done:
    """Runs `cleanup`."""
    try:
        return _run(env, params)
    except done:
        return done^
