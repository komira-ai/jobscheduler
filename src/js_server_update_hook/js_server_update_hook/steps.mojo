# =============================================================================
# steps.mojo: the steps of the hook: `prepare`, `cutover`, `verify`, `rollback`
# and `cleanup`, and `run_step`, which runs the one a `Step` names.
#
# Ports `run` of crates/js-lease-server/src/update_hook/step/mod.rs; the bodies
# are in `prepare.mojo`, `cutover.mojo`, `verify.mojo`, `rollback.mojo` and
# `cleanup.mojo`, over the helpers of `step.mojo`.
# =============================================================================

from hostkeeper_hook import Step, StatFn

from .cleanup import cleanup
from .cutover import cutover
from .done import Done
from .params import Params
from .ports import HookPorts
from .prepare import prepare
from .rollback import rollback
from .step import Env
from .verify import verify


def run_step[
    P: HookPorts, S: StatFn
](step: Step, mut env: Env[P, S], params: Params) -> Done:
    """Runs `step` over `env` with the params already read."""
    if step == Step.PREPARE:
        return prepare(env, params)
    if step == Step.CUTOVER:
        return cutover(env, params)
    if step == Step.VERIFY:
        return verify(env, params)
    if step == Step.ROLLBACK:
        return rollback(env, params)
    return cleanup(env, params)
