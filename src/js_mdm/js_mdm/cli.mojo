# =============================================================================
# cli.mojo: the command line: parsing, dispatch and the exit code.
#
# The port of crates/js-mdm/src/cli.rs over komira's `cli_flags` (which words the help and the refusals as clap 4 does).
# What clap does and `cli_flags` does not is added around it: `--only` is checked against the pinned tools, and `install`
# needs `--bin-dir` unless it is given `--uninstall` (the two conflict).
# =============================================================================

from cli_flags import CliError, CliErrorKind, Command, EXIT_USAGE, Flag, Parsed
from js_host_step import Host, Mode
from js_mdm_core import Acme, MdmConfig, Pins, Tool, debug_quote

from ._host import read_of
from ._text import lossy
from .env import Download, Env, Output, RandomSource, put
from .error import MdmError
from .fetch import Fetch, MAX_ARCHIVE, fetch_run
from .install import Install, install_run, install_run_uninstall
from .tls import tls_run
from .verify import Verify, verify_run
from .version import VERSION

comptime _ABOUT: String = (
    "js-mdm: MDM for enrolling Macs as compute hosts, on a Linux host. Every verb prints its plan by default; --apply"
    " acts. Exit 0 done, 1 a step or check failed, 2 refused"
)
comptime _TRY_HELP: String = "\n\nFor more information, try '--help'.\n"


def _program() -> Command:
    """The command line of `js-mdm`, as clap's derive declares it."""
    var fetch = (
        Command("fetch", "Download the pinned upstream archives (as yourself, not root)")
        .flag(
            Flag.string("dir", "Where the archives go: absolute, outside every git work tree")
            .value("DIR")
            .required()
        )
        .flag(
            Flag.string("only", "Only this tool (repeatable); every pinned tool by default")
            .value("ONLY")
            .repeatable()
        )
        .flag(Flag.switch("apply", "Download; without it the plan is printed"))
    )
    var install = (
        Command("install", "Install the services (root), or with --uninstall take their units away")
        .flag(Flag.string("config", "The settings file").value("CONFIG").required())
        .flag(
            Flag.string("bin-dir", "Where `fetch` put the archives")
            .value("BIN_DIR")
            .conflicts_with("uninstall")
        )
        .flag(
            Flag.switch(
                "uninstall", "Stop and disable the units and move their files aside; state and secrets stay"
            )
        )
        .flag(Flag.switch("apply", "Act; without it the plan is printed"))
    )
    var tls = (
        Command(
            "tls",
            (
                "The TLS certificate over ACME DNS-01 and its renewal (root). Only the checks before the plan refuse"
                " without changing anything: the plan runs in two parts, and when the certificate is not there after"
                " the issuing unit ran, the run fails (exit 1) with the units already written; run it again once the"
                " cause is fixed"
            ),
        )
        .flag(Flag.string("config", "The settings file").value("CONFIG").required())
        .flag(Flag.switch("apply", "Act; without it the plan is printed"))
    )
    var verify = (
        Command("verify", "Read-only health checks, and installed files compared with the render")
        .flag(Flag.string("config", "The settings file").value("CONFIG").required())
        .flag(
            Flag.string(
                "ignore",
                (
                    "Leave out of both texts of every file the lines equal to this one, whole (repeatable; every line"
                    " left out is printed)"
                ),
            )
            .value("IGNORE")
            .repeatable()
        )
    )
    return (
        Command("js-mdm", _ABOUT)
        .with_version(VERSION)
        .subcommand(fetch^)
        .subcommand(install^)
        .subcommand(tls^)
        .subcommand(verify^)
        .requires_subcommand()
    )


struct _Verb(Copyable, Movable):
    """The verb a command line names and the flags it gives."""

    var name: String
    var dir: String
    var only: List[Tool]
    var config: String
    var bin_dir: Optional[String]
    var uninstall: Bool
    var apply: Bool
    var ignore: List[String]

    def __init__(out self, name: String):
        self.name = name
        self.dir = String()
        self.only = List[Tool]()
        self.config = String()
        self.bin_dir = None
        self.uninstall = False
        self.apply = False
        self.ignore = List[String]()


def _both_missing(args: List[String], var error: CliError) -> CliError:
    """`error`, with `--bin-dir` named beside `--config` when `install` lacks both
    (clap's `required_unless_present` lists every missing argument in one error)."""
    if error.kind != CliErrorKind.MISSING_REQUIRED or error.argument != "--config":
        return error^
    if len(args) == 0 or args[0] != "install":
        return error^
    for i in range(len(args)):
        if args[i].startswith("--bin-dir") or args[i] == "--uninstall":
            return error^
    var seam = String("\n  --config <CONFIG>")
    var at = error.text.find(seam).or_else(-1)
    if at < 0:
        return error^
    var end = at + seam.byte_length()
    var text = error.text.copy()
    error.text = String(text[byte=:end], "\n  --bin-dir <BIN_DIR>", text[byte=end:])
    return error^


