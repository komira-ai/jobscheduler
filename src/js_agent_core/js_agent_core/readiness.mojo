# =============================================================================
# readiness.mojo: the readiness hook: a command the operator allowed, which
# the agent runs while it prepares a whole-node lease after its own checks
# passed, and whose answer decides whether the host is ready.
#
# The port of crates/js-agent/src/readiness.rs. The hook is an absolute path
# to an executable file and its arguments (an argv list, never a shell line),
# run with an environment of a fixed `PATH` and nothing else, and no standard
# input. Its answer is its exit status and the first line it printed:
#
#   exit 0 -> ready; 75 -> noise-over-bound; 76 -> not-quiet; 78 -> unsupported;
#   any other status, or a signal, or more output than `PROBE_OUTPUT_CAP`
#   -> setup-failed; not finished within the limit -> not-quiet; could not be
#   started -> unsupported.
#
# The detail of a refusal is the first line of the hook's output cut to the
# wire's bound at a character boundary (js_wire `cut_detail`), or a fixed text.
#
# Not ported: `Hooked`, which wraps a `Quiesce` (the whole-node following of
# the lifecycle), which js_agent_core does not have: here whole-node following
# is the worker's `ask_prepare`, and `WorkerHook.vet` is the hook's part of it.
# `from_cli` is `from_flags` over the flags' values, since the agent's `Cli` is
# not in this package. `ReadinessHook.new` follows links (as `fs::metadata`)
# and looks at the file through a descriptor opened for its name alone
# (`O_PATH`), so a file with an execute bit and no read bit is accepted.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fstat
from libc.path_calls import FileKind

from js_wire import RefusalReason
from js_wire.run_result import cut_detail

from .commands import HookRunner, PROBE_OUTPUT_CAP, Ran, SystemCommands, limit_text
from .exclusive import Quiet


comptime EXIT_NOISE_OVER_BOUND: Int = 75
"""The exit status of a hook that found the host's noise over the consumer's
bound."""
comptime EXIT_NOT_QUIET: Int = 76
"""The exit status of a hook that found something still running on the host."""
comptime EXIT_SETUP_FAILED: Int = 77
"""The exit status of a hook whose own setup failed."""
comptime EXIT_UNSUPPORTED: Int = 78
"""The exit status of a hook that found the host cannot run the consumer's step
at all."""
comptime HOOK_PATH: StaticString = "/usr/bin:/bin:/usr/sbin:/sbin"
"""The `PATH` of the hook's environment, the whole of it."""


def hook_runner(prepare_timeout_ms: Int) -> SystemCommands:
    """The runner a hook runs under: it waits at most `prepare_timeout_ms` and
    accepts `PROBE_OUTPUT_CAP` bytes of output; the hook leads a process group
    of its own, and an overrun kills the group."""
    return SystemCommands.grouped(prepare_timeout_ms, PROBE_OUTPUT_CAP)


def reason_of(code: Int) -> RefusalReason:
    """The refusal an exit status other than 0 maps to."""
    if code == EXIT_NOISE_OVER_BOUND:
        return RefusalReason.NoiseOverBound
    if code == EXIT_NOT_QUIET:
        return RefusalReason.NotQuiet
    if code == EXIT_UNSUPPORTED:
        return RefusalReason.Unsupported
    return RefusalReason.SetupFailed


struct HookVerdict(Copyable, Movable, Equatable, Writable):
    """What the hook said about the host."""

    var _ready: Bool
    var code: RefusalReason
    """The typed reason; valid when the hook refused."""
    var detail: String
    """The first line it printed, or a fixed text, at most
    `MAX_REFUSAL_DETAIL` bytes; valid when the hook refused."""

    def __init__(out self, ready: Bool, code: RefusalReason, var detail: String):
        self._ready = ready
        self.code = code
        self.detail = detail^

    @staticmethod
    def ready() -> Self:
        """The hook found the host ready."""
        return Self(True, RefusalReason.SetupFailed, String())

    @staticmethod
    def refused(code: RefusalReason, detail: String) -> Self:
        """The hook refused, or could not be run."""
        return Self(False, code, detail.copy())

    def is_ready(self) -> Bool:
        """Whether the hook found the host ready."""
        return self._ready

    def __eq__(self, other: Self) -> Bool:
        return self._ready == other._ready and self.code == other.code and self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes `ready` or `refused <code>: <detail>`."""
        if self._ready:
            writer.write("ready")
        else:
            writer.write("refused ", self.code, ": ", self.detail)


struct ReadinessError(Copyable, Movable, Writable):
    """A hook the flags name that cannot be used; the text names the flag."""

    var message: String
    """The text."""

    def __init__(out self, var message: String):
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def _is_executable_file(path: String) -> Bool:
    try:
        var fd = openat(at_cwd(), path, OpenFlags.PATH)
        var seen = fstat(fd.raw())
        _ = fd^
        return seen.kind == FileKind.REGULAR and (seen.mode & 0o111) != 0
    except:
        return False


def _first_line(text: String) -> String:
    """The first line of `text` as `str::lines` gives it: cut at the first
    newline, a carriage return before it removed."""
    var end = text.find("\n").or_else(-1)
    if end < 0:
        return text.copy()
    if end > 0 and text.as_bytes()[end - 1] == 13:
        end -= 1
    return String(text[byte=0:end])


def _refused(code: RefusalReason, line: String, otherwise: String) -> HookVerdict:
    """A refusal whose detail is `line`, or `otherwise` when the line is empty,
    cut to the wire's bound."""
    var text = line.copy() if line.byte_length() > 0 else otherwise.copy()
    return HookVerdict.refused(code, cut_detail(text))


