# =============================================================================
# program.mojo: the program `js-lease-server`: its arguments in, its two
# streams out, its exit status.
#
# The port of `run_words` and `main` of crates/js-lease-server/src/lib.rs and
# program.rs, in their order:
#
#   1. the verb `update-hook` (the second word of the command line) is answered
#      by the host's updater hook before any flag is read;
#   2. the verb `job-store` is refused by name (refuse.mojo);
#   3. `configure` reads the flags (or the configuration file) and refuses what
#      js_config refuses; a help or version goes to standard output with
#      status 0, a refusal to standard error with status 2;
#   4. `refuse_unserved` refuses what this program does not serve, by name;
#   5. the signal handlers are installed, the warnings of the configuration are
#      logged, and the server serves until a stop: with the job service
#      (`--job-listen`) `serve_with_jobs` (jobs.mojo), else `serve`, which
#      binds the readiness, health and metrics listeners.
#
# Exit status: 0 an orderly stop, `--help` and `--version`; 2 a refusal; 1 a
# failure while serving. A refusal writes `js-lease-server: <text>` to
# standard error and nothing to standard output.
# =============================================================================

from std.sys import argv, exit

from clock import Clock
from js_config.config import ServerConfig
from js_config.numbers import LogLevel
from js_config.program import configure
from js_config.secret import HostFiles, SecretFiles
from js_server_update_hook.verb import FdOutput, Output, is_verb, run_machine
from js_state import SystemClock

from .jobs import serve_with_jobs
from .log import log
from .refuse import refuse_unserved, refuse_verb
from .serve import serve
from .signals import SignalSource, SystemSignals
from .version import PROGRAM, VERSION


trait UpdateHook(Movable):
    """What runs the verb `update-hook`."""

    def run(self, args: List[String]) -> Int:
        """Runs the verb on `args` (the program's name first) and returns the
        exit status."""
        ...


struct SystemHook(UpdateHook):
    """The hook over this machine: the declaration, the host's commands and
    its state store."""

    def __init__(out self):
        pass

    def run(self, args: List[String]) -> Int:
        """Runs the verb over the machine's ports."""
        return run_machine(args)


def run_with[
    F: SecretFiles,
    G: SignalSource,
    H: UpdateHook,
    C: Clock & Copyable,
    O: Output,
    E: Output,
](
    args: List[String],
    version: String,
    files: F,
    mut signals: G,
    hook: H,
    clock: C,
    mut out: O,
    mut err: E,
) -> Int:
    """The program with the arguments `args` (those after its name): writes to
    `out` and `err`, reads its files through `files`, its signals from
    `signals`, runs the verb `update-hook` through `hook` and reads time from
    `clock`. Returns the exit status."""
    var full = List[String]()
    full.append(String(PROGRAM))
    for word in args:
        full.append(word.copy())
    if is_verb(full):
        return hook.run(full)
    try:
        refuse_verb(args)
    except refused:
        err.put("js-lease-server: " + String(refused) + "\n")
        return 2
    var config: ServerConfig
    try:
        config = configure(args, version, files)
    except refusal:
        if refusal.to_stdout:
            out.put(refusal.text)
        else:
            err.put(refusal.text)
        return refusal.exit_status
    try:
        refuse_unserved(config)
    except refused:
        err.put("js-lease-server: " + String(refused) + "\n")
        return 2
    signals.install()
    log(err, config.log_level, LogLevel.Info, "starting " + version)
    for warning in config.warnings:
        log(err, config.log_level, LogLevel.Warn, warning)
    if config.job_listen:
        return serve_with_jobs(config, version, clock.copy(), signals, out, err)
    return serve(config, version, clock.copy(), signals, out, err)


def program_args() -> List[String]:
    """The arguments of the running program, after its name."""
    var all = argv()
    var rest = List[String]()
    for i in range(1, len(all)):
        rest.append(String(all[i]))
    return rest^


def main_program():
    """Runs `js-lease-server` over the real host and exits with its status."""
    var signals = SystemSignals()
    var out = FdOutput(1)
    var err = FdOutput(2)
    exit(
        run_with(
            program_args(),
            String(VERSION),
            HostFiles(),
            signals,
            SystemHook(),
            SystemClock(),
            out,
            err,
        )
    )