def _read_verb(args: List[String]) raises CliError -> _Verb:
    """The verb `args` name, or the `CliError` to print."""
    var parsed: Parsed
    try:
        parsed = _program().parse(args)
    except e:
        raise _both_missing(args, e^)
    var verb = _Verb(parsed.subcommand_name())
    ref flags = parsed.subcommand()
    if verb.name == "fetch":
        verb.dir = flags.string("dir")
        var named = flags.strings("only")
        for i in range(len(named)):
            var tool = Tool.named(named[i])
            if not tool:
                raise CliError(
                    CliErrorKind.INVALID_VALUE,
                    "--only",
                    "error: invalid value '"
                    + named[i]
                    + "' for '--only <ONLY>': "
                    + debug_quote(named[i])
                    + " is not a pinned tool"
                    + _TRY_HELP,
                    EXIT_USAGE,
                )
            verb.only.append(tool.value())
        verb.apply = flags.switch("apply")
    elif verb.name == "install":
        verb.config = flags.string("config")
        verb.uninstall = flags.switch("uninstall")
        verb.apply = flags.switch("apply")
        if flags.given("bin-dir"):
            verb.bin_dir = Optional[String](flags.string("bin-dir"))
        elif not verb.uninstall:
            raise CliError(
                CliErrorKind.MISSING_REQUIRED,
                "--bin-dir",
                "error: the following required arguments were not provided:\n  --bin-dir <BIN_DIR>\n\nUsage: js-mdm"
                " install --config <CONFIG> --bin-dir <BIN_DIR>"
                + _TRY_HELP,
                EXIT_USAGE,
            )
    elif verb.name == "tls":
        verb.config = flags.string("config")
        verb.apply = flags.switch("apply")
    else:
        verb.config = flags.string("config")
        verb.ignore = flags.strings("ignore")
    return verb^


def _mode(apply: Bool) -> Mode:
    """`Mode.APPLY` when `apply`, else the dry run."""
    if apply:
        return Mode.APPLY
    return Mode.DRY_RUN


def _read_config[H: Host & Deinitable](host: H, path: String) raises MdmError -> String:
    """The settings file's text."""
    var bytes = read_of(host, path)
    if not bytes:
        raise MdmError.no_file(path)
    return lossy(bytes.value())


def _dispatch[
    H: Host & Deinitable, N: Download, R: RandomSource, O: Output
](verb: _Verb, mut env: Env[H, N, R], pins: Pins, mut out: O) raises MdmError -> Bool:
    """Carries the verb out; false when a check failed."""
    if verb.name == "fetch":
        fetch_run(env, Fetch(verb.dir, verb.only.copy()), pins, _mode(verb.apply), out)
        return True
    if verb.name == "install":
        var written = _read_config(env.host, verb.config)
        var settings: MdmConfig
        try:
            settings = MdmConfig.parse(written)
        except e:
            raise MdmError.config(e)
        if not verb.uninstall and verb.bin_dir:
            var a = Install(settings^, verb.bin_dir.value(), MAX_ARCHIVE)
            install_run(env, a, pins, _mode(verb.apply), out)
        else:
            install_run_uninstall(env, settings, _mode(verb.apply), out)
        return True
    var text = _read_config(env.host, verb.config)
    var config: MdmConfig
    try:
        config = MdmConfig.parse(text)
    except e:
        raise MdmError.config(e)
    if verb.name == "tls":
        var required: Acme
        try:
            required = Acme.parse(text)
        except e:
            raise MdmError.config(e)
        tls_run(env, config, required, _mode(verb.apply), out)
        return True
    var acme = Optional[Acme]()
    try:
        acme = Optional[Acme](Acme.parse(text))
    except _:
        pass
    return verify_run(env, Verify(config^, acme^, verb.ignore.copy()), out)


def _plain_usage(text: String) -> String:
    """`text` with the program's own usage line as clap prints it: `cli_flags` writes `[OPTIONS]` after every command,
    clap leaves it out of one whose only options are `--help` and `--version`."""
    return String(text).replace("Usage: js-mdm [OPTIONS] <COMMAND>", "Usage: js-mdm <COMMAND>")


def cli_run_with[
    H: Host & Deinitable, N: Download, R: RandomSource, O: Output, E: Output
](args: List[String], mut env: Env[H, N, R], pins: Pins, mut out: O, mut err: E) -> Int:
    """Runs the verb `args` (the program's arguments, without its name) name, with `pins`, over `env`; writes the plan and
    the report to `out` and the refusals to `err`. The exit code: 0 done, 1 a step, download or check failed, 2 refused or
    a bad command line. Never raises."""
    var verb: _Verb
    try:
        verb = _read_verb(args)
    except e:
        try:
            var text = _plain_usage(e.text)
            if e.to_stdout():
                put(out, text)
            else:
                put(err, text)
        except _:
            pass
        return e.exit_status
    try:
        if _dispatch(verb, env, pins, out):
            return 0
        return 1
    except e:
        var word = String("FAILED")
        if e.exit_code() == 2:
            word = "REFUSED"
        try:
            put(err, word + ": " + e.text() + "\n")
        except _:
            pass
        return e.exit_code()


def cli_run[
    H: Host & Deinitable, N: Download, R: RandomSource, O: Output, E: Output
](args: List[String], mut env: Env[H, N, R], mut out: O, mut err: E) -> Int:
    """`cli_run_with` with the built-in pins."""
    return cli_run_with(args, env, Pins.built_in(), out, err)
