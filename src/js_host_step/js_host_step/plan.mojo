# =============================================================================
# plan.mojo: the planner and the executor.
#
# The port of `crates/js-host-step/src/plan.rs`. A `Planner` looks at a host
# (read only) and records only the `Step`s that would change it; `execute`
# prints the plan (`Mode.DRY_RUN`) or carries it out (`Mode.APPLY`).
#
# A Rust `&dyn Host` is a generic `H: Host` each call takes as `mut host`
# (a fake host records the commands it runs), and a Rust `io::Write` is a
# `Sink`. What `Debug` printed in Rust is what `write_to` writes here: a
# step's file bytes are shown by their count, never by value.
# =============================================================================

from .consts import DRY_RUN_NOTE, GETENT, NOTHING_TO_DO, SYSTEMCTL, USERADD
from .host import Cmd, Host, HostError, Ids, Kind, Meta, RunOutput, _list_text, _quote, octal4

# The id a lookup that found nobody is compared as: no file has it (`u32::MAX`).
comptime _NO_ID: Int = 4294967295


struct Mode(Equatable, ImplicitlyCopyable):
    """Whether a plan is printed or carried out."""

    var _v: Int

    comptime DRY_RUN = Mode(0)
    """Print each step; change nothing."""
    comptime APPLY = Mode(1)
    """Carry each step out, printing it first."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct Account(Copyable, Equatable, Movable, Writable):
    """A user and a group, by name; the ids are looked up when they are needed,
    so a plan can name a user it is about to create."""

    var user: String
    """The user."""
    var group: String
    """The group."""

    def __init__(out self, user: String, group: String):
        """The account `user` and `group`."""
        self.user = user
        self.group = group

    @staticmethod
    def root() -> Account:
        """`root:root`."""
        return Account("root", "root")

    def __eq__(self, other: Self) -> Bool:
        return self.user == other.user and self.group == other.group

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Account { user: "root", group: "root" }`."""
        writer.write("Account { user: ", _quote(self.user), ", group: ", _quote(self.group), " }")


struct UnitVerb(Equatable, ImplicitlyCopyable, Writable):
    """What a systemctl step does."""

    var _v: Int

    comptime DAEMON_RELOAD = UnitVerb(0)
    """`daemon-reload`, no units."""
    comptime ENABLE = UnitVerb(1)
    """`enable`."""
    comptime START = UnitVerb(2)
    """`start`."""
    comptime RESTART = UnitVerb(3)
    """`restart`."""
    comptime DISABLE_NOW = UnitVerb(4)
    """`disable --now`."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def words(self) -> List[String]:
        """The words systemctl takes for this verb."""
        if self._v == 0:
            return ["daemon-reload"]
        if self._v == 1:
            return ["enable"]
        if self._v == 2:
            return ["start"]
        if self._v == 3:
            return ["restart"]
        return ["disable", "--now"]

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the Rust variant (`DaemonReload`, `Enable`,
        `Start`, `Restart` or `DisableNow`)."""
        if self._v == 0:
            writer.write("DaemonReload")
        elif self._v == 1:
            writer.write("Enable")
        elif self._v == 2:
            writer.write("Start")
        elif self._v == 3:
            writer.write("Restart")
        else:
            writer.write("DisableNow")


def _unit_cmd(verb: UnitVerb, units: List[String]) -> Cmd:
    """The systemctl command of a unit step; the units come after `--`, so a
    name that starts with a hyphen is not read as an option."""
    var cmd = Cmd(SYSTEMCTL).add_args(verb.words())
    if len(units) == 0:
        return cmd^
    return cmd.arg("--").add_args(units)


