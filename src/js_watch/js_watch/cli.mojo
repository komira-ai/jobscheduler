# =============================================================================
# cli.mojo: the command line: `run` watches, `abort` ends everything of one
# scheduler.
#
# The port of crates/js-watch/src/cli.rs. The arguments are read by komira's
# `cli_flags` (`clap`'s text, less its "a similar argument exists" tip); the
# program is `run_with` over its arguments, its two streams and the sleeper it
# waits with, and returns its exit status: 0 for success and for `--help` and
# `--version`, 2 for a usage error or a refused configuration, 1 when an abort's
# plan cannot be made or an instance was not stopped.
# =============================================================================

from cli_flags import CliError, Command, Flag
from clock import MonotonicClock
from js_alert import DELIVERY_LIMIT_NS, WebhookSink
from js_elastic import SchedulerId
from js_provider_lambdalabs import API_TIMEOUT_SECONDS

from .abort import command as abort_command
from .client import Failure, authorization_of, reader, refused
from .config import Config, LambdaTable
from .output import Output, Sleeper, put
from .status import HttpStatus
from .version import VERSION
from .view import LambdaView
from .watcher import Pause, TickClock, Watcher

comptime _RUN = 0
comptime _ABORT = 1


def _program() -> Command:
    """The command line: the program, `run` and `abort`."""
    var run = (
        Command("run", "Compares the cloud with the lease server's status and alerts. Read-only")
        .flag(Flag.string("config", "The configuration file").value("CONFIG").required())
        .flag(
            Flag.unsigned(
                "ticks", "Stop after this many ticks (a cron job uses 1); without it, run until killed"
            ).value("TICKS")
        )
    )
    var abort = (
        Command(
            "abort",
            "Terminates everything that carries one scheduler's marks. A dry run unless `--apply` is given",
        )
        .flag(
            Flag.string("config", "The configuration file (its `[lambda]` table holds the credentials)")
            .value("CONFIG")
            .required()
        )
        .flag(Flag.choice("cloud", "The cloud", ["lambda"]).value("CLOUD").required())
        .flag(
            Flag.string("scheduler-id", "The id of the scheduler whose instances are stopped")
            .value("SCHEDULER_ID")
            .required()
        )
        .flag(Flag.switch("apply", "Really stop them. Without it nothing is stopped"))
    )
    return (
        Command("js-watch", "Watches a scheduler's cloud from outside the lease server, and aborts it")
        .with_version(String(VERSION))
        .subcommand(run^)
        .subcommand(abort^)
        .requires_subcommand()
    )


struct _Invocation(Movable):
    """What the command line asks for."""

    var which: Int
    var config: String
    var ticks: Optional[UInt64]
    var scheduler_id: String
    var apply: Bool

    def __init__(out self):
        self.which = _RUN
        self.config = String()
        self.ticks = None
        self.scheduler_id = String()
        self.apply = False


def _invocation(args: List[String]) raises CliError -> _Invocation:
    """Reads `args`: raises the `CliError` that carries the text to print and
    the exit status."""
    var flags = _program().parse(args)
    var read = _Invocation()
    ref sub = flags.subcommand()
    read.config = sub.string("config")
    if flags.subcommand_name() == "run":
        if sub.given("ticks"):
            read.ticks = Optional[UInt64](sub.unsigned("ticks"))
    else:
        read.which = _ABORT
        read.scheduler_id = sub.string("scheduler-id")
        read.apply = sub.switch("apply")
    return read^


struct _Elapsed(TickClock):
    """The time since the run began, on the monotonic clock."""

    var _clock: MonotonicClock
    var _origin: UInt64

    def __init__(out self):
        self._clock = MonotonicClock()
        self._origin = self._clock.now_ns()

    def now_ns(mut self) -> UInt64:
        return self._clock.now_ns() - self._origin


struct _Counted[S: Sleeper](Pause):
    """The pause between ticks: `interval_ns` by the sleeper, and no more
    ticks once `left` runs out. `--ticks 0` runs one tick, as 1 does."""

    var _left: Optional[UInt64]
    var _interval_ns: UInt64
    var _sleeper: Self.S

    def __init__(out self, ticks: Optional[UInt64], interval_ns: UInt64, var sleeper: Self.S):
        self._left = ticks
        self._interval_ns = interval_ns
        self._sleeper = sleeper^

    def pause(mut self) -> Bool:
        if self._left:
            var left = self._left.value()
            self._left = Optional[UInt64](left - 1 if left > 0 else 0)
            if self._left.value() == 0:
                return False
        self._sleeper.sleep(self._interval_ns)
        return True


def _sink(config: Config) raises Failure -> WebhookSink:
    """The webhook sink the configuration names."""
    var authorization = Optional[String]()
    if config.alerts.webhook_token_file:
        authorization = Optional[String](authorization_of(config.alerts.webhook_token_file.value()))
    try:
        return WebhookSink(config.alerts.webhook_url, authorization, "js-watch", DELIVERY_LIMIT_NS)
    except e:
        raise refused(e)


def _watch[S: Sleeper](path: String, ticks: Optional[UInt64], sleeper: S) raises Failure:
    """`run`: builds the watcher from the file and drives it."""
    var config: Config
    try:
        config = Config.load(path)
    except e:
        raise refused(e)
    var scheduler: SchedulerId
    try:
        scheduler = SchedulerId.new(config.scheduler_id)
    except e:
        raise refused(e)
    var table: LambdaTable
    try:
        table = config.lambda_table()
    except e:
        raise refused(e)
    var cloud = LambdaView(reader(table, scheduler))
    var status: HttpStatus
    try:
        status = HttpStatus(config.status_url, UInt64(API_TIMEOUT_SECONDS) * 1_000_000_000)
    except e:
        raise refused(e)
    var watcher = Watcher(cloud^, status^, _sink(config), config.settings())
    var clock = _Elapsed()
    var pause = _Counted(ticks, config.interval_ns(), sleeper.copy())
    watcher.drive(clock, pause)


def _say[O: Output](mut output: O, text: String):
    """Writes `text`; a stream that cannot be written to is not a reason to
    fail."""
    try:
        put(output, text)
    except:
        pass


def _usage_of_program(text: String) -> String:
    """`text` with the usage line of the program as clap writes it: the program
    has no option but the help and the version, which its usage line leaves out,
    where `cli_flags` writes `[OPTIONS]` after the name of any command."""
    return text.replace("Usage: js-watch [OPTIONS] <COMMAND>", "Usage: js-watch <COMMAND>")


def run_with[
    S: Sleeper, O: Output, E: Output
](args: List[String], var out: O, var err: E, mut sleeper: S) -> Int:
    """The program `js-watch` with the arguments `args` (those after its
    name): it writes to `out` and `err`, waits between ticks with `sleeper`
    and returns its exit status. The help and the version go to `out` and exit
    0; a command line that is refused goes to `err` and exits 2; a failure is
    `js-watch: <message>` on `err` and exits with its status."""
    var invocation: _Invocation
    try:
        invocation = _invocation(args)
    except e:
        var text = _usage_of_program(e.text)
        if e.to_stdout():
            _say(out, text)
        else:
            _say(err, text)
        return e.exit_status
    try:
        if invocation.which == _RUN:
            _watch(invocation.config, invocation.ticks, sleeper)
        else:
            abort_command(invocation.config, invocation.scheduler_id, invocation.apply, out)
    except failure:
        _say(err, String("js-watch: ", failure.message, "\n"))
        return failure.code
    return 0
