# =============================================================================
# clear_taint.mojo: `js-agent clear-taint`, an operator's clear of the agent's
# taint, the steps of the manual clear done as one action and recorded.
#
# The port of crates/js-agent/src/clear_taint/mod.rs (the names and the record
# are clear_keep.mojo, keep.rs). The steps, in the order the verb takes them:
#
#   1. The flags are checked, `--by` first and then `--reason`.
#   2. The state root is opened as the agent opens it (a directory of the
#      user's own, no permission for group or others) and a lock in it
#      (`clear-taint.lock`) is taken, so two clears never run at once.
#   3. What is to be cleared is read: the owed records, the pin file and the
#      marker. None: the host is not tainted and the unit is not touched. A
#      host job's taint is refused. A pin file alone is kept aside and
#      recorded, and the unit is not touched.
#   4. The crun ledger beside the scratch root must hold no lease; one that
#      does defers the clear (exit 75).
#   5. The unit is stopped and waited for (at most 300 s); the ledger is read
#      again once it is down.
#   6. The files are kept aside (each owed record, the pin file, the marker),
#      the clear is recorded and told on standard error.
#   7. The unit is started and waited for (at most 120 s).
#
# The verb speaks the host updater's hook contract: the exit status (0, 1, 75)
# and the last line of standard output, a `Report` with a reason token.
#
# Differences from Rust: the unit manager and the clock are two arguments of
# `run` (Mojo's `Units` and `Clock` take `mut self`) in place of a `Host`;
# `CRUN_STORE_DIR` is defined here until the engine package owns it; the lock
# is kept by the open file of `ClearLock`, which closing releases. The program
# entry (`main_with` and its signal handlers) is not ported.
# =============================================================================

from std.os import listdir
from std.os.path import realpath

from cli_flags import CliError, Command, Flag
from hostkeeper_hook import (
    POLL_SECS,
    START_WAIT_SECS,
    Clock,
    Outcome,
    ReasonToken,
    Report,
    SystemClock,
    SystemUnits,
    Units,
)
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.fd_calls import FlockAnswer, FlockMode, flock_try
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat, lstat
from libc.process_calls import geteuid

from js_agent_core.codes import REASON_HOST_JOB, sort_strings
from js_agent_core.commands import SystemCommands
from js_agent_core.state_root import MARKER, StateRoot
from js_wire import Taint

from .clear_keep import ClearError, Kept, Operator, Stamp, keep_all, record, said, told

comptime VERB: StaticString = "clear-taint"
"""The verb: `js-agent clear-taint`."""
comptime LOCK_FILE: StaticString = "clear-taint.lock"
"""The lock file in the state root that a clear holds while it runs."""
comptime PIN_FILE: StaticString = "taint.pinned"
"""The pin file of a taint, in the state root."""
comptime LEDGER_DIR: StaticString = "oci-labels"
"""The directory of the crun ledger's sidecars, in the store beside the scratch root."""
comptime CRUN_STORE_DIR: StaticString = "oci"
"""The crun runtime's store, beside the scratch root."""
comptime STOP_WAIT_SECS: UInt64 = 300
"""How long the stop of the unit is waited for."""
comptime RETRY_AFTER_SECS: UInt64 = 300
"""When a deferred clear may be tried again: a run that lives takes minutes to end."""
comptime MAX_REASON: Int = 512
"""The most bytes of `--reason`."""


@fieldwise_init
struct ClearToken(ReasonToken, Equatable):
    """The reason a clear did not succeed, as the last line names it."""

    # Which token.
    var _value: Int

    comptime BAD_ARGS = ClearToken(0)
    """A flag is wrong; nothing was done."""
    comptime STATE_INVALID = ClearToken(1)
    """The state root cannot be opened or read, or the ledger cannot be listed."""
    comptime LOCKED = ClearToken(2)
    """Another clear holds the lock; nothing was done."""
    comptime HOST_JOB = ClearToken(3)
    """The taint is a host job's: the machine is reimaged, not cleared."""
    comptime RUN_HELD = ClearToken(4)
    """The agent holds a run that lives; nothing was changed."""
    comptime STOP_FAILED = ClearToken(5)
    """The unit could not be stopped; nothing was moved and it was started again."""
    comptime CLEAR_FAILED = ClearToken(6)
    """A file could not be kept aside; the unit is left stopped."""
    comptime RECORD_FAILED = ClearToken(7)
    """The files were kept aside but the record could not be written."""
    comptime START_FAILED = ClearToken(8)
    """The taint was cleared and recorded, but the unit did not start."""

    def as_str(self) -> StaticString:
        """The token in the last line."""
        var names: List[StaticString] = [
            "bad_args",
            "state_invalid",
            "locked",
            "host_job",
            "run_held",
            "stop_failed",
            "clear_failed",
            "record_failed",
            "start_failed",
        ]
        return names[self._value]

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value