struct Step(Copyable, Equatable, Movable, Writable):
    """One change to a host: a directory, a file, no file, a user, a systemctl
    action or a program. What it writes as text shows the length of a file's
    bytes, never the bytes: a plan that is formatted by an assertion or a log
    line cannot show a secret."""

    var _tag: Int
    var path: String
    """Where (a directory, a file or a file to be absent)."""
    var mode: Int
    """The permission bits (a directory or a file)."""
    var owner: Account
    """The owner (a directory or a file)."""
    var bytes: List[UInt8]
    """The content of a file; never printed."""
    var name: String
    """The name of a user."""
    var home: String
    """The home directory a user is recorded with."""
    var verb: UnitVerb
    """The systemctl action of a unit step."""
    var units: List[String]
    """The units of a unit step, none for a reload."""
    var cmd: Cmd
    """The program of a run step."""

    def __init__(
        out self,
        tag: Int,
        path: String,
        mode: Int,
        owner: Account,
        bytes: List[UInt8],
        name: String,
        home: String,
        verb: UnitVerb,
        units: List[String],
        cmd: Cmd,
    ):
        self._tag = tag
        self.path = path
        self.mode = mode
        self.owner = owner.copy()
        self.bytes = bytes.copy()
        self.name = name
        self.home = home
        self.verb = verb
        self.units = units.copy()
        self.cmd = cmd.copy()

    @staticmethod
    def Dir(path: String, mode: Int, owner: Account) -> Step:
        """A directory with this mode and owner."""
        return Step(0, path, mode, owner, List[UInt8](), "", "", UnitVerb.ENABLE, List[String](), Cmd(""))

    @staticmethod
    def File(path: String, mode: Int, owner: Account, bytes: List[UInt8]) -> Step:
        """A file with these bytes, mode and owner. The bytes are never
        printed."""
        return Step(1, path, mode, owner, bytes, "", "", UnitVerb.ENABLE, List[String](), Cmd(""))

    @staticmethod
    def Absent(path: String) -> Step:
        """No file at `path`."""
        return Step(2, path, 0, Account.root(), List[UInt8](), "", "", UnitVerb.ENABLE, List[String](), Cmd(""))

    @staticmethod
    def User(name: String, home: String) -> Step:
        """A system user (and a group of its name), with no login and no home
        made."""
        return Step(3, "", 0, Account.root(), List[UInt8](), name, home, UnitVerb.ENABLE, List[String](), Cmd(""))

    @staticmethod
    def Unit(verb: UnitVerb, units: List[String]) -> Step:
        """A systemctl action on `units`."""
        return Step(4, "", 0, Account.root(), List[UInt8](), "", "", verb, units, Cmd(""))

    @staticmethod
    def Run(cmd: Cmd) -> Step:
        """A program."""
        return Step(5, "", 0, Account.root(), List[UInt8](), "", "", UnitVerb.ENABLE, List[String](), cmd)

    def describe(self) -> String:
        """The step's line in a plan: names, sizes and modes only."""
        if self._tag == 0:
            return "mkdir " + self.path + " mode " + octal4(self.mode) + " owner " + self.owner.user + ":" + self.owner.group
        if self._tag == 1:
            return (
                "write " + self.path + " mode " + octal4(self.mode) + " owner " + self.owner.user + ":"
                + self.owner.group + " (" + String(len(self.bytes)) + " bytes)"
            )
        if self._tag == 2:
            return "remove " + self.path
        if self._tag == 3:
            return "useradd " + self.name + " (system user and group, home " + self.home + ", no login)"
        if self._tag == 4:
            return "systemctl " + " ".join(_unit_cmd(self.verb, self.units).arguments)
        return "run " + self.cmd.line()

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 0:
            return self.path == other.path and self.mode == other.mode and self.owner == other.owner
        if self._tag == 1:
            return (
                self.path == other.path and self.mode == other.mode and self.owner == other.owner
                and self.bytes == other.bytes
            )
        if self._tag == 2:
            return self.path == other.path
        if self._tag == 3:
            return self.name == other.name and self.home == other.home
        if self._tag == 4:
            return self.verb == other.verb and self.units == other.units
        return self.cmd == other.cmd

    def write_to(self, mut writer: Some[Writer]):
        """Writes the derived `Debug` text of the Rust step, with a file's
        bytes shown as `N bytes`: `Dir { path: "/d", mode: 0700, owner: ... }`."""
        if self._tag == 0:
            writer.write(
                "Dir { path: ", _quote(self.path), ", mode: ", octal4(self.mode), ", owner: ", self.owner, " }"
            )
        elif self._tag == 1:
            writer.write(
                "File { path: ", _quote(self.path), ", mode: ", octal4(self.mode), ", owner: ", self.owner,
                ", bytes: ", len(self.bytes), " bytes }",
            )
        elif self._tag == 2:
            writer.write("Absent { path: ", _quote(self.path), " }")
        elif self._tag == 3:
            writer.write("User { name: ", _quote(self.name), ", home: ", _quote(self.home), " }")
        elif self._tag == 4:
            writer.write("Unit { verb: ", self.verb, ", units: ", _list_text(self.units), " }")
        else:
            writer.write("Run(", self.cmd, ")")


