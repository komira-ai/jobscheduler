# =============================================================================
# testing.mojo: what the tests of the hook share: a directory tree with a state
# directory, the declaration and the params of an update from 1.0.0 to 2.0.0,
# and one fake of every port that keeps one call log: the unit manager, the
# release link, the store, `/healthz`, a clock that moves only when a step
# pauses, and a kill point that can end a step at any point.
#
# Ports crates/js-lease-server/tests/update_hook/support.rs (the `Rig` and the
# fakes; the wrappers its tests put round them, `LimitedUnits`, `ScriptedLink`,
# `Scripted`, `ReadsFail`, `RealFails` and `Following`, are settings of
# `FakePorts` here).
#
# Differences from the Rust code:
# - the fakes are one struct, `FakePorts`, which implements every port, so that
#   one log keeps the calls in the order they were made;
# - a kill point that fires makes the step end with `Done.killed` where Rust
#   panics and the test catches it;
# - the scratch directory is made by `mkdtemp` and removed when the rig is
#   dropped.
# =============================================================================

from std.os import listdir, makedirs, remove, rmdir, symlink
from std.os.path import exists, isdir, islink, realpath
from std.tempfile import mkdtemp

from hostkeeper_hook import (
    Class,
    Outcome,
    DirStat,
    Held as _Held,
    OsError,
    PortError,
    Step,
    StatFn,
    UnitState,
    peek,
    real_path,
)

from .args import DEFAULT_UNIT
from .declaration import MIN_TIMEOUTS, Declaration
from .done import Done
from .params import Params
from .reason import Reason
from .ports import HealthError, HookPorts, Schema, StoreUnreachable, WriterState
from .record import Held, Record
from .step import Env
from .steps import run_step

comptime UNIT = DEFAULT_UNIT
"""The unit the declaration names."""
comptime START_MS: UInt64 = 1_000_000
"""The clock's time when a rig is made, in milliseconds."""
comptime RETRY_AFTER_SECS: UInt64 = 60
"""The retry hint a deferred `prepare` gives."""


struct AsRoot(Copyable, Movable, StatFn):
    """A state directory that is as the hook requires, whoever runs the test."""

    var mode: UInt32
    """The mode every directory has (0700, as required)."""

    def __init__(out self):
        self.mode = 0o700

    def stat(mut self, path: String, fd: Int32) raises OsError -> DirStat:
        """A directory of root's with the mode `mode`, for every path."""
        return DirStat(False, True, 0, 0, self.mode)


struct Shown(Copyable, Movable):
    """A unit state a stop or a start leads to, and after how many looks."""

    var active: String
    """`ActiveState`."""
    var sub: String
    """`SubState`."""
    var looks: Int
    """How many looks pass before the state is shown."""

    def __init__(out self, var active: String, var sub: String, looks: Int):
        self.active = active^
        self.sub = sub^
        self.looks = looks


struct Probe(Copyable, Movable):
    """An answer of the fake store's probe."""

    var unreachable: Bool
    """The probe does not answer."""
    var state: WriterState
    """What it found."""

    def __init__(out self, unreachable: Bool, var state: WriterState):
        self.unreachable = unreachable
        self.state = state^


def held(holder: String) -> Probe:
    """A lock held by `holder`."""
    return Probe(False, WriterState.held(holder.copy()))


def free() -> Probe:
    """A lock nobody holds."""
    return Probe(False, WriterState.free())


def unreachable() -> Probe:
    """A store that does not answer."""
    return Probe(True, WriterState.free())


struct LinkAnswer(Copyable, Movable):
    """One scripted read of the release link."""

    var fails: Bool
    """The read fails (`Invalid argument`)."""
    var target: Optional[String]
    """What it answers otherwise."""

    def __init__(out self, fails: Bool, var target: Optional[String]):
        self.fails = fails
        self.target = target^


struct HealthAnswer(Copyable, Movable):
    """An answer of `/healthz`."""

    var fails: Bool
    """There is no answer."""
    var status: Int
    """The status otherwise."""
    var why: String
    """The words of the failure."""

    def __init__(out self, fails: Bool, status: Int, var why: String):
        self.fails = fails
        self.status = status
        self.why = why^


