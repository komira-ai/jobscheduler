# =============================================================================
# prepare.mojo: `prepare`: look at the release link and the store, and write the
# record. It stops nothing, cordons no host and waits for no job: the update
# restarts the server in place.
#
# Ports crates/js-lease-server/src/update_hook/step/prepare.rs. In this order,
# each a read: (1) the lock and the record; a record of this update is a rerun,
# one whose stop is begun is refused (`state_invalid`: run `rollback`); (2) the
# release link: a symbolic link to a release directory beside the staged one,
# the one the params table names as the previous release, or no link at all on
# a first install; anything else halts (76, `state_invalid`); (3) the store's
# schema version, against the range this release runs on: no schema, or one
# older than this release's oldest, fails `schema_unsupported`; (4) the store's
# writer lock, probed without taking it: its holder is the running server,
# recorded so that `verify` can ask for another; nobody holding it is a stopped
# server, recorded as no holder. A store that does not answer either read
# defers (75, class environment, `store_unreachable`), having written nothing.
# A rerun with a record observes again and writes nothing.
# =============================================================================

from hostkeeper_hook import Outcome, StatFn

from .done import Done
from .params import Params
from .paths import parent, same_optional, same_path
from .ports import HookPorts, Schema, StoreUnreachable
from .reason import Reason
from .record import Record
from .step import (
    Env,
    open_state,
    release_link,
    save,
    store_down,
)


def _deferred(params: Params, why: StoreUnreachable) -> Done:
    """The store did not answer: nothing was done, try later."""
    var done = store_down(why)
    done.outcome = Outcome.DEFERRED
    done.report.retry_after_secs = Optional[UInt64](params.defer_retry_secs)
    return done^


def _shown(path: Optional[String]) -> String:
    """A path for a message, or `nothing`."""
    if path:
        return path.value()
    return "nothing"


def _link_target[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], params: Params, link: String) raises Done -> Optional[String]:
    """Where the release link points: a release directory beside the staged
    one, the previous release the params table names, or nothing on a first
    install. The staged release's own directory must be a declared one."""
    var releases = parent(params.staged_release)
    var declared = False
    if releases:
        var dir = releases.value()
        var link_dir = parent(link)
        var beside_link = link_dir and same_path(link_dir.value(), dir)
        if not beside_link and not same_path(dir, env.declaration.state_dir):
            for i in range(len(env.declaration.write_paths)):
                if same_path(env.declaration.write_paths[i], dir):
                    declared = True
    if not declared:
        raise Done.failure(
            Reason.BAD_PARAMS,
            "the staged release "
            + params.staged_release
            + " is not directly inside a declared release directory",
        )
    var dir = releases.value()
    var target: Optional[String]
    try:
        target = env.ports.target(link)
    except e:
        raise Done.halt(
            Reason.STATE_INVALID,
            link + " cannot be read as a symbolic link: " + String(e),
        )
    if target:
        var of = parent(target.value())
        if not of or not same_path(of.value(), dir):
            raise Done.halt(
                Reason.STATE_INVALID,
                link + " points outside the release directory " + dir,
            )
    if not same_optional(target, params.previous_release):
        raise Done.halt(
            Reason.STATE_INVALID,
            link
            + " points at "
            + _shown(target)
            + ", not at the previous release the params name ("
            + _shown(params.previous_release)
            + ")",
        )
    return target^


def _run[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], params: Params) raises Done -> Done:
    var opened = open_state(env, params)
    if opened.record and opened.record.value().stop_begun:
        raise Done.failure(
            Reason.STATE_INVALID,
            "the record says cutover has begun: run rollback",
        )
    # A record of a unit other than the declared one would be refused by every
    # later step, `rollback` and `cleanup` included, and never deleted.
    if params.unit != env.declaration.unit:
        raise Done.failure(
            Reason.BAD_PARAMS,
            "--unit "
            + params.unit
            + " is not the declared unit "
            + env.declaration.unit,
        )
    var link = release_link(env, params)
    var previous_target = _link_target(env, params, link)
    var record = Record(params, previous_target^)
    var schema: Schema
    try:
        schema = env.ports.schema()
    except e:
        raise _deferred(params, e)
    if schema.kind == Schema.RUNS:
        record.store_schema = Optional[UInt32](schema.found)
    elif schema.kind == Schema.MISSING:
        raise Done.failure(
            Reason.SCHEMA_UNSUPPORTED, "the store holds no schema"
        )
    elif schema.kind == Schema.TOO_OLD:
        raise Done.failure(
            Reason.SCHEMA_UNSUPPORTED,
            "the store's schema is version "
            + String(schema.found)
            + ", older than this release's "
            + String(schema.min),
        )
    try:
        var state = env.ports.writer()
        if state.is_held:
            record.holder = Optional[String](state.holder.copy())
    except e:
        raise _deferred(params, e)
    if opened.record:
        return Done.success_with(
            "the record of this update is there already and is kept"
        )
    save(env, opened.held, record)
    return Done.success()


def prepare[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], params: Params) -> Done:
    """Runs `prepare`."""
    try:
        return _run(env, params)
    except done:
        return done^
