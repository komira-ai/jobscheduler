# =============================================================================
# declaration.mojo: the hook's declaration, `/etc/updater.d/js-lease-server.toml`:
# the part of it the hook reads, and the bounds its step timeouts are held to.
#
# Ports crates/js-lease-server/src/update_hook/declaration.rs. The hook reads
# `state_dir`, the optional `verify_deadline_secs`, and from `[hook]` the one
# unit in `units`, the `write_paths` and the five `[hook.timeout_secs]`. Keys it
# does not read are ignored: the file is the updater's, and it adds keys.
#
# The timeouts: each step's waits are built from the constants here, and the
# declared timeout of a step must be at least the sum (`MIN_TIMEOUTS`), so the
# updater never kills a step in the middle of a wait. There is no drain term: an
# update restarts the server in place, and a running job is not waited for.
#
# Differences from the Rust code:
# - `DeclarationError` is one struct with a `kind` and the fields the variant
#   carries;
# - the TOML is read by komira's `toml` package; a key that is missing or of the
#   wrong type is a `PARSE` refusal with this port's words after the same fixed
#   prefix (the words of the `toml` crate and of serde are not reproduced);
# - the declaration's path is a parameter of `Declaration.read` (the machine's
#   own is `DECLARATION_PATH`), so a test never reads the host's.
# =============================================================================

from std.pathlib import Path
from hostkeeper_hook import (
    CUTOVER_MARGIN_SECS,
    PREPARE_MARGIN_SECS,
    ROLLBACK_MARGIN_SECS,
    START_WAIT_SECS,
    VERIFY_MARGIN_SECS,
    is_plain,
)
from toml import TomlKind, TomlValue, parse_toml

from .paths import same_path, starts_with

comptime DECLARATION_PATH = "/etc/updater.d/js-lease-server.toml"
"""Where the declaration is installed."""
comptime STOP_WAIT_SECS: UInt64 = 90
"""How long a stopped server has to exit, in seconds: systemd's default
`TimeoutStopSec`."""
comptime LOCK_WAIT_SECS: UInt64 = 30
"""How long the store's writer lock has to be let go once the server is down,
in seconds. A Postgres session ends when the process's connection closes."""
comptime VERIFY_WAIT_SECS: UInt64 = 285
"""How long `verify` looks for the new server, in seconds, before its margin."""
comptime SERVE_WAIT_SECS: UInt64 = 120
"""How long `rollback` waits for the previous release to take the writer lock,
in seconds."""
comptime PREPARE_WORK_SECS: UInt64 = 30
"""How long `prepare`'s reads of the store take at most, in seconds."""
comptime CLEANUP_SECS: UInt64 = 60
"""How long `cleanup` takes at most, in seconds: the lock of the state
directory and a file delete."""


