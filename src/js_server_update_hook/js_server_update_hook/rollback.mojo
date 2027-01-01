# =============================================================================
# rollback.mojo: `rollback`: put the previous release back. It decides from the
# record and from what the machine shows (the machine is believed over the
# marks), and a rerun after a kill at any point goes on from there and makes no
# act twice.
#
# Ports crates/js-lease-server/src/update_hook/step/rollback.rs. The first row
# that matches: (1) no record: nothing to undo; (2) the server was never stopped
# (no `stop_begun`): nothing to repair; the record is deleted and the step ends
# `reversible: true`; (3) a first install (no previous release): if the link was
# never moved, nothing ran through it and the record is deleted; if it was,
# there is nothing to restore, so the step touches nothing, keeps the record and
# fails `no_previous_release`; (4) otherwise the unit and the link are read:
# `active` on the previous release: no act; not down on the staged release, or
# not `active` on the previous one: stop it, wait for the writer lock to be
# free, point the link at the previous release if it is not there, start it (a
# unit still stopping on the previous release is not taken as serving); not
# down on any other release, or with no link: halt (76, `state_invalid`),
# nothing done; down: wait for the writer lock to be free, point the link at the
# previous release if it is not there, and start it. Then the step waits up to
# `SERVE_WAIT_SECS` for the previous release to hold the store's writer lock as
# a holder other than the one the step probed before its first act (`rb_holder`,
# recorded with the mark of that act); a step that made no act takes any holder.
# At the bound it fails `rollback_not_serving`, or `store_unreachable` (class
# environment); a unit that is down or crashed fails `rollback_not_serving` at
# once. Then the record is deleted (no `cleanup` follows a rollback). Exit
# codes: 0; 1 (every ending after the stop says `reversible: false`); 76 for a
# release it cannot name. Never 75.
# =============================================================================

from hostkeeper_hook import (
    ROLLBACK_MARGIN_SECS,
    START_WAIT_SECS,
    StatFn,
    leads_to,
)

from .declaration import LOCK_WAIT_SECS, SERVE_WAIT_SECS
from .done import Done
from .params import Params
from .ports import HookPorts
from .reason import Reason
from .record import Held, Record
from .step import (
    MARK_RB_LINK_RESTORED,
    MARK_RB_SERVING_OK,
    MARK_RB_START_ISSUED,
    MARK_RB_STOP_BEGUN,
    Env,
    Life,
    Opened,
    bound_secs,
    life,
    mark,
    open_state,
    passed,
    pause,
    point,
    release_link,
    relink,
    start,
    state_failure,
    stop,
    store_down,
    wait_free,
)


def _finish[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], held: Held) raises Done -> Done:
    """Deletes the record: the update is undone."""
    point(env)
    try:
        held.delete()
    except e:
        raise state_failure(e)
    return Done.success()


def _act[
    P: HookPorts, S: StatFn
](
    mut env: Env[P, S], held: Held, mut record: Record, which: Int
) raises Done:
    """Sets a mark of rollback's before its act. The first one is saved with
    `rb_holder`, the holder of the writer lock before any act, probed now."""
    var begun = (
        record.rb.stop_begun or record.rb.link_restored or record.rb.start_issued
    )
    if not begun:
        try:
            var state = env.ports.writer()
            if state.is_held:
                record.rb_holder = Optional[String](state.holder.copy())
            else:
                record.rb_holder = None
        except e:
            raise store_down(e)
    mark(env, held, record, which)


def _leads_to[
    P: HookPorts, S: StatFn
](
    mut env: Env[P, S], link: String, target: Optional[String], release: String
) raises Done -> Bool:
    """Where the link leads, by real path, against one release."""
    if not target:
        return False
    try:
        return leads_to(env.ports, link, target.value(), release)
    except e:
        raise Done.failure(
            Reason.LINK_FAILED, "cannot read " + link + ": " + String(e)
        )


