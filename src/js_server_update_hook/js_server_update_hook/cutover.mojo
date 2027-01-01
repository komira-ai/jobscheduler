# =============================================================================
# cutover.mojo: `cutover`: stop the server, wait for its writer lock to be let
# go, move the release link to the staged release, and start the server. The
# stop is the commit: once it is begun every ending says `reversible: false`. No
# host is cordoned and no job is waited for: the outage is the time the unit
# takes to stop and start.
#
# Ports crates/js-lease-server/src/update_hook/step/cutover.rs. In this order:
# (1) the lock, the record and the params agree; there must be a record; (2) the
# unit is read, so a read that fails leaves nothing begun; then the record gets
# `stop_begun`; (3) unless the link is on the staged release already: the unit
# is stopped and waited for (at most the declared bound less the lock wait, the
# start wait and a margin), then the store's writer lock must be free within
# `LOCK_WAIT_SECS`: a holder left after the stop is `lock_not_released` (class
# environment) with the link unmoved, since a second server would refuse to
# start beside it; then the record gets `link_moved` and the link is moved; (4)
# the record gets `start_issued`, and the unit is started and waited for until
# `active`. Each mark is written before its act. A rerun does not rely on the
# marks: it asks the unit manager and the link.
# =============================================================================

from hostkeeper_hook import CUTOVER_MARGIN_SECS, START_WAIT_SECS, StatFn

from .declaration import LOCK_WAIT_SECS
from .done import Done
from .params import Params
from .ports import HookPorts
from .reason import Reason
from .record import Held, Record
from .step import (
    MARK_LINK_MOVED,
    MARK_START_ISSUED,
    MARK_STOP_BEGUN,
    Env,
    OpenedRecord,
    life,
    mark,
    on,
    open_record,
    release_link,
    relink,
    start,
    stop,
    wait_free,
)


def _go[
    P: HookPorts, S: StatFn
](
    mut env: Env[P, S], params: Params, held: Held, mut record: Record
) raises Done -> Done:
    var link = release_link(env, params)
    var unit = record.unit.copy()
    if not record.stop_begun:
        _ = life(env, unit, Reason.STOP_FAILED)
        mark(env, held, record, MARK_STOP_BEGUN)
    if not on(env, link, record.staged):
        var spent = LOCK_WAIT_SECS + START_WAIT_SECS + CUTOVER_MARGIN_SECS
        var bound = UInt64(0)
        if env.declaration.timeouts.cutover > spent:
            bound = env.declaration.timeouts.cutover - spent
        stop(env, unit, bound)
        wait_free(env)
        if not record.link_moved:
            mark(env, held, record, MARK_LINK_MOVED)
        relink(env, link, record.staged)
    if not record.start_issued:
        mark(env, held, record, MARK_START_ISSUED)
    start(env, unit)
    return Done.success()


def cutover[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], params: Params) -> Done:
    """Runs `cutover`."""
    var opened: OpenedRecord
    try:
        opened = open_record(env, params)
    except opening:
        return opening^
    var done: Done
    try:
        done = _go(env, params, opened.held, opened.record)
    except early:
        done = early^
    if opened.record.stop_begun:
        done.irreversible()
    return done^