struct DeclarationError(Copyable, Equatable, Movable, Writable):
    """Why a declaration was refused. `kind` is one of the constants of this
    struct; the other fields are those of the kind that carries them."""

    comptime READ: UInt8 = 0
    """The file could not be read."""
    comptime PARSE: UInt8 = 1
    """The file is not TOML, or lacks a key the hook needs, or has one of the
    wrong type."""
    comptime NOT_PLAIN: UInt8 = 2
    """`state_dir` or a write path is not absolute and plain."""
    comptime STATE_DIR_NOT_LISTED: UInt8 = 3
    """`state_dir` is not one of `write_paths`."""
    comptime NESTED: UInt8 = 4
    """A write path lies inside another, or is listed twice."""
    comptime UNITS: UInt8 = 5
    """`hook.units` does not name exactly one unit."""
    comptime TIMEOUT: UInt8 = 6
    """A step's timeout is shorter than the waits the step is built from."""
    comptime VERIFY_DEADLINE: UInt8 = 7
    """`verify_deadline_secs` is shorter than the `verify` bound plus the
    `rollback` bound."""

    var kind: UInt8
    """Which refusal."""
    var detail: String
    """The words of `READ` and `PARSE`."""
    var inner: String
    """`NESTED`: the path inside."""
    var outer: String
    """`NESTED`: the path it lies in."""
    var count: Int
    """`UNITS`: how many units `hook.units` names."""
    var step: String
    """`TIMEOUT`: the step."""
    var declared: UInt64
    """`TIMEOUT`: what the declaration says."""
    var min: UInt64
    """`TIMEOUT`: `MIN_TIMEOUTS`'s."""
    var deadline: UInt64
    """`VERIFY_DEADLINE`: `verify_deadline_secs`."""
    var verify: UInt64
    """`VERIFY_DEADLINE`: the `verify` timeout."""
    var rollback: UInt64
    """`VERIFY_DEADLINE`: the `rollback` timeout."""

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.detail = String()
        self.inner = String()
        self.outer = String()
        self.count = 0
        self.step = String()
        self.declared = 0
        self.min = 0
        self.deadline = 0
        self.verify = 0
        self.rollback = 0

    @staticmethod
    def read(var detail: String) -> DeclarationError:
        """The file could not be read, for the reason `detail`."""
        var error = DeclarationError(Self.READ)
        error.detail = detail^
        return error^

    @staticmethod
    def parse(var detail: String) -> DeclarationError:
        """The file is unusable, for the reason `detail`."""
        var error = DeclarationError(Self.PARSE)
        error.detail = detail^
        return error^

    @staticmethod
    def not_plain() -> DeclarationError:
        """A path is not absolute and plain."""
        return DeclarationError(Self.NOT_PLAIN)

    @staticmethod
    def state_dir_not_listed() -> DeclarationError:
        """The state directory is not a write path."""
        return DeclarationError(Self.STATE_DIR_NOT_LISTED)

    @staticmethod
    def nested(var inner: String, var outer: String) -> DeclarationError:
        """The write path `inner` lies inside `outer`."""
        var error = DeclarationError(Self.NESTED)
        error.inner = inner^
        error.outer = outer^
        return error^

    @staticmethod
    def units(count: Int) -> DeclarationError:
        """`hook.units` names `count` units."""
        var error = DeclarationError(Self.UNITS)
        error.count = count
        return error^

    @staticmethod
    def timeout(
        var step: String, declared: UInt64, min: UInt64
    ) -> DeclarationError:
        """The timeout of `step` is `declared`, under the least `min`."""
        var error = DeclarationError(Self.TIMEOUT)
        error.step = step^
        error.declared = declared
        error.min = min
        return error^

    @staticmethod
    def verify_deadline(
        deadline: UInt64, verify: UInt64, rollback: UInt64
    ) -> DeclarationError:
        """The deadline is under the verify and rollback bounds."""
        var error = DeclarationError(Self.VERIFY_DEADLINE)
        error.deadline = deadline
        error.verify = verify
        error.rollback = rollback
        return error^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.detail == other.detail
            and self.inner == other.inner
            and self.outer == other.outer
            and self.count == other.count
            and self.step == other.step
            and self.declared == other.declared
            and self.min == other.min
            and self.deadline == other.deadline
            and self.verify == other.verify
            and self.rollback == other.rollback
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust error's `Display`."""
        var k = self.kind
        if k == Self.READ:
            writer.write("cannot read the declaration: ", self.detail)
        elif k == Self.PARSE:
            writer.write("the declaration is not usable: ", self.detail)
        elif k == Self.NOT_PLAIN:
            writer.write(
                "state_dir and every write path must be absolute paths of"
                " plain components"
            )
        elif k == Self.STATE_DIR_NOT_LISTED:
            writer.write("state_dir is not listed in hook.write_paths")
        elif k == Self.NESTED:
            writer.write(
                "hook.write_paths ", self.inner, " lies inside ", self.outer
            )
        elif k == Self.UNITS:
            writer.write(
                "hook.units must name exactly one unit, not ", self.count
            )
        elif k == Self.TIMEOUT:
            writer.write(
                "the declared ",
                self.step,
                " timeout ",
                self.declared,
                " s is shorter than the hook's ",
                self.min,
                " s",
            )
        else:
            writer.write(
                "verify_deadline_secs ",
                self.deadline,
                " is less than the verify bound ",
                self.verify,
                " plus the rollback bound ",
                self.rollback,
            )


@fieldwise_init
struct Timeouts(Equatable, ImplicitlyCopyable, Movable):
    """The `[hook.timeout_secs]` table: the updater's bound on each step, in
    seconds."""

    var prepare: UInt64
    """`prepare`."""
    var cutover: UInt64
    """`cutover`."""
    var verify: UInt64
    """`verify`."""
    var rollback: UInt64
    """`rollback`."""
    var cleanup: UInt64
    """`cleanup`."""

    def by_step(self) -> List[Tuple[String, UInt64]]:
        """The five, by step name, in the order of the contract's table."""
        var out = List[Tuple[String, UInt64]]()
        out.append((String("prepare"), self.prepare))
        out.append((String("cutover"), self.cutover))
        out.append((String("verify"), self.verify))
        out.append((String("rollback"), self.rollback))
        out.append((String("cleanup"), self.cleanup))
        return out^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.prepare == other.prepare
            and self.cutover == other.cutover
            and self.verify == other.verify
            and self.rollback == other.rollback
            and self.cleanup == other.cleanup
        )


comptime MIN_TIMEOUTS = Timeouts(
    PREPARE_WORK_SECS + PREPARE_MARGIN_SECS,
    STOP_WAIT_SECS + LOCK_WAIT_SECS + START_WAIT_SECS + CUTOVER_MARGIN_SECS,
    VERIFY_WAIT_SECS + VERIFY_MARGIN_SECS,
    STOP_WAIT_SECS
    + LOCK_WAIT_SECS
    + START_WAIT_SECS
    + SERVE_WAIT_SECS
    + ROLLBACK_MARGIN_SECS,
    CLEANUP_SECS,
)
"""The shortest timeout of each step: the sum of the waits it is built from.
`prepare`: the store's reads and a margin; `cutover`: the stop, the wait for the
writer lock to be let go, the start, a margin; `verify`: the looks and a margin;
`rollback`: the stop, the lock's release, the start, the wait for the previous
release to take the lock, a margin; `cleanup`: the delete of the record."""


