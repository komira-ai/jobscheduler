# =============================================================================
# commands.mojo: the machine's own commands: the program runner of the agent.
#
# The port of the program runner of crates/js-agent/src/facts.rs
# (`SystemCommands`, `bounded`, `grouped`, `ran`, `Ran`, `PROBE_LIMIT`,
# `PROBE_OUTPUT_CAP`), over komira's `supervisor.run_with_timeout`. It is the
# `CommandRunner` of komira's hostkeeper_hook (`run`, `run_in`, `run_streams`),
# with the texts of the Rust `impl CommandRunner for SystemCommands`, and the
# `HookRunner` of the readiness hook (the trait is declared here, because
# `SystemCommands` is both and readiness.mojo imports it).
#
# Differences from Rust, all of komira's `run_with_timeout`:
#   * it always makes a process group of its own for the program and kills the
#     group when the program ends, so `bounded` and `grouped` both kill what
#     the program left running; `group` is kept as the runner's say whether it
#     is meant to lead a group (the hook's runner is `grouped`).
#   * it has one limit for the whole run, where Rust waits `limit` for the
#     output and again for the exit.
#   * `run_streams` keeps the first `keep` bytes of each stream, Rust the last.
#   * a program given an empty environment is given one placeholder entry,
#     because komira's spawn takes an empty list for "inherit the caller's".
#   * a spawn failure's reason is komira's text, which names the program and
#     the errno.
# Not ported: `SystemFiles` and the stream tail reader (js_agent_host's).
# =============================================================================

from hostkeeper_hook.runner import CommandRunner, RunFailed, Streams
from supervisor import ChildSpec, ExitInfo, RunOutput, run_with_timeout


comptime PROBE_LIMIT_MS: Int = 10_000
"""How long a probe program may run: ten seconds."""
comptime PROBE_OUTPUT_CAP: Int = 16 * 1024
"""The most bytes of output a probe program may print."""
comptime _NO_ENV: StaticString = "JS_AGENT_EMPTY_ENVIRONMENT=1"


def limit_text(limit_ms: Int) -> String:
    """A limit as Rust's `{:?}` writes a `Duration` of `limit_ms`
    milliseconds: `0ns`, `<n>ms` below a second, otherwise seconds with the
    fraction in up to three digits (`1s`, `1.5s`, `1.001s`)."""
    if limit_ms == 0:
        return "0ns"
    if limit_ms < 1000:
        return String(limit_ms) + "ms"
    var whole = limit_ms // 1000
    var fraction = String(limit_ms % 1000)
    while fraction.byte_length() < 3:
        var joined = "0" + fraction
        fraction = joined^
    while fraction.endswith("0"):
        var shorter = String(fraction[byte = 0 : fraction.byte_length() - 1])
        fraction = shorter^
    if fraction.byte_length() == 0:
        return String(whole) + "s"
    return String(whole) + "." + fraction + "s"