def all_tokens() -> List[ClearToken]:
    """Every token, in the order the reference page's table lists them."""
    var tokens = List[ClearToken]()
    for i in range(9):
        tokens.append(ClearToken(i))
    return tokens^


@fieldwise_init
struct Done(Copyable, Movable):
    """How the verb ended: the exit status and the last line."""

    # The exit status.
    var outcome: Outcome
    # The last line.
    var report: Report[ClearToken]

    @staticmethod
    def success(var detail: String) -> Done:
        """A success with `detail`."""
        var report = Report[ClearToken]()
        report.detail = Optional[String](detail^)
        return Done(Outcome.SUCCESS, report^)

    @staticmethod
    def failure(token: ClearToken, var detail: String) -> Done:
        """A failure with a reason token."""
        return Done(Outcome.FAILURE, Report[ClearToken].failure(token, detail^))

    @staticmethod
    def deferred(token: ClearToken, var detail: String) -> Done:
        """Nothing was changed; try again later."""
        var report = Report[ClearToken].failure(token, detail^)
        report.retry_after_secs = Optional[UInt64](RETRY_AFTER_SECS)
        return Done(Outcome.DEFERRED, report^)


@fieldwise_init
struct ClearArgs(Copyable, Movable):
    """The verb's flags."""

    # `--reason`.
    var reason: String
    # `--by`.
    var by: String
    # `--state-root`.
    var state_root: String
    # `--scratch-root`.
    var scratch_root: String
    # `--unit`.
    var unit: String


def _command() -> Command:
    """The verb's flags, as `clap` declares them for the Rust verb."""
    return (
        Command(
            "js-agent clear-taint",
            "Clears the agent's taint: keeps the marker, the pin file and the owed records aside, records the clear and"
            " restarts the agent",
        )
        .flag(
            Flag.string(
                "reason",
                "Why the taint is cleared, for the record: what was found and why the host is clean (at most 512"
                " bytes, no control characters)",
            )
            .value("TEXT")
            .required()
        )
        .flag(
            Flag.string(
                "by",
                "Who clears it, for the record and the names the files are kept under: 1 to 64 of `A-Z a-z 0-9 . _ @"
                " -`, not starting with `.` or `-`",
            )
            .value("OPERATOR")
            .required()
        )
        .flag(
            Flag.string("state-root", "The agent's state root (its `--state-root`)")
            .value("DIR")
            .default("/var/lib/js-agent/state")
        )
        .flag(
            Flag.string(
                "scratch-root",
                "The agent's scratch root (its `--scratch-root`): the crun ledger is in the store beside it",
            )
            .value("DIR")
            .default("/var/lib/js-agent/scratch/runs")
        )
        .flag(Flag.string("unit", "The agent's unit, stopped and started again").value("NAME").default("js-agent-crun.service"))
    )


def _parse(words: List[String]) raises CliError -> ClearArgs:
    """The flags of `words`, the command line after the verb."""
    var parsed = _command().parse(words)
    return ClearArgs(
        parsed.string("reason"),
        parsed.string("by"),
        parsed.string("state-root"),
        parsed.string("scratch-root"),
        parsed.string("unit"),
    )


