# =============================================================================
# program.mojo: the start of the server up to the serve: the words of the
# command line to a `ServerConfig`, or the text the process prints and the
# status it exits with.
#
# The port of `run_words` (crates/js-lease-server/src/lib.rs) from the parse
# of the arguments to `Config::from_cli`: a refused command line prints as
# clap prints it (stdout and status 0 for `--help` and `--version`, stderr
# and status 2 for a refusal); a refused start prints
# `js-lease-server: <refusal>` on stderr and exits with status 2.
# =============================================================================

from cli_flags import CliError

from js_config.config import ServerConfig
from js_config.config_file import load_config_file
from js_config.flags import ServerFlags, read_flags
from js_config.from_flags import config_from_flags, refuse_before_config
from js_config.refusal import EXIT_REFUSED, StartupError
from js_config.secret import SecretFiles


struct Refused(Copyable, Movable, Writable):
    """Why the program does not serve: the text to print, the status to exit
    with, and the stream the text goes to."""

    var exit_status: Int
    """The exit status of the process."""
    var text: String
    """The whole text to print, ending with a line break."""
    var to_stdout: Bool
    """Whether the text goes to standard output (`--help`, `--version`) and
    not to standard error."""

    def __init__(out self, exit_status: Int, var text: String, to_stdout: Bool):
        self.exit_status = exit_status
        self.text = text^
        self.to_stdout = to_stdout

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def refused_cli(e: CliError) -> Refused:
    """The refusal of a command line as the parser words it: its text, its
    status, and its stream."""
    return Refused(e.exit_status, e.text.copy(), e.to_stdout())


def refused_start(e: StartupError) -> Refused:
    """The refusal of a start: `js-lease-server: <where>: <reason>` on
    standard error, with the status of a bad flag."""
    return Refused(
        EXIT_REFUSED,
        String("js-lease-server: ") + String(e) + String("\n"),
        False,
    )


def _flags(args: List[String], version: String) raises Refused -> ServerFlags:
    """The flags of `args`, each through its parser."""
    try:
        return read_flags(args, version)
    except e:
        raise refused_cli(e)


def configure[
    F: SecretFiles
](args: List[String], version: String, files: F) raises Refused -> ServerConfig:
    """Everything `run_words` does before it serves: reads the flags, refuses
    what is refused before the file is looked at (`--pool-config`, the removed
    curve wait bound, a flag beside `--config`), then builds the configuration
    from the file `--config` names, or else from the flags. `args` are the
    arguments after the program's name; `version` is what `--version` prints;
    every secret file and the files of the configuration are read through
    `files`.
    """
    var flags = _flags(args, version)
    try:
        refuse_before_config(flags)
    except e:
        raise refused_start(e)
    if flags.config:
        try:
            return load_config_file(flags.config.value(), files)
        except e:
            raise refused_start(e)
    try:
        return config_from_flags(flags, files)
    except e:
        raise refused_start(e)