struct Ran(Copyable, Movable, Equatable, Writable):
    """How a program ended: it exited (or a signal ended it), it did not finish
    in time, it printed more than the cap, or it could not be started."""

    var _kind: UInt8
    var code: Optional[Int]
    """The exit status; none when a signal ended the program or when it is not
    an exit."""
    var text: String
    """Exited: how the system describes the end; spawn failure: the reason."""
    var stdout: String
    """Exited only: what it printed, at most the runner's cap."""

    def __init__(out self, kind: UInt8, code: Optional[Int], var text: String, var stdout: String):
        self._kind = kind
        self.code = code.copy()
        self.text = text^
        self.stdout = stdout^

    @staticmethod
    def exited(code: Optional[Int], text: String, stdout: String) -> Self:
        """The program ended with `code` (none for a signal), described by
        `text`, having printed `stdout`."""
        return Self(0, code, text.copy(), stdout.copy())

    @staticmethod
    def timed_out() -> Self:
        """The program had not finished within the limit."""
        return Self(1, None, String(), String())

    @staticmethod
    def overflow() -> Self:
        """The program printed more than the cap."""
        return Self(2, None, String(), String())

    @staticmethod
    def spawn(why: String) -> Self:
        """The program could not be started, for `why`."""
        return Self(3, None, why.copy(), String())

    def is_exited(self) -> Bool:
        """Whether the program ended by itself or by a signal."""
        return self._kind == 0

    def is_timed_out(self) -> Bool:
        """Whether the program did not finish within the limit."""
        return self._kind == 1

    def is_overflow(self) -> Bool:
        """Whether the program printed more than the cap."""
        return self._kind == 2

    def is_spawn(self) -> Bool:
        """Whether the program could not be started."""
        return self._kind == 3

    def __eq__(self, other: Self) -> Bool:
        var same_code = Bool(self.code) == Bool(other.code)
        if same_code and Bool(self.code):
            same_code = self.code.value() == other.code.value()
        return self._kind == other._kind and same_code and self.text == other.text and self.stdout == other.stdout

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes `exited(<code or none>, <text>, <stdout>)`, `timed out`,
        `overflow` or `spawn(<why>)`."""
        if self._kind == 0:
            writer.write("exited(")
            if self.code:
                writer.write(self.code.value())
            else:
                writer.write("none")
            writer.write(", ", self.text, ", ", self.stdout, ")")
        elif self._kind == 1:
            writer.write("timed out")
        elif self._kind == 2:
            writer.write("overflow")
        else:
            writer.write("spawn(", self.text, ")")


trait HookRunner(Movable, Deinitable):
    """Starts the readiness hook's program. `SystemCommands` does; a test
    answers from a script."""

    def execute(mut self, program: String, args: List[String], env: List[String]) -> Ran:
        """Runs `program` with `args`; its environment is exactly `env`
        (`KEY=VALUE` entries)."""
        ...


def _signal_text(signal: Int) -> String:
    """`signal: <n> (<NAME>)` for the common signals, `signal: <n>` for
    the rest."""
    var names: List[String] = [
        "",
        "SIGHUP",
        "SIGINT",
        "SIGQUIT",
        "",
        "",
        "SIGABRT",
        "",
        "",
        "SIGKILL",
        "",
        "SIGSEGV",
        "",
        "SIGPIPE",
        "SIGALRM",
        "SIGTERM",
    ]
    if signal >= 0 and signal < len(names) and names[signal].byte_length() > 0:
        return "signal: " + String(signal) + " (" + names[signal] + ")"
    return "signal: " + String(signal)


def _end_text(info: ExitInfo) -> String:
    """How the system describes the end of a program."""
    if info.exit_code >= Int32(0):
        return "exit status: " + String(info.exit_code)
    return _signal_text(Int(info.signal))


def _spec(program: String, args: List[String], env: Optional[List[String]]) -> ChildSpec:
    var spec = ChildSpec(program)
    for arg in args:
        spec.with_arg(arg)
    if env:
        var entries = env.value().copy()
        if len(entries) == 0:
            entries.append(String(_NO_ENV))
        spec.set_env(entries^)
    return spec^


struct SystemCommands(CommandRunner, HookRunner, Copyable, Movable):
    """The machine's programs, run under a limit and an output cap."""

    var limit_ms: Int
    """How long a run may take."""
    var cap: Int
    """The most bytes of output a run may print."""
    var group: Bool
    """Whether the runner is meant to lead a process group of its own (see the
    file header: komira's runner always does)."""

    def __init__(out self):
        """The default runner: `PROBE_LIMIT_MS` and `PROBE_OUTPUT_CAP`."""
        self.limit_ms = PROBE_LIMIT_MS
        self.cap = PROBE_OUTPUT_CAP
        self.group = False

    @staticmethod
    def bounded(limit_ms: Int, cap: Int) -> Self:
        """A runner that waits at most `limit_ms` and accepts `cap` bytes of
        output."""
        var runner = Self()
        runner.limit_ms = limit_ms
        runner.cap = cap
        return runner^

    @staticmethod
    def grouped(limit_ms: Int, cap: Int) -> Self:
        """Like `bounded`, for a program that leads a process group of its
        own, which an overrun kills whole."""
        var runner = Self.bounded(limit_ms, cap)
        runner.group = True
        return runner^

    def ran(self, program: String, args: List[String], env: Optional[List[String]]) -> Ran:
        """Runs `program` and says how it ended. `env` is the whole of its
        environment (`KEY=VALUE` entries), or none for the caller's. A spawn
        failure, then a cut standard output, then the limit, decide the answer
        in that order."""
        try:
            var out = run_with_timeout(_spec(program, args, env), self.limit_ms, self.cap)
            if out.stdout_cut():
                return Ran.overflow()
            if out.timed_out:
                return Ran.timed_out()
            var code = Optional[Int]()
            if out.exit.exit_code >= Int32(0):
                code = Int(out.exit.exit_code)
            return Ran.exited(code, _end_text(out.exit), out.stdout)
        except e:
            return Ran.spawn(String(e))

    def _checked(self, program: String, args: List[String], env: Optional[List[String]]) raises RunFailed -> String:
        var ran = self.ran(program, args, env)
        if ran.is_exited() and Bool(ran.code) and ran.code.value() == 0:
            return ran.stdout.copy()
        if ran.is_timed_out():
            raise RunFailed(program + ": timed out after " + limit_text(self.limit_ms))
        if ran.is_overflow():
            raise RunFailed(program + ": printed more than " + String(self.cap) + " bytes")
        raise RunFailed(program + ": " + ran.text)

    def run(mut self, program: String, args: List[String]) raises RunFailed -> String:
        """Runs `program` in the caller's environment and gives its output
        when it exits with status 0."""
        return self._checked(program, args, None)

    def run_in(mut self, program: String, args: List[String], env: List[String]) raises RunFailed -> String:
        """Like `run`, with exactly `env` as the program's environment."""
        return self._checked(program, args, Optional[List[String]](env.copy()))

    def run_streams(
        mut self, program: String, args: List[String], env: List[String], keep: Int, limit_ms: Int
    ) raises RunFailed -> Streams:
        """Like `run_in`, reading both streams, each kept to `keep` bytes (the
        first ones: see the file header), within the call's own `limit_ms`."""
        var streams = Streams()
        var out: RunOutput
        try:
            out = run_with_timeout(_spec(program, args, Optional[List[String]](env.copy())), limit_ms, keep)
        except e:
            raise RunFailed(program + ": " + String(e))
        if out.timed_out:
            raise RunFailed(program + ": timed out after " + limit_text(limit_ms))
        if out.exit.exit_code != Int32(0):
            raise RunFailed(program + ": " + _end_text(out.exit))
        streams.stdout.extend(out.stdout.as_bytes())
        streams.stderr.extend(out.stderr.as_bytes())
        streams.dropped = out.stdout_cut() or out.stderr_cut()
        return streams^

    def execute(mut self, program: String, args: List[String], env: List[String]) -> Ran:
        """Runs the readiness hook's `program` with exactly `env` and says how
        it ended."""
        return self.ran(program, args, Optional[List[String]](env.copy()))