def check_reason(reason: String) raises ClearError:
    """Whether `reason` may be recorded: 1 to `MAX_REASON` bytes, no control
    character (the C0 and C1 controls and DEL)."""
    var bytes = reason.as_bytes()
    var ok = len(bytes) >= 1 and len(bytes) <= MAX_REASON
    for i in range(len(bytes)):
        var b = bytes[i]
        # U+0080 to U+009F are the two bytes 0xC2 0x80 to 0xC2 0x9F.
        var c1 = b == UInt8(0xC2) and i + 1 < len(bytes) and bytes[i + 1] >= UInt8(0x80) and bytes[i + 1] <= UInt8(0x9F)
        if b < UInt8(0x20) or b == UInt8(0x7F) or c1:
            ok = False
    if not ok:
        raise ClearError("--reason: 1 to 512 bytes with no control character")


def _lookup(path: String) raises -> FileStat:
    """The facts of `path`, a link not followed; raises when there is none."""
    var found = lstat(path)
    if not found:
        raise Error("no such file")
    return found.value()


def open_state_root(path: String) raises ClearError -> StateRoot:
    """The state root as the agent opens it: a directory (not a link) of the
    user running the agent that group and others cannot enter."""
    var facts: FileStat
    var canonical: String
    try:
        facts = _lookup(path)
        canonical = realpath(path)
    except:
        raise ClearError("--state-root: cannot read the directory")
    if facts.kind != FileKind.DIRECTORY:
        raise ClearError("--state-root: not a directory (a link is not accepted)")
    if facts.uid != geteuid():
        raise ClearError("--state-root: not owned by the user running the agent")
    if facts.mode & 0o077 != 0:
        raise ClearError("--state-root: group and others must have no permission")
    return StateRoot(canonical^)


struct ClearLock(Movable):
    """The lock a clear holds in the state root: an exclusive `flock` on
    `clear-taint.lock`, held while this value holds the open file."""

    # The open lock file; none once released.
    var _fd: Optional[OwnedFd]

    def __init__(out self, var fd: OwnedFd):
        self._fd = Optional[OwnedFd](fd^)

    @staticmethod
    def try_take(dir: String) raises ClearError -> Optional[ClearLock]:
        """The lock of `dir`, or none when another open file holds it (also one
        of this process). Raises when the lock file cannot be opened."""
        var fd: OwnedFd
        var taken: Bool
        try:
            fd = openat(at_cwd(), dir + "/" + String(LOCK_FILE), OpenFlags.WRITE_ONLY | OpenFlags.CREATE, 0o666)
        except e:
            raise ClearError(String(e))
        try:
            taken = flock_try(fd.raw(), FlockMode.EXCLUSIVE) == FlockAnswer.TAKEN
        except e:
            raise ClearError(String(e))
        if not taken:
            return None
        return Optional[ClearLock](ClearLock(fd^))

    def release(mut self):
        """Lets go of the lock: closing the file releases it. Letting go twice
        is letting go once."""
        self._fd = None


def ledger_of(scratch_root: String) -> String:
    """The crun ledger of the agent whose scratch root is `scratch_root`: its
    store is beside the scratch root, as the agent places it. A root with no
    parent is its own."""
    var path = scratch_root.copy()
    while path.byte_length() > 1 and path.endswith("/"):
        var shorter = String(path[byte = : path.byte_length() - 1])
        path = shorter^
    var parent = path.copy()
    var cut = path.rfind("/").or_else(-1)
    if path != "/":
        if cut < 0:
            parent = String()
        elif cut == 0:
            parent = String("/")
        else:
            parent = String(path[byte=:cut])
    if parent != "" and not parent.endswith("/"):
        parent += "/"
    return parent + String(CRUN_STORE_DIR) + "/" + String(LEDGER_DIR)


def leases(ledger: String) raises ClearError -> List[String]:
    """The sidecars in `ledger`, sorted: one for each lease the agent made and
    has not yet taken apart. A ledger that is not there is an error: read as
    empty, it would let the clear stop an agent that runs jobs."""
    var names = List[String]()
    var entries: List[String]
    try:
        entries = listdir(ledger)
    except e:
        raise ClearError(String(e))
    for name in entries:
        if name.endswith(".json"):
            names.append(String(name[byte = : name.byte_length() - 5]))
    sort_strings(names)
    return names^