def _restore[
    P: HookPorts, S: StatFn
](
    mut env: Env[P, S],
    held: Held,
    mut record: Record,
    link: String,
    previous: String,
) raises Done:
    """Puts the unit on the previous release, from what the unit and the link
    show."""
    var unit = record.unit.copy()
    var state = life(env, unit, Reason.STOP_FAILED)
    var target: Optional[String]
    try:
        target = env.ports.target(link)
    except e:
        raise Done.failure(
            Reason.LINK_FAILED, "cannot read " + link + ": " + String(e)
        )
    var at_previous = _leads_to(env, link, target, previous)
    if state == Life.UP and at_previous:
        return
    if state != Life.DOWN:
        if not at_previous and not _leads_to(env, link, target, record.staged):
            raise Done.halt(
                Reason.STATE_INVALID,
                unit
                + " is not down, and "
                + link
                + " is on neither release of the update",
            )
        _act(env, held, record, MARK_RB_STOP_BEGUN)
        var spent = (
            LOCK_WAIT_SECS
            + START_WAIT_SECS
            + SERVE_WAIT_SECS
            + ROLLBACK_MARGIN_SECS
        )
        var bound = UInt64(0)
        if env.declaration.timeouts.rollback > spent:
            bound = env.declaration.timeouts.rollback - spent
        stop(env, unit, bound)
    # Whatever stopped the unit (this step, or a cutover that failed), its
    # process's session may still hold the lock: the previous release would
    # refuse to start beside it.
    wait_free(env)
    if not at_previous:
        _act(env, held, record, MARK_RB_LINK_RESTORED)
        relink(env, link, previous)
    _act(env, held, record, MARK_RB_START_ISSUED)
    start(env, unit)


def _serving[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], record: Record) raises Done:
    """Waits for the previous release to hold the writer lock as another holder
    than `rb_holder`."""
    var unit = record.unit.copy()
    var bound = bound_secs(env, SERVE_WAIT_SECS)
    while True:
        var state = life(env, unit, Reason.ROLLBACK_NOT_SERVING)
        if state == Life.DOWN or state == Life.CRASHED:
            raise Done.failure(
                Reason.ROLLBACK_NOT_SERVING,
                unit + " is not running on the previous release",
            )
        var last = Done.success()
        try:
            var found = env.ports.writer()
            if found.is_held and not (
                record.rb_holder and record.rb_holder.value() == found.holder
            ):
                return
            last = Done.failure(
                Reason.ROLLBACK_NOT_SERVING,
                "the previous release did not take the store's writer lock in "
                + String(SERVE_WAIT_SECS)
                + " s",
            )
        except e:
            last = store_down(e)
        if passed(env, bound):
            raise last^
        pause(env)


def _go[
    P: HookPorts, S: StatFn
](
    mut env: Env[P, S], params: Params, held: Held, mut record: Record
) raises Done -> Done:
    var first_install_unmoved = (
        not record.previous_target and not record.link_moved
    )
    if not record.stop_begun or first_install_unmoved:
        return _finish(env, held)
    if not record.previous_target:
        raise Done.failure(
            Reason.NO_PREVIOUS_RELEASE,
            "a first install has no previous release to restore: nothing was"
            " changed",
        )
    var previous = record.previous_target.value()
    if not record.rb.serving_ok:
        var link = release_link(env, params)
        _restore(env, held, record, link, previous)
        _serving(env, record)
        mark(env, held, record, MARK_RB_SERVING_OK)
    return _finish(env, held)


def rollback[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], params: Params) -> Done:
    """Runs `rollback`."""
    var opened: Opened
    try:
        opened = open_state(env, params)
    except opening:
        return opening^
    if not opened.record:
        return Done.success_with(
            "there is no record: the rollback has finished, or prepare never"
            " wrote one"
        )
    var record = opened.record.take()
    var done: Done
    try:
        done = _go(env, params, opened.held, record)
    except early:
        done = early^
    if record.stop_begun:
        done.irreversible()
    return done^
