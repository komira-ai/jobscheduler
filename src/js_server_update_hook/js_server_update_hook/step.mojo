# =============================================================================
# step.mojo: what the steps of the hook share: the environment, the lock and the
# record, the marks, the release link, the unit's life, the bounded waits and
# the endings.
#
# Ports crates/js-lease-server/src/update_hook/step/mod.rs (everything in it but
# `run`, which is in `steps.mojo`). A step is a function of an `Env` and the
# params table, and ends as a `Done`: the status and the last line. It takes the
# state directory's lock first, loads the record and holds it to the rules, and
# only then looks at the machine. Every change to the record or through a port
# passes a kill point first (`point`), so a test can end the step at any of
# them and run it again. The waits look every `POLL_SECS` until a bound counted
# on the ports' clock, so a test steps time and nothing sleeps.
#
# Differences from the Rust code:
# - the ports, the declaration and the way a directory is looked at are owned by
#   the `Env`, which is a generic struct over the ports and the looker;
# - a step's early ending is a raised `Done` (typed, `raises Done`), where Rust
#   returns `Err(Done)`;
# - a mark is named by a number (`MARK_*`) where Rust passes a closure.
# =============================================================================

from hostkeeper_hook import (
    POLL_SECS,
    START_WAIT_SECS,
    Class,
    Outcome,
    PortError,
    StatFn,
    is_plain,
    points_at,
)

from .declaration import LOCK_WAIT_SECS, Declaration
from .done import Done
from .params import Params
from .paths import parent, same_path, starts_with
from .ports import HookPorts, StoreUnreachable, WriterState
from .reason import Reason
from .record import Held, Record, StateError, validate, Invalid


struct Env[P: HookPorts, S: StatFn](Movable):
    """Everything a step touches."""

    var ports: Self.P
    """The unit manager, the release link, the store, `/healthz`, time and the
    kill points."""
    var declaration: Declaration
    """The hook's declaration."""
    var stat: Self.S
    """How a directory of the state directory's path is looked at."""

    def __init__(
        out self, var ports: Self.P, var declaration: Declaration, var stat: Self.S
    ):
        self.ports = ports^
        self.declaration = declaration^
        self.stat = stat^


comptime MARK_STOP_BEGUN = 0
"""`stop_begun` of the record."""
comptime MARK_LINK_MOVED = 1
"""`link_moved` of the record."""
comptime MARK_START_ISSUED = 2
"""`start_issued` of the record."""
comptime MARK_RB_STOP_BEGUN = 3
"""`rb.stop_begun` of the record."""
comptime MARK_RB_LINK_RESTORED = 4
"""`rb.link_restored` of the record."""
comptime MARK_RB_START_ISSUED = 5
"""`rb.start_issued` of the record."""
comptime MARK_RB_SERVING_OK = 6
"""`rb.serving_ok` of the record."""


def store_down(why: StoreUnreachable) -> Done:
    """The store did not answer: exit 1, class environment."""
    return Done.environment(Reason.STORE_UNREACHABLE, String(why))


def state_failure(error: StateError) -> Done:
    """The state directory, the lock or the record is not as the hook
    requires."""
    return Done.failure(error.reason[Record](), String(error))


def point[P: HookPorts, S: StatFn](mut env: Env[P, S]) raises Done:
    """A kill point: a no-op on the machine; a test's ends the step here."""
    if env.ports.killed():
        raise Done.kill()


struct Opened(Movable):
    """The state directory, locked, and the record in it."""

    var held: Held
    """The lock, released when this is dropped."""
    var record: Optional[Record]
    """The record, none if there is none."""

    def __init__(out self, var held: Held, var record: Optional[Record]):
        self.held = held^
        self.record = record^


def _take[
    P: HookPorts, S: StatFn
](mut env: Env[P, S]) raises Done -> Held:
    """Takes the state directory's lock."""
    try:
        return Held.open(env.declaration.state_dir, env.stat)
    except e:
        raise state_failure(e)


def _load[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], params: Params, mut held: Held) raises Done -> Optional[Record]:
    """Loads the record under the lock and holds it to the rules."""
    var record: Optional[Record]
    try:
        record = held.load()
    except e:
        raise state_failure(e)
    if record:
        try:
            validate(record.value(), env.declaration, params)
        except invalid:
            raise state_failure(StateError.invalid(String(invalid)))
    return record^