def _leases_defer(ledger: String) -> Optional[Done]:
    """The end of a clear that finds a lease in `ledger` (deferred) or cannot
    list it (failed); none when it is empty."""
    try:
        var names = leases(ledger)
        if len(names) == 0:
            return None
        var joined = String()
        for i in range(len(names)):
            if i > 0:
                joined += ", "
            joined += names[i]
        return Optional[Done](
            Done.deferred(
                ClearToken.RUN_HELD, "the agent holds a run that lives (lease " + joined + "); nothing was changed"
            )
        )
    except e:
        return Optional[Done](Done.failure(ClearToken.STATE_INVALID, "the ledger " + ledger + ": " + String(e)))


def _there(path: String) -> Bool:
    """Whether a name is there, a link included; a name that cannot be looked
    up is not there."""
    try:
        return Bool(lstat(path))
    except:
        return False


def _stop[U: Units, C: Clock](mut units: U, mut clock: C, unit: String) -> Optional[String]:
    """Stops `unit` and waits until it is down (`inactive` or `failed`), at
    most `STOP_WAIT_SECS`; why it did not, or none."""
    try:
        units.stop_no_block(unit)
    except e:
        return Optional[String]("the stop of " + unit + " failed: " + String(e))
    for _ in range(Int((STOP_WAIT_SECS + POLL_SECS - 1) // POLL_SECS) + 1):
        var down = False
        try:
            var state = units.show(unit)
            down = state.active == "inactive" or state.active == "failed"
        except:
            down = False
        if down:
            return None
        clock.pause_ms(POLL_SECS * 1000)
    return Optional[String](unit + " did not stop within " + String(STOP_WAIT_SECS) + "s")


def _active[U: Units](mut units: U, unit: String) -> Bool:
    """Whether the unit manager says `unit` is active; a failure says not."""
    try:
        return units.is_active(unit)
    except:
        return False


def _started[U: Units, C: Clock](mut units: U, mut clock: C, unit: String, var done: Done) -> Done:
    """Starts `unit` and waits until it is active, at most `START_WAIT_SECS`;
    `done` is how the clear ended, unless it succeeded and the unit did not
    start."""
    var refused = Optional[String]()
    try:
        units.start(unit)
    except e:
        refused = Optional[String](String(e))
    var active = False
    for _ in range(Int((START_WAIT_SECS + POLL_SECS - 1) // POLL_SECS) + 1):
        active = not Bool(refused) and _active(units, unit)
        if active or Bool(refused):
            break
        clock.pause_ms(POLL_SECS * 1000)
    if not active and done.outcome == Outcome.SUCCESS:
        var why = refused.or_else("not active within " + String(START_WAIT_SECS) + "s")
        return Done.failure(
            ClearToken.START_FAILED, done.report.detail.or_else(String()) + "; " + unit + " did not start: " + why
        )
    return done^


def _recorded(
    root: StateRoot,
    args: ClearArgs,
    stamp: Stamp,
    who: Operator,
    taint: Optional[Taint],
    kept: List[Kept],
    mut err: String,
) -> Done:
    """Records a clear that kept `kept` aside and says so on `err`."""
    var said_what = told(stamp, who, args.reason, taint, kept)
    var name = String()
    var wrong = Optional[String]()
    try:
        name = record(root, stamp, who, args.reason, taint, kept)
    except e:
        wrong = Optional[String](e.message.copy())
    err += "js-agent clear-taint: " + said_what + "\n"
    if wrong:
        return Done.failure(ClearToken.RECORD_FAILED, said_what + "; the record: " + wrong.value())
    return Done.success(said_what + "; recorded in " + name)


def _flow[
    U: Units, C: Clock
](args: ClearArgs, root: StateRoot, who: Operator, mut units: U, mut clock: C, mut err: String) -> Done:
    """The clear from the reading of the state root to the start of the unit,
    under the lock."""
    var names = List[String]()
    try:
        var owed = root.owed()
        for run_id in owed:
            names.append(String("owed-") + run_id)
    except e:
        return Done.failure(ClearToken.STATE_INVALID, "the owed records: " + String(e))
    var fixed: List[String] = [String(PIN_FILE), String(MARKER)]
    for name in fixed:
        if _there(root.path + "/" + name):
            names.append(name.copy())
    var taint = root.read_taint()
    if len(names) == 0:
        return Done.success("the host is not tainted: there is no marker, pin file or owed record")
    if taint and taint.value().reason == String(REASON_HOST_JOB):
        return Done.failure(
            ClearToken.HOST_JOB,
            "the taint is a host job's: the machine is reimaged, not cleared (docs/runbooks/host-jobs.md); nothing was"
            " done",
        )
    if len(names) == 1 and names[0] == String(PIN_FILE):
        var stamp = Stamp.at(clock.now_ms())
        try:
            var kept = keep_all(root, names, stamp, who)
            return _recorded(root, args, stamp, who, None, kept, err)
        except e:
            return Done.failure(ClearToken.CLEAR_FAILED, e.message.copy())
    var ledger = ledger_of(args.scratch_root)
    var deferred = _leases_defer(ledger)
    if deferred:
        return deferred.take()
    var stopped = _stop(units, clock, args.unit)
    if stopped:
        try:
            units.start(args.unit)
        except:
            pass
        return Done.failure(
            ClearToken.STOP_FAILED, stopped.value() + "; nothing was moved and the unit is started again"
        )
    deferred = _leases_defer(ledger)
    if deferred:
        return _started(units, clock, args.unit, deferred.take())
    var stamp = Stamp.at(clock.now_ms())
    try:
        var kept = keep_all(root, names, stamp, who)
        var done = _recorded(root, args, stamp, who, taint, kept, err)
        return _started(units, clock, args.unit, done^)
    except e:
        # The marker is still there, but what was kept before it may be the pin file or the owed records that keep the
        # taint from clearing itself: the agent is not started on what is left.
        return Done.failure(
            ClearToken.CLEAR_FAILED,
            e.message + "; " + said(e.kept) + "; " + args.unit + " is left stopped: run the clear again once the cause"
            " is fixed",
        )


def _finish(done: Done, mut out: String, mut err: String) -> Int:
    """Writes how the verb ended: the detail of a failure on `err`, the last
    line on `out`; the exit status."""
    if done.outcome != Outcome.SUCCESS:
        var token = String()
        if done.report.reason:
            token = String(done.report.reason.value().as_str())
        err += "js-agent clear-taint: " + token + ": " + done.report.detail.or_else(String()) + "\n"
    done.report.write_line(out)
    return done.outcome.code()


def _clear[
    U: Units, C: Clock
](args: ClearArgs, mut units: U, mut clock: C, mut err: String) -> Done:
    """The clear, steps 1 to 7 of the module header."""
    var who: Operator
    try:
        who = Operator.parse(args.by)
        check_reason(args.reason)
    except e:
        return Done.failure(ClearToken.BAD_ARGS, e.message.copy())
    var root: StateRoot
    try:
        root = open_state_root(args.state_root)
    except e:
        return Done.failure(ClearToken.STATE_INVALID, e.message.copy())
    var lock: Optional[ClearLock]
    try:
        lock = ClearLock.try_take(root.path)
    except e:
        return Done.failure(ClearToken.STATE_INVALID, String(LOCK_FILE) + ": " + e.message)
    if not lock:
        return Done.failure(ClearToken.LOCKED, "another clear holds " + String(LOCK_FILE))
    var done = _flow(args, root, who, units, clock, err)
    lock.value().release()
    return done^


def run[
    U: Units, C: Clock
](args: List[String], mut out: String, mut err: String, mut units: U, mut clock: C) -> Int:
    """Runs the verb on `args` (the program name and the verb first) over the
    unit manager `units` and the `clock`; appends to `out` and `err`. The exit
    status: 0 (done), 1 (failed) or 75 (deferred)."""
    var words = List[String]()
    for i in range(2, len(args)):
        words.append(args[i].copy())
    var parsed: ClearArgs
    try:
        parsed = _parse(words)
    except e:
        if e.to_stdout():
            out += e.text
            return 0
        return _finish(Done.failure(ClearToken.BAD_ARGS, String(e.text.rstrip())), out, err)
    return _finish(_clear(parsed, units, clock, err), out, err)


def run_system(args: List[String], mut out: String, mut err: String) -> Int:
    """Runs the verb on this machine: `systemctl` and the system's clock."""
    var units = SystemUnits(SystemCommands())
    var clock = SystemClock()
    return run(args, out, err, units, clock)