def status(code: Int) -> HealthAnswer:
    """An answer with the status `code`."""
    return HealthAnswer(False, code, String())


def no_answer(why: String) -> HealthAnswer:
    """No answer, for the reason `why`."""
    return HealthAnswer(True, 0, why.copy())


struct FakePorts(HookPorts, Movable):
    """Every port of the hook, over memory: the unit manager, the release
    link, the store, `/healthz`, time and the kill points."""

    var log: List[String]
    """The calls that made a change, in order: `stop`, `start`,
    `relink <target>`. Looks (a unit's state, a link's target, a probe) are not
    in it."""
    # The unit manager.
    var active: String
    """`ActiveState` now."""
    var sub: String
    """`SubState` now."""
    var after_stop: Shown
    """The state a stop leads to, and after how many looks."""
    var after_start: Shown
    """The state a start leads to, and after how many looks."""
    var pending: Optional[Shown]
    """A state on its way."""
    var show_fails: Bool
    """Every `show` fails."""
    var stop_fails: Bool
    """`stop_no_block` fails."""
    var start_fails: Bool
    """`start` fails."""
    var show_allowed: Int
    """`show` answers this many more looks and fails every look after; -1
    never fails so."""
    var shows: Int
    """How many looks at the unit were made."""
    var show_from: Int
    """From this look on (counted from 1; 0 never) `show` answers
    `show_then_*`."""
    var show_then_fails: Bool
    """The scripted answer is a failure."""
    var show_then_active: String
    """The scripted `ActiveState`."""
    var show_then_sub: String
    """The scripted `SubState`."""
    # The release link.
    var link_target: Optional[String]
    """Where it points; none when there is no link."""
    var read_fails: Bool
    """Reading it fails: the path is not a symbolic link."""
    var relink_fails: Bool
    """Moving it fails."""
    var link_script: List[LinkAnswer]
    """The first reads, answered from here, in order."""
    var link_reads: Int
    """How many reads the script did not answer."""
    var reads_fail_from: Int
    """From this read on (counted from 1; 0 never) reads fail."""
    var real_fails_for: Optional[String]
    """Resolving this path fails."""
    # The store.
    var probes: List[Probe]
    """The answers still to give, the last one given forever."""
    var probed: Int
    """How many probes were made."""
    var schema_unreachable: Bool
    """The schema read does not answer."""
    var schema_answer: Schema
    """The schema's answer."""
    var follows: Bool
    """The store's lock follows the unit: nobody holds it while the unit is
    not active, `new` while it runs with the link on `follow_staged`, `prev`
    otherwise."""
    var follow_staged: String
    """The staged release of `follows`."""
    # `/healthz`.
    var answers: List[HealthAnswer]
    """The answers still to give, the last one given forever."""
    var looked: Int
    """How many looks were made."""
    # Time and the kill points.
    var now: UInt64
    """Milliseconds since the epoch."""
    var pauses: Int
    """How many pauses were made."""
    var points: Int
    """The kill points passed since the last arm or disarm."""
    var kill_at: Int
    """The kill point to end at (from 1); 0 for none."""

    def __init__(out self):
        self.log = List[String]()
        self.active = "active"
        self.sub = "running"
        self.after_stop = Shown("inactive", "dead", 0)
        self.after_start = Shown("active", "running", 0)
        self.pending = None
        self.show_fails = False
        self.stop_fails = False
        self.start_fails = False
        self.show_allowed = -1
        self.shows = 0
        self.show_from = 0
        self.show_then_fails = False
        self.show_then_active = String()
        self.show_then_sub = String()
        self.link_target = None
        self.read_fails = False
        self.relink_fails = False
        self.link_script = List[LinkAnswer]()
        self.link_reads = 0
        self.reads_fail_from = 0
        self.real_fails_for = None
        self.probes = List[Probe]()
        self.probes.append(held("old"))
        self.probed = 0
        self.schema_unreachable = False
        self.schema_answer = Schema.runs(2)
        self.follows = False
        self.follow_staged = String()
        self.answers = List[HealthAnswer]()
        self.answers.append(status(200))
        self.looked = 0
        self.now = START_MS
        self.pauses = 0
        self.points = 0
        self.kill_at = 0

    def set_state(mut self, active: String, sub: String):
        """Sets the unit's state now."""
        self.active = active.copy()
        self.sub = sub.copy()
        self.pending = None

    def answer(mut self, var probes: List[Probe]):
        """Answers `probes` in order, then the last of them forever."""
        self.probes = probes^

    def arm(mut self, n: Int):
        """Counts from zero again and ends the step at the `n`th kill point
        (from 1) of the next run."""
        self.points = 0
        self.kill_at = n

    def disarm(mut self):
        """Counts from zero again and never ends a step."""
        self.points = 0
        self.kill_at = 0

    # The unit manager.

    def show(mut self, unit: String) raises PortError -> UnitState:
        """The unit's state: a stop or a start moves it after the looks it is
        set to take."""
        if self.show_fails:
            raise PortError.command("systemctl: exit status 1")
        if self.show_allowed == 0:
            raise PortError.command("systemctl: exit status 1")
        if self.show_allowed > 0:
            self.show_allowed -= 1
        if self.pending:
            var next = self.pending.take()
            if next.looks == 0:
                self.active = next.active.copy()
                self.sub = next.sub.copy()
            else:
                next.looks -= 1
                self.pending = Optional[Shown](next^)
        self.shows += 1
        if self.show_from > 0 and self.shows >= self.show_from:
            if self.show_then_fails:
                raise PortError.command("systemctl: gone")
            return UnitState(self.show_then_active.copy(), self.show_then_sub.copy())
        return UnitState(self.active.copy(), self.sub.copy())

    def stop_no_block(mut self, unit: String) raises PortError:
        """Begins a stop: the unit reaches `after_stop`."""
        self.log.append("stop")
        if self.stop_fails:
            raise PortError.command("systemctl: exit status 5")
        self.pending = Optional[Shown](
            Shown(
                self.after_stop.active.copy(),
                self.after_stop.sub.copy(),
                self.after_stop.looks,
            )
        )

    def start(mut self, unit: String) raises PortError:
        """Begins a start: the unit reaches `after_start`."""
        self.log.append("start")
        if self.start_fails:
            raise PortError.command("systemctl: exit status 1")
        self.pending = Optional[Shown](
            Shown(
                self.after_start.active.copy(),
                self.after_start.sub.copy(),
                self.after_start.looks,
            )
        )

    def is_active(mut self, unit: String) raises PortError -> Bool:
        """The server's hook reads a unit with `show`, never with this."""
        raise PortError.command("the server's hook reads a unit with show")

    # The release link.

    def target(mut self, link: String) raises PortError -> Optional[String]:
        """Where the link points."""
        if len(self.link_script) > 0:
            var answer = self.link_script.pop(0)
            if answer.fails:
                raise PortError.io("Invalid argument (os error 22)")
            return answer.target.copy()
        self.link_reads += 1
        if self.read_fails or (
            self.reads_fail_from > 0 and self.link_reads >= self.reads_fail_from
        ):
            raise PortError.io("Invalid argument (os error 22)")
        return self.link_target.copy()

    def relink(mut self, link: String, target: String) raises PortError:
        """Points the link at `target`."""
        self.log.append("relink " + target)
        if self.relink_fails:
            raise PortError.io("Permission denied (os error 13)")
        self.link_target = Optional[String](target.copy())

    def real(mut self, path: String) raises PortError -> Optional[String]:
        """The real path on the test's own scratch directory, as on the
        machine."""
        if self.real_fails_for and self.real_fails_for.value() == path:
            raise PortError.io("Permission denied (os error 13)")
        try:
            return real_path(path)
        except e:
            raise PortError.io(String(e))

    # The store.

    def writer(mut self) raises StoreUnreachable -> WriterState:
        """The probe of the writer lock, from the queue (or following the
        unit)."""
        self.probed += 1
        if self.follows:
            if self.active != "active":
                return WriterState.free()
            if self.link_target and self.link_target.value() == self.follow_staged:
                return WriterState.held("new")
            return WriterState.held("prev")
        if len(self.probes) == 0:
            raise StoreUnreachable()
        var probe = self.probes[0].copy()
        if len(self.probes) > 1:
            _ = self.probes.pop(0)
        if probe.unreachable:
            raise StoreUnreachable()
        return probe.state.copy()

    def schema(mut self) raises StoreUnreachable -> Schema:
        """The schema's answer."""
        if self.schema_unreachable:
            raise StoreUnreachable()
        return self.schema_answer.copy()

    # `/healthz`.

    def status(mut self) raises HealthError -> Int:
        """The next answer, the last one forever."""
        self.looked += 1
        if len(self.answers) == 0:
            raise HealthError("/healthz was asked with no answer set")
        var answer = self.answers[0].copy()
        if len(self.answers) > 1:
            _ = self.answers.pop(0)
        if answer.fails:
            raise HealthError(answer.why.copy())
        return answer.status

    # Time.

    def now_ms(mut self) -> UInt64:
        """The clock's reading."""
        return self.now

    def pause_ms(mut self, ms: UInt64):
        """Moves the clock by `ms`: nothing sleeps."""
        self.pauses += 1
        self.now += ms

    # The kill points.

    def killed(mut self) -> Bool:
        """Counts a kill point; true at the one the rig is armed for."""
        self.points += 1
        return self.kill_at == self.points


