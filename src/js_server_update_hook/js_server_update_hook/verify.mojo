# =============================================================================
# verify.mojo: `verify`: look, again and again until a bound, for proof that the
# new server runs and serves. It reads and never changes the machine; the one
# write is the record's `verify_ok`, after the observation it names.
#
# Ports crates/js-lease-server/src/update_hook/step/verify.rs. The proof, at one
# look: the unit is `active`; the store's writer lock is held, by a holder other
# than the one `prepare` recorded (none recorded means any holder is another;
# the holders are opaque identifiers compared by equality, and no order is read
# into them); `GET /healthz` answers 200. Before it starts: a record with
# `start_issued` and the release link on the staged release (`state_invalid`
# otherwise). At each look a unit that is `inactive`, `failed` or waiting to
# restart after a crash ends the step at once as `start_failed`. The looks end
# at the declared `verify` timeout less `VERIFY_MARGIN_SECS`, one every
# `POLL_SECS`; then the failure follows the last look: `no_lock`,
# `not_serving`, or `store_unreachable` (class environment). A rerun with
# `verify_ok` set succeeds without a look.
# =============================================================================

from hostkeeper_hook import VERIFY_MARGIN_SECS, StatFn

from .done import Done
from .params import Params
from .ports import HookPorts
from .reason import Reason
from .record import Record
from .step import (
    Env,
    Life,
    bound_secs,
    life,
    on,
    open_record,
    passed,
    pause,
    release_link,
    save,
    store_down,
)


def _no_lock(secs: UInt64) -> Done:
    return Done.failure(
        Reason.NO_LOCK,
        "no new process took the store's writer lock in "
        + String(secs)
        + " s",
    )


def _not_serving(why: String) -> Done:
    return Done.failure(
        Reason.NOT_SERVING,
        "a new process holds the store's writer lock and is not serving: "
        + why,
    )


def _look[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], record: Record, secs: UInt64) raises Done:
    """One look at the store and `/healthz`: no raise is proof, and what is
    raised is the failure the step ends with if this is the last look."""
    var holder = String()
    var free = False
    try:
        var state = env.ports.writer()
        free = not state.is_held
        holder = state.holder.copy()
    except e:
        raise store_down(e)
    if free or (record.holder and record.holder.value() == holder):
        raise _no_lock(secs)
    var status = 0
    try:
        status = env.ports.status()
    except e:
        raise _not_serving(String(e))
    if status != 200:
        raise _not_serving("/healthz answered " + String(status))


def _wait[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], record: Record) raises Done:
    """Looks until the new server is proved, or the bound passes."""
    var unit = record.unit.copy()
    var least = env.declaration.timeouts.verify
    var secs = UInt64(0)
    if least > VERIFY_MARGIN_SECS:
        secs = least - VERIFY_MARGIN_SECS
    var bound = bound_secs(env, secs)
    var last = _no_lock(secs)
    while True:
        var state = life(env, unit, Reason.START_FAILED)
        if state == Life.DOWN or state == Life.CRASHED:
            raise Done.failure(
                Reason.START_FAILED, unit + " is not running during verify"
            )
        if state == Life.UP:
            try:
                _look(env, record, secs)
                return
            except seen:
                last = seen^
        if passed(env, bound):
            raise last^
        pause(env)


def _run[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], params: Params) raises Done -> Done:
    var opened = open_record(env, params)
    if opened.record.verify_ok:
        return Done.success()
    if not opened.record.start_issued:
        raise Done.failure(
            Reason.STATE_INVALID,
            "the record does not say that cutover started the unit",
        )
    var link = release_link(env, params)
    if not on(env, link, opened.record.staged):
        raise Done.failure(
            Reason.STATE_INVALID,
            "the release link is not on the staged release",
        )
    _wait(env, opened.record)
    opened.record.verify_ok = True
    save(env, opened.held, opened.record)
    return Done.success()


def verify[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], params: Params) -> Done:
    """Runs `verify`."""
    try:
        return _run(env, params)
    except done:
        return done^