def _unusable(words: String) -> DeclarationError:
    return DeclarationError.parse(words.copy())


def _member(table: TomlValue, key: String) raises DeclarationError -> TomlValue:
    """The value of `key` in `table`, which must be there."""
    if not table.has(key):
        raise _unusable("missing field `" + key + "`")
    try:
        return table.get(key).copy()
    except e:
        raise _unusable(String(e))  # cov: unreachable `has` said the key is there


def _strings(table: TomlValue, key: String) raises DeclarationError -> List[String]:
    """`key` of `table` as an array of strings."""
    var value = _member(table, key)
    var out = List[String]()
    if value.kind() != TomlKind.ARRAY:
        raise _unusable("`" + key + "` must be an array of strings")
    for i in range(len(value)):
        try:
            var item = value.at(i).copy()
            if item.kind() != TomlKind.STRING:
                raise _unusable("`" + key + "` must be an array of strings")
            out.append(item.as_string())
        except e:
            raise _unusable("`" + key + "` must be an array of strings")
    return out^


def _seconds(table: TomlValue, key: String) raises DeclarationError -> UInt64:
    """`key` of `table` as a whole, non-negative number."""
    var value = _member(table, key)
    try:
        if value.kind() == TomlKind.INTEGER:
            var n = value.as_int()
            if n >= 0:
                return UInt64(n)
    except e:
        pass
    raise _unusable("`" + key + "` must be a whole number of seconds")


struct Declaration(Copyable, Movable):
    """What the hook reads of its declaration."""

    var state_dir: String
    """The directory of the hook record: `root:root`, mode 0700."""
    var unit: String
    """The one unit the hook may manage."""
    var write_paths: List[String]
    """Every directory the hook may write, the state directory among them,
    none inside another."""
    var timeouts: Timeouts
    """The bound on each step."""

    def __init__(
        out self,
        var state_dir: String,
        var unit: String,
        var write_paths: List[String],
        timeouts: Timeouts,
    ):
        self.state_dir = state_dir^
        self.unit = unit^
        self.write_paths = write_paths^
        self.timeouts = timeouts

    @staticmethod
    def read(path: String) raises DeclarationError -> Declaration:
        """Reads the declaration at `path`.

        Raises `DeclarationError`: unreadable, or not a usable declaration."""
        var text = String()
        try:
            text = Path(path).read_text()
        except e:
            raise DeclarationError.read(path + ": " + String(e))
        return Declaration.parse(text)

    @staticmethod
    def parse(text: String) raises DeclarationError -> Declaration:
        """Reads the text of a declaration.

        Raises `DeclarationError`: see the kinds."""
        var root: TomlValue
        try:
            root = parse_toml(text.as_bytes())
        except e:
            raise _unusable(String(e))
        var state = _member(root, "state_dir")
        if state.kind() != TomlKind.STRING:
            raise _unusable("`state_dir` must be a string")
        var state_dir = String()
        try:
            state_dir = state.as_string()
        except e:
            raise _unusable(String(e))  # cov: unreachable the kind was checked
        var deadline = Optional[UInt64]()
        if root.has("verify_deadline_secs"):
            deadline = Optional[UInt64](_seconds(root, "verify_deadline_secs"))
        var hook = _member(root, "hook")
        if hook.kind() != TomlKind.TABLE:
            raise _unusable("`hook` must be a table")
        var units = _strings(hook, "units")
        var paths = _strings(hook, "write_paths")
        var table = _member(hook, "timeout_secs")
        if table.kind() != TomlKind.TABLE:
            raise _unusable("`hook.timeout_secs` must be a table")
        var timeouts = Timeouts(
            _seconds(table, "prepare"),
            _seconds(table, "cutover"),
            _seconds(table, "verify"),
            _seconds(table, "rollback"),
            _seconds(table, "cleanup"),
        )
        var plain = is_plain(state_dir)
        for i in range(len(paths)):
            plain = plain and is_plain(paths[i])
        if not plain:
            raise DeclarationError.not_plain()
        var listed = False
        for i in range(len(paths)):
            if same_path(paths[i], state_dir):
                listed = True
        if not listed:
            raise DeclarationError.state_dir_not_listed()
        for i in range(len(paths)):
            for j in range(len(paths)):
                if j != i and starts_with(paths[i], paths[j]):
                    raise DeclarationError.nested(paths[i].copy(), paths[j].copy())
        if len(units) != 1:
            raise DeclarationError.units(len(units))
        var declared = timeouts.by_step()
        var least = MIN_TIMEOUTS.by_step()
        for i in range(5):
            if declared[i][1] < least[i][1]:
                raise DeclarationError.timeout(
                    declared[i][0].copy(), declared[i][1], least[i][1]
                )
        # The updater rolls back a verify that has not succeeded by the
        # deadline: it must not do that to one that is still allowed to run,
        # and the rollback needs its own bound.
        if deadline and deadline.value() < timeouts.verify + timeouts.rollback:
            raise DeclarationError.verify_deadline(
                deadline.value(), timeouts.verify, timeouts.rollback
            )
        return Declaration(state_dir^, units[0].copy(), paths^, timeouts)