def _remove_tree(path: String):
    """Removes `path` and everything under it (a link is removed, not
    followed); what cannot be removed is left."""
    try:
        if islink(path) or not isdir(path):
            remove(path)
            return
        var names = listdir(path)
        for i in range(len(names)):
            _remove_tree(path + "/" + names[i])
        rmdir(path)
    except:
        pass


struct Rig(Movable):
    """An update from release 1.0.0 to 2.0.0 of a server running as `UNIT`,
    over fakes: the unit is up on 1.0.0, the link points there, the store
    answers schema 2 and the lock is held by `old`, `/healthz` answers 200."""

    var root: String
    """The scratch tree: `releases/1.0.0`, `releases/2.0.0`, `link`, `state`."""
    var env: Env[FakePorts, AsRoot]
    """The environment of a step over the fakes (`env.ports` is the fakes,
    `env.declaration` the declaration)."""
    var params: Params
    """The params of the update."""

    def __init__(out self, first_install: Bool = False) raises:
        """A rig in a directory of its own. With `first_install`: no previous
        release, no link, the unit down, nobody holding the lock."""
        # Everything that can raise comes before the first field is set.
        var root = realpath(mkdtemp())
        for sub in ["releases/1.0.0", "releases/2.0.0", "link", "state"]:
            makedirs(root + "/" + String(sub), exist_ok=True)
        var declaration = Declaration(
            root + "/state",
            String(UNIT),
            [
                root + "/releases",
                root + "/link",
                root + "/state",
            ],
            MIN_TIMEOUTS,
        )
        var params = Params(
            root + "/releases/2.0.0",
            Optional[String](root + "/releases/1.0.0"),
            "2.0.0",
            Optional[String]("1.0.0"),
            RETRY_AFTER_SECS,
            Optional[String](root + "/link/current"),
            String(UNIT),
        )
        var ports = FakePorts()
        ports.link_target = Optional[String](root + "/releases/1.0.0")
        if first_install:
            params.previous_release = None
            params.previous_version = None
            ports.link_target = None
            ports.set_state("inactive", "dead")
            ports.answer([free()])
        self.root = root^
        self.params = params^
        self.env = Env(ports^, declaration^, AsRoot())

    def __deinit__(deinit self):
        _remove_tree(self.root)

    @staticmethod
    def first_install() raises -> Rig:
        """A first install of 2.0.0: no previous release, no link, the unit
        down, nobody holding the lock."""
        return Rig(True)

    def fakes(mut self) -> ref [origin_of(self.env.ports)] FakePorts:
        """The fakes, to set what they answer. Tests assign through this and
        not through `env.ports`: Mojo 1.3.0's `mojo build` segfaults on
        assigning a field of `env.ports`, a field of the generic `Env`."""
        return self.env.ports

    def path(self, rel: String) -> String:
        """A path in the rig's tree."""
        return self.root + "/" + rel

    def aliased(self, rel: String) raises -> String:
        """The release directory `rel` (`1.0.0`, `2.0.0`) spelt through a
        symbolic link to the releases directory (`<root>/aliased ->
        releases`), as `/var/lib/x` is `/private/var/lib/x` on macOS: the same
        directory by another name."""
        var aliased = self.path("aliased")
        if not exists(aliased):
            symlink("releases", aliased)
        return aliased + "/" + rel

    def staged(self) -> String:
        """The staged release."""
        return self.params.staged_release.copy()

    def previous(self) -> String:
        """The previous release."""
        return self.path("releases/1.0.0")

    def run(mut self, step: Step) -> Done:
        """Runs `step` to its end."""
        return run_step(step, self.env, self.params)

    def run_killed_at(mut self, step: Step, n: Int) -> Optional[Done]:
        """Runs `step`, killed at its `n`th kill point: none when it was
        killed there, its ending when it ended before."""
        self.env.ports.arm(n)
        var done = self.run(step)
        self.env.ports.disarm()
        if done.killed:
            return None
        return Optional[Done](done^)

    def record(mut self) raises -> Optional[Record]:
        """The record as it is on disk."""
        return peek[Record](self.env.declaration.state_dir, self.env.stat)

    def prepared(self, holder: Optional[String]) -> Record:
        """The record `prepare` writes for this rig, with `holder`."""
        var record = Record(self.params, self.params.previous_release.copy())
        record.holder = holder.copy()
        record.store_schema = Optional[UInt32](2)
        return record^

    def put(mut self, record: Record) raises:
        """Puts `record` on disk as the record."""
        var lock = Held.open(self.env.declaration.state_dir, self.env.stat)
        lock.save(record)

    def calls(mut self) -> List[String]:
        """The calls made, and forgets them."""
        # `clear()` and not `self.env.ports.log = List[String]()`: Mojo 1.3.0's
        # `mojo precompile` segfaults (exit 139, no diagnostic) on an
        # assignment to a field of a field of a generic struct's parameter-typed
        # member, here `env.ports.log` with `env: Env[FakePorts, AsRoot]`.
        var out = self.env.ports.log.copy()
        self.env.ports.log.clear()
        return out^

    def relink_to(self, target: String) -> String:
        """`relink <target>`, as the log says it."""
        return "relink " + target