struct Plan(Copyable, Equatable, Movable, Writable):
    """The steps a host needs, in order."""

    var steps: List[Step]
    """The steps."""

    def __init__(out self):
        """A plan with no steps."""
        self.steps = List[Step]()

    def __init__(out self, var steps: List[Step]):
        """A plan of these steps."""
        self.steps = steps^

    def __eq__(self, other: Self) -> Bool:
        return self.steps == other.steps

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Plan { steps: [<step>, <step>] }`."""
        writer.write("Plan { steps: [")
        for i in range(len(self.steps)):
            if i > 0:
                writer.write(", ")
            writer.write(self.steps[i])
        writer.write("] }")


def _parse_id(text: StringSlice) -> Optional[Int]:
    """`text` as an unsigned 32-bit number in decimal (an optional plus sign,
    then digits), as Rust's `u32::from_str` reads it; nothing for anything
    else."""
    var digits = text.as_bytes()
    var start = 0
    if len(digits) > 0 and digits[0] == 43:
        start = 1
    if start >= len(digits):
        return None
    var value = 0
    for i in range(start, len(digits)):
        var d = Int(digits[i])
        if d < 48 or d > 57:
            return None
        value = value * 10 + (d - 48)
        if value > _NO_ID:
            return None
    return Optional[Int](value)


def _id[H: Host](mut host: H, database: String, name: String) raises HostError -> Optional[Int]:
    """The id `getent DATABASE NAME` prints in its third field, when the
    command succeeded and the field is a number."""
    # `getent passwd NAME` prints `name:x:uid:gid:...`, `getent group NAME` `name:x:gid:...`.
    var found = host.run(Cmd(GETENT).arg(database).arg(name))
    if found.code != 0:
        return None
    var fields = found.stdout.strip().split(":")
    if len(fields) < 3:
        return None
    return _parse_id(fields[2])


def ids[H: Host](mut host: H, account: Account) raises HostError -> Optional[Ids]:
    """The ids of `account`; `None` when the user or the group does not exist.
    Raises when a lookup command could not be started."""
    var uid = _id(host, "passwd", account.user)
    var gid = _id(host, "group", account.group)
    if uid and gid:
        return Optional[Ids](Ids(uid.value(), gid.value()))
    return None


def _owner_ids[H: Host](mut host: H, owner: Account) raises HostError -> Ids:
    """The ids of `owner`, or the failure that no such user or group is
    there."""
    var found = ids(host, owner)
    if not found:
        raise HostError.other("no user " + owner.user + " or group " + owner.group)
    return found.take()


def _wanted[H: Host](mut host: H, owner: Account) raises HostError -> Ids:
    """The ids a path should have for `owner`: its own, or ids no file has when
    the owner does not exist yet."""
    var found = ids(host, owner)
    if found:
        return found.take()
    return Ids(_NO_ID, _NO_ID)


def _as_wanted(have: Optional[Meta], kind: Kind, mode: Int, want: Ids) -> Bool:
    """Whether `have` is a path of `kind`, `mode` and owner `want`."""
    if not have:
        return False
    var m = have.value().copy()
    return m.kind == kind and m.mode == mode and m.uid == want.uid and m.gid == want.gid


struct Planner(Movable):
    """Looks at a host and records what would change it."""

    var steps: List[Step]
    """The steps so far."""

    def __init__(out self):
        """A planner with no steps."""
        self.steps = List[Step]()

    def finish(self) -> Plan:
        """The plan made."""
        return Plan(self.steps.copy())

    def user[H: Host](mut self, mut host: H, name: String, home: String) raises HostError -> Bool:
        """The user `name`, unless it exists. Whether a step was added. Raises
        when a lookup command could not be started."""
        var exists = Bool(_id(host, "passwd", name))
        if not exists:
            self.steps.append(Step.User(name, home))
        return not exists

    def dir[H: Host](mut self, mut host: H, path: String, mode: Int, owner: Account) raises HostError -> Bool:
        """The directory, unless it is there with this mode and owner. Whether
        a step was added. Raises when a read or a lookup failed."""
        var have = host.stat(path)
        var want = _wanted(host, owner)
        var same = _as_wanted(have, Kind.DIR, mode, want)
        if not same:
            self.steps.append(Step.Dir(path, mode, owner))
        return not same

    def file[
        H: Host
    ](mut self, mut host: H, path: String, mode: Int, owner: Account, bytes: List[UInt8]) raises HostError -> Bool:
        """The file, unless it is there with these bytes, this mode and owner.
        Whether a step was added. Raises when a read or a lookup failed."""
        var have = host.stat(path)
        var want = _wanted(host, owner)
        var content = host.read(path)
        var same = _as_wanted(have, Kind.FILE, mode, want) and Bool(content) and content.value() == bytes
        if not same:
            self.steps.append(Step.File(path, mode, owner, bytes))
        return not same

    def absent[H: Host](mut self, mut host: H, path: String) raises HostError -> Bool:
        """No file at `path`, if there is one. Whether a step was added.
        Raises when the stat failed."""
        var there = Bool(host.stat(path))
        if there:
            self.steps.append(Step.Absent(path))
        return there

    def unit(mut self, verb: UnitVerb, units: List[String]):
        """A systemctl action."""
        self.steps.append(Step.Unit(verb, units))

    def run(mut self, cmd: Cmd):
        """A program."""
        self.steps.append(Step.Run(cmd))

    def unit_is[H: Host](self, mut host: H, query: String, unit: String) raises HostError -> Bool:
        """Whether `systemctl <query> <unit>` succeeds (`is-enabled`,
        `is-active`). Raises when systemctl could not be started."""
        var out = host.run(Cmd(SYSTEMCTL).arg(query).arg(unit))
        return out.code == 0

    def service[H: Host](mut self, mut host: H, unit: String, again: Bool) raises HostError -> Bool:
        """`unit` enabled, and restarted when `again`, else started when it is
        not active. Whether it is (re)started. Raises when systemctl could not
        be started."""
        if not self.unit_is(host, "is-enabled", unit):
            self.unit(UnitVerb.ENABLE, [unit])
        var idle = not self.unit_is(host, "is-active", unit)
        if again:
            self.unit(UnitVerb.RESTART, [unit])
        elif idle:
            self.unit(UnitVerb.START, [unit])
        return again or idle


struct ExecError(Copyable, Movable, Writable):
    """Why a plan could not be carried out: applying needs root, a step failed
    (the steps before it were done), or the plan could not be written out."""

    var _tag: Int
    var euid: Int
    """The effective user id, for a plan that needs root."""
    var index: Int
    """The failed step's position, from 1."""
    var what: String
    """The failed step's line in the plan."""
    var why: String
    """What went wrong in the failed step."""
    var message: String
    """Why the plan could not be written out."""

    def __init__(out self, tag: Int, euid: Int, index: Int, what: String, why: String, message: String):
        self._tag = tag
        self.euid = euid
        self.index = index
        self.what = what
        self.why = why
        self.message = message

    @staticmethod
    def not_root(euid: Int) -> ExecError:
        """Applying needs root."""
        return ExecError(0, euid, 0, "", "", "")

    @staticmethod
    def step(index: Int, what: String, why: String) -> ExecError:
        """A step failed."""
        return ExecError(1, 0, index, what, why, "")

    @staticmethod
    def write(message: String) -> ExecError:
        """The plan could not be written out."""
        return ExecError(2, 0, 0, "", "", message)

    def is_not_root(self) -> Bool:
        """Whether applying needed root."""
        return self._tag == 0

    def is_step(self) -> Bool:
        """Whether a step failed."""
        return self._tag == 1

    def is_write(self) -> Bool:
        """Whether the plan could not be written out."""
        return self._tag == 2

    def text(self) -> String:
        """The message: `applying a plan needs root (effective uid is N)`,
        `step N (WHAT) failed: WHY` or `cannot write the plan out: MESSAGE`."""
        if self._tag == 0:
            return "applying a plan needs root (effective uid is " + String(self.euid) + ")"
        if self._tag == 1:
            return "step " + String(self.index) + " (" + self.what + ") failed: " + self.why
        return "cannot write the plan out: " + self.message

    def write_to(self, mut writer: Some[Writer]):
        """Writes `text()`."""
        writer.write(self.text())


trait Sink(Movable):
    """Where a plan is written: the standard output of a program, or a string
    in a test."""

    def put(mut self, text: String) raises HostError:
        """Writes `text`. Raises when it cannot be written."""
        ...


struct StringSink(Sink):
    """A sink that collects what is written to it in `text`."""

    var text: String
    """Everything written so far."""

    def __init__(out self):
        """An empty sink."""
        self.text = String()

    def put(mut self, text: String) raises HostError:
        """Appends `text`."""
        self.text += text


def _put[S: Sink](mut out: S, text: String) raises ExecError:
    """Writes `text` to `out`; a sink that fails is `ExecError.write`."""
    try:
        out.put(text)
    except e:
        raise ExecError.write(e.text())


def execute[H: Host, S: Sink](plan: Plan, mode: Mode, mut host: H, mut out: S) raises ExecError:
    """Prints `plan`, and with `Mode.APPLY` carries it out step by step,
    stopping at the first that fails.

    Raises:
        `ExecError`: applying needs root (checked first), a step failed (the
        error names it and says why, never repeating what a program printed),
        or the plan could not be written to `out`.
    """
    if mode == Mode.APPLY and host.euid() != 0:
        raise ExecError.not_root(host.euid())
    if len(plan.steps) == 0:
        _put(out, NOTHING_TO_DO + "\n")
    for i in range(len(plan.steps)):
        var what = plan.steps[i].describe()
        if mode == Mode.DRY_RUN:
            _put(out, "DRY-RUN: " + what + "\n")
        else:
            _put(out, "+ " + what + "\n")
            try:
                _apply(host, plan.steps[i])
            except e:
                raise ExecError.step(i + 1, what, e.text())
    if mode == Mode.DRY_RUN and len(plan.steps) > 0:
        _put(out, DRY_RUN_NOTE + "\n")


def _apply[H: Host](mut host: H, step: Step) raises HostError:
    """Carries out one step on `host`."""
    if step._tag == 0:
        host.mkdir(step.path, step.mode, _owner_ids(host, step.owner))
    elif step._tag == 1:
        host.write(step.path, step.mode, _owner_ids(host, step.owner), step.bytes)
    elif step._tag == 2:
        host.remove(step.path)
    elif step._tag == 3:
        var cmd = Cmd(USERADD).add_args(
            [
                "--system", "--user-group", "--home-dir", step.home, "--no-create-home", "--shell",
                "/usr/sbin/nologin", step.name,
            ]
        )
        _succeeded(host.run(cmd))
    elif step._tag == 4:
        _succeeded(host.run(_unit_cmd(step.verb, step.units)))
    else:
        _succeeded(host.run(step.cmd))


def _succeeded(done: RunOutput) raises HostError:
    """A program's exit status as a result. Its output is not repeated: a
    program may print a value it should not."""
    if done.code != 0:
        raise HostError.other("exit status " + String(done.code))