struct ReadinessHook(Copyable, Movable):
    """The checked hook command."""

    var program: String
    """The absolute path of the executable file."""
    var args: List[String]
    """Its arguments, in order."""

    def __init__(out self, var program: String, var args: List[String]):
        self.program = program^
        self.args = args^

    @staticmethod
    def new(program: String, args: List[String]) raises ReadinessError -> ReadinessHook:
        """Checks `program` (an absolute path to an executable file) and keeps
        `args`. The text of the refusal names the flag at fault."""
        if not program.startswith("/"):
            raise ReadinessError("--readiness-hook: not an absolute path")
        if not _is_executable_file(program):
            raise ReadinessError("--readiness-hook: not an executable file")
        return ReadinessHook(program.copy(), args.copy())

    @staticmethod
    def from_flags(program: Optional[String], args: List[String]) raises ReadinessError -> Optional[ReadinessHook]:
        """The hook the flags name (`--readiness-hook` and its
        `--readiness-hook-arg` values), none when `--readiness-hook` is not
        given; an argument without a program is refused."""
        if program:
            return Optional[ReadinessHook](ReadinessHook.new(program.value(), args))
        if len(args) == 0:
            return None
        raise ReadinessError("--readiness-hook-arg: needs --readiness-hook")

    def run[R: HookRunner](self, mut runner: R) -> HookVerdict:
        """Runs the hook on `runner` and says what it found."""
        var env = List[String]()
        env.append("PATH=" + String(HOOK_PATH))
        var ran = runner.execute(self.program, self.args, env)
        if ran.is_exited():
            if ran.code and ran.code.value() == 0:
                return HookVerdict.ready()
            var code = RefusalReason.SetupFailed
            if ran.code:
                code = reason_of(ran.code.value())
            return _refused(code, _first_line(ran.stdout), "the readiness hook ended: " + ran.text)
        if ran.is_timed_out():
            return _refused(
                RefusalReason.NotQuiet, "", "the readiness hook did not finish before prepare_timeout"
            )
        if ran.is_overflow():
            return _refused(
                RefusalReason.SetupFailed,
                "",
                "the readiness hook printed more than " + String(PROBE_OUTPUT_CAP) + " bytes",
            )
        return _refused(
            RefusalReason.Unsupported, "", "the readiness hook could not be started: " + ran.text
        )


struct HookWindow(Copyable, Movable, Writable):
    """A change to the time the worker's watchdog allows, told around a hook
    run: the hook's bound is added when the hook is about to start, and when it
    has returned the allowance is the time the hook really took, so it lasts
    for the hook and for nothing else."""

    var _opens: Bool
    var bound_ms: Int
    """The bound the hook was given, in milliseconds."""

    def __init__(out self, opens: Bool, bound_ms: Int):
        self._opens = opens
        self.bound_ms = bound_ms

    @staticmethod
    def opens(bound_ms: Int) -> Self:
        """The hook is about to start; it may take `bound_ms`."""
        return Self(True, bound_ms)

    @staticmethod
    def closes(bound_ms: Int) -> Self:
        """The hook has returned (it was given `bound_ms`)."""
        return Self(False, bound_ms)

    def moves(self, limit: UInt64, plain: UInt64, opened: UInt64, now: UInt64) -> UInt64:
        """The watchdog's limit (milliseconds on the lifecycle's clock) after
        this change. `limit` is the limit now, `plain` the limit the order has
        without a hook, `opened` when the hook started and `now` the time of
        the change. Opening adds the bound; closing gives the plain limit
        moved later by the time the hook took, so only the hook's own time is
        excused. No sum wraps."""
        var added = UInt64(self.bound_ms)
        var base = limit
        if not self._opens:
            added = now - opened if now > opened else UInt64(0)
            base = plain
        return UInt64.MAX if added > UInt64.MAX - base else base + added

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Opens(<bound>)` or `Closes(<bound>)`."""
        writer.write("Opens(" if self._opens else "Closes(", limit_text(self.bound_ms), ")")


trait HookWatch(Movable):
    """The worker's watchdog, told when the hook's window opens and closes."""

    def window(mut self, window: HookWindow):
        """The watchdog's allowance changes by `window`."""
        ...


struct WorkerHook[R: HookRunner](Movable):
    """The hook as the job worker owns it: the checked command, the runner that
    starts it and the longest a run of it can take."""

    var hook: ReadinessHook
    """The checked command."""
    var runner: Self.R
    """What starts it."""
    var bound_ms: Int
    """The longest a run can take, which the watchdog is told of."""

    def __init__(out self, var hook: ReadinessHook, var runner: Self.R, bound_ms: Int):
        """`hook` started by `runner`, which takes at most `bound_ms`."""
        self.hook = hook^
        self.runner = runner^
        self.bound_ms = bound_ms

    def vet[W: HookWatch](mut self, found: Quiet, mut watch: W) -> Quiet:
        """`found`, the lifecycle's answer: when it is ready the hook runs and
        its verdict is the answer; any other answer is returned as it is and
        the hook does not run. `watch` is told `HookWindow.opens` just before
        the hook starts and `HookWindow.closes` as soon as it has returned; it
        is told nothing when the hook does not run."""
        if not found.is_ready():
            return found.copy()
        watch.window(HookWindow.opens(self.bound_ms))
        var verdict = self.hook.run(self.runner)
        watch.window(HookWindow.closes(self.bound_ms))
        if verdict.is_ready():
            return Quiet.ready()
        return Quiet.refused(verdict.code, verdict.detail)