def open_state[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], params: Params) raises Done -> Opened:
    """Takes the lock, loads the record and holds it to the rules."""
    var held = _take(env)
    var record = _load(env, params, held)
    return Opened(held^, record^)


struct OpenedRecord(Movable):
    """The state directory, locked, and the record that must be in it."""

    var held: Held
    """The lock, released when this is dropped."""
    var record: Record
    """The record."""

    def __init__(out self, var held: Held, var record: Record):
        self.held = held^
        self.record = record^


def open_record[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], params: Params) raises Done -> OpenedRecord:
    """`open_state` for a step that needs a record."""
    var held = _take(env)
    var record = _load(env, params, held)
    if not record:
        raise Done.failure(
            Reason.STATE_INVALID, "there is no record: prepare has not run"
        )
    return OpenedRecord(held^, record.take())


def save[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], held: Held, record: Record) raises Done:
    """Makes `record` the record, after a kill point."""
    point(env)
    try:
        held.save(record)
    except e:
        raise state_failure(e)


def _set(mut record: Record, which: Int):
    """Sets the mark `which`."""
    if which == MARK_STOP_BEGUN:
        record.stop_begun = True
    elif which == MARK_LINK_MOVED:
        record.link_moved = True
    elif which == MARK_START_ISSUED:
        record.start_issued = True
    elif which == MARK_RB_STOP_BEGUN:
        record.rb.stop_begun = True
    elif which == MARK_RB_LINK_RESTORED:
        record.rb.link_restored = True
    elif which == MARK_RB_START_ISSUED:
        record.rb.start_issued = True
    else:
        record.rb.serving_ok = True


def mark[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], held: Held, mut record: Record, which: Int) raises Done:
    """Sets a mark in the record, durably, before the act it names."""
    var next = record.copy()
    _set(next, which)
    save(env, held, next)
    record = next^


def release_link[
    P: HookPorts, S: StatFn
](env: Env[P, S], params: Params) raises Done -> String:
    """The release link `--release-link` names, held to its rules: plain,
    directly inside a declared directory other than the state directory (never
    one itself: the swap writes the link's parent), and in neither release."""
    if not params.release_link:
        raise Done.failure(Reason.BAD_PARAMS, "--release-link is required")
    var link = params.release_link.value()
    var declared = False
    var dir = parent(link)
    if dir and not same_path(dir.value(), env.declaration.state_dir):
        for i in range(len(env.declaration.write_paths)):
            if same_path(env.declaration.write_paths[i], dir.value()):
                declared = True
    var in_release = starts_with(link, params.staged_release)
    if params.previous_release and starts_with(link, params.previous_release.value()):
        in_release = True
    if is_plain(link) and declared and not in_release:
        return link^
    raise Done.failure(
        Reason.BAD_PARAMS,
        "the release link "
        + link
        + " is not directly inside a declared directory other than the state"
        " directory",
    )


struct Life(Equatable, ImplicitlyCopyable):
    """What the unit manager says of a unit, in the ways that matter here."""

    var _value: Int

    comptime UP = Life(0)
    """`active`."""
    comptime DOWN = Life(1)
    """`inactive`, or `failed`: no process."""
    comptime CRASHED = Life(2)
    """Waiting to be started again after a crash (`auto-restart`): it ran and
    died."""
    comptime MOVING = Life(3)
    """`activating`, `reloading`, `deactivating` and the like: on its way
    somewhere."""

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value


def life[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], unit: String, reason: Reason) raises Done -> Life:
    """The unit's `Life`; a failure to read it ends the step with `reason`,
    class environment."""
    try:
        var state = env.ports.show(unit)
        if state.sub == "auto-restart":
            return Life.CRASHED
        if state.active == "active":
            return Life.UP
        if state.active == "inactive" or state.active == "failed":
            return Life.DOWN
        return Life.MOVING
    except e:
        raise Done.environment(
            reason, "cannot read the state of " + unit + ": " + String(e)
        )


struct Bound(Copyable, Movable):
    """A bound on a wait, counted on the ports' clock from when it is made."""

    var began_ms: UInt64
    """The clock when the bound was made."""
    var bound_ms: UInt64
    """How long it lasts."""

    def __init__(out self, began_ms: UInt64, bound_ms: UInt64):
        self.began_ms = began_ms
        self.bound_ms = bound_ms