def assert_ends(done: Done, outcome: Outcome, reason: Reason, class_: Class) raises:
    """Asserts how a step ended: exit status, reason and class."""
    if done.outcome != outcome:
        raise Error("outcome " + String(done.outcome.code()) + ": " + done.report.to_line())
    if not done.report.reason or done.report.reason.value() != reason:
        raise Error("reason is not " + String(reason.as_str()) + ": " + done.report.to_line())
    if done.report.class_ != class_:
        raise Error("class: " + done.report.to_line())


def assert_success(done: Done) raises:
    """Asserts that a step ended with exit 0."""
    if done.outcome != Outcome.SUCCESS:
        raise Error("not a success: " + done.report.to_line())


def cut_rig() raises -> Rig:
    """A rig whose `prepare` has run on a server holding the lock as `old`,
    with the store set to release the lock after the stop."""
    var rig = Rig()
    rig.put(rig.prepared(Optional[String]("old")))
    rig.env.ports.answer([held("old"), free()])
    return rig^


def stopped_calls(rig: Rig) -> List[String]:
    """The calls of a `cutover` that stops, moves the link and starts."""
    var out = List[String]()
    out.append("stop")
    out.append(rig.relink_to(rig.staged()))
    out.append("start")
    return out^


def calls_are(mut rig: Rig, *expected: String) -> Bool:
    """Whether the calls made (forgotten now) are exactly `expected`."""
    var got = rig.calls()
    if len(got) != len(expected):
        return False
    for i in range(len(got)):
        if got[i] != expected[i]:
            return False
    return True


def after_cutover() raises -> Rig:
    """A rig as `cutover` leaves it: the unit up on the staged release, the
    link there, the lock held by `new`, and the record saying that the stop,
    the move and the start were begun."""
    var rig = Rig()
    rig.put(committed(rig))
    rig.env.ports.link_target = Optional[String](rig.staged())
    rig.env.ports.answer([held("new")])
    return rig^


def committed(rig: Rig) -> Record:
    """The record of an update that went wrong after the commit."""
    var record = rig.prepared(Optional[String]("old"))
    record.stop_begun = True
    record.link_moved = True
    record.start_issued = True
    return record^