def bound_secs[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], secs: UInt64) -> Bound:
    """A bound of `secs` seconds from now."""
    return Bound(env.ports.now_ms(), secs * 1000)


def passed[P: HookPorts, S: StatFn](mut env: Env[P, S], bound: Bound) -> Bool:
    """Whether the bound has passed: the wait looks no more."""
    var now = env.ports.now_ms()
    var spent = UInt64(0)
    if now > bound.began_ms:
        spent = now - bound.began_ms
    return spent >= bound.bound_ms


def pause[P: HookPorts, S: StatFn](mut env: Env[P, S]):
    """The pause between two looks."""
    env.ports.pause_ms(POLL_SECS * 1000)


def stop[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], unit: String, secs: UInt64) raises Done:
    """Stops `unit` unless it is down, and waits up to `secs` for it to be:
    `inactive` or `failed`."""
    if life(env, unit, Reason.STOP_FAILED) == Life.DOWN:
        return
    point(env)
    try:
        env.ports.stop_no_block(unit)
    except e:
        raise Done.failure(
            Reason.STOP_FAILED, "cannot stop " + unit + ": " + String(e)
        )
    var bound = bound_secs(env, secs)
    while True:
        if life(env, unit, Reason.STOP_FAILED) == Life.DOWN:
            return
        if passed(env, bound):
            raise Done.failure(
                Reason.STOP_FAILED,
                unit + " did not stop in " + String(secs) + " s",
            )
        pause(env)


def wait_free[P: HookPorts, S: StatFn](mut env: Env[P, S]) raises Done:
    """Waits up to `LOCK_WAIT_SECS` for nobody to hold the store's writer
    lock: the stopped server's session lets it go when its connection closes.
    A holder at the bound is `lock_not_released`, a store that did not answer
    the last probe `store_unreachable`, both class environment."""
    var bound = bound_secs(env, LOCK_WAIT_SECS)
    while True:
        var last = Done.success()
        try:
            var state = env.ports.writer()
            if not state.is_held:
                return
            last = Done.environment(
                Reason.LOCK_NOT_RELEASED,
                "the unit is down and "
                + state.holder
                + " still holds the store's writer lock after "
                + String(LOCK_WAIT_SECS)
                + " s",
            )
        except e:
            last = store_down(e)
        if passed(env, bound):
            raise last^
        pause(env)


def start[P: HookPorts, S: StatFn](mut env: Env[P, S], unit: String) raises Done:
    """Starts `unit` unless it is up, and waits up to `START_WAIT_SECS` for it
    to be `active`. A unit that is down or crashed after the start ran and
    died: `start_failed`, as is one still on its way at the bound."""
    if life(env, unit, Reason.START_FAILED) == Life.UP:
        return
    point(env)
    try:
        env.ports.start(unit)
    except e:
        raise Done.failure(
            Reason.START_FAILED, "cannot start " + unit + ": " + String(e)
        )
    var bound = bound_secs(env, START_WAIT_SECS)
    while True:
        var state = life(env, unit, Reason.START_FAILED)
        if state == Life.UP:
            return
        if state == Life.DOWN or state == Life.CRASHED:
            raise Done.failure(
                Reason.START_FAILED, unit + " ran and stopped after its start"
            )
        if passed(env, bound):
            raise Done.failure(
                Reason.START_FAILED,
                unit
                + " was not active "
                + String(START_WAIT_SECS)
                + " s after its start",
            )
        pause(env)


def relink[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], link: String, target: String) raises Done:
    """Points the release link at `target`, unless it points there already."""
    var now: Optional[String]
    try:
        now = env.ports.target(link)
    except e:
        raise Done.failure(
            Reason.LINK_FAILED, "cannot read " + link + ": " + String(e)
        )
    if now and same_path(now.value(), target):
        return
    point(env)
    try:
        env.ports.relink(link, target)
    except e:
        raise Done.failure(
            Reason.LINK_FAILED,
            "cannot point " + link + " at " + target + ": " + String(e),
        )


def on[
    P: HookPorts, S: StatFn
](mut env: Env[P, S], link: String, release: String) raises Done -> Bool:
    """Whether `link` points at `release`: the two are one directory by their
    real paths, however each is spelt (see `points_at`)."""
    try:
        return points_at(env.ports, link, release)
    except e:
        raise Done.failure(
            Reason.LINK_FAILED, "cannot read " + link + ": " + String(e)
        )
