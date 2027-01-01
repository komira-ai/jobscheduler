# =============================================================================
# flags.mojo: the typed flags of the agent, and the refusal of a command line.
#
# `read_agent_flags` reads a command line as `execute` of the Rust crate does
# before it starts anything: it expands `--flags-file` (a failure is
# `js-agent: <error>` with status 2), refuses a removed flag or a flag of the
# other platform (the same form), refuses by name a flag of a part this release
# does not serve yet (the design's section 5.2; the same form and status), then
# parses what is left with the command `agent_command` declares, and reads each
# `KEY=VALUE` flag as the Rust `key_value` does. A refusal of the parser keeps
# its own text, status and stream (`--help` and `--version` go to standard
# output with status 0), with no `js-agent:` prefix, as clap prints it.
#
# `agent_command` declares only the flags this release serves, and the two it
# accepts and ignores (hidden, as the Rust ones are): the Rust value names, and
# the help of each as clap prints it (the first paragraph of the Rust doc
# comment on one line, without its trailing period). Every other flag is
# refused by name before the parser sees it.
#
# Differences from Rust: a value that is not `KEY=VALUE` is named in the error
# as the parser's own refusal words it, `error: invalid value '<text>' for
# '--label <KEY=VALUE>': <reason>`, and the value named is the one that is
# wrong (not the first given).
# =============================================================================

from cli_flags import CliError, CliErrorKind, Command, Flag, Parsed

from .cli import EXIT_USAGE, PROGRAM, not_served_flag, removed_flag
from .flags_file import expand_with
from .seams import FileReader
from .text import debug_quoted

comptime ABOUT = "Registers this machine with a lease server and keeps it registered"
"""What `--help` says the program is."""

comptime _MORE_INFO = "\n\nFor more information, try '--help'.\n"


@fieldwise_init
struct BadValue(Copyable, Movable, Writable):
    """The reason a value parser refuses a text, without the flag: the caller
    names that."""

    var reason: String
    """What is wrong with the text."""

    def write_to(self, mut writer: Some[Writer]):
        """Writes the reason."""
        writer.write(self.reason)


@fieldwise_init
struct KeyValue(Copyable, Movable, Equatable):
    """A `KEY=VALUE` flag value, split at the first `=`."""

    var key: String
    """The text before the first `=`."""
    var value: String
    """The text after it."""

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value


def key_value(text: String) raises BadValue -> KeyValue:
    """`key=value` split at the first `=`; a text with none is refused as
    `"<text>" is not key=value`, the text quoted as Rust's `{:?}` quotes it."""
    var eq = text.find("=").or_else(-1)
    if eq < 0:
        raise BadValue(debug_quoted(text) + " is not key=value")
    return KeyValue(String(text[byte=0:eq]), String(text[byte = eq + 1 :]))


struct AgentFlags(Copyable, Movable):
    """The flags of the agent this release serves, read: the hello's and the
    two it ignores."""

    var server: String
    """`--server`: the lease server."""
    var pool: String
    """`--pool`: the pool the host asks to join."""
    var host_id: Optional[String]
    """`--host-id`."""
    var host_id_from_facts: Optional[String]
    """`--host-id-from-facts`: the path of a facts file."""
    var labels: List[KeyValue]
    """Each `--label`, in the order given."""
    var capabilities: List[KeyValue]
    """Each `--capability`, in the order given."""
    var cpu_millis: Optional[UInt64]
    """`--cpu-millis`."""
    var memory_bytes: Optional[UInt64]
    """`--memory-bytes`."""
    var gpus: Optional[UInt64]
    """`--gpus`."""
    var gpu_class: Optional[String]
    """`--gpu-class`."""
    var scratch_root: Optional[String]
    """`--scratch-root`."""
    var scratch_low_water_gib: Optional[UInt64]
    """`--scratch-low-water-gib`."""
    var no_jobs: Bool
    """`--no-jobs`."""
    var token_file: Optional[String]
    """`--token-file`, accepted and ignored."""
    var instance_file: Optional[String]
    """`--instance-file`, accepted and ignored."""

    def __init__(out self, var server: String, var pool: String):
        """The flags of a command line that gives only `--server` and
        `--pool`."""
        self.server = server^
        self.pool = pool^
        self.host_id = None
        self.host_id_from_facts = None
        self.labels = List[KeyValue]()
        self.capabilities = List[KeyValue]()
        self.cpu_millis = None
        self.memory_bytes = None
        self.gpus = None
        self.gpu_class = None
        self.scratch_root = None
        self.scratch_low_water_gib = None
        self.no_jobs = False
        self.token_file = None
        self.instance_file = None


def ignored_flags(flags: AgentFlags) -> List[String]:
    """One warning for each flag the agent accepts and ignores that `flags`
    gives: `--token-file`, then `--instance-file`."""
    var out = List[String]()
    var tail = String(
        " is accepted and ignored: agents are admitted by host certificate only"
        " (--host-cert and --host-key)"
    )
    if flags.token_file:
        out.append(String("--token-file") + tail)
    if flags.instance_file:
        out.append(String("--instance-file") + tail)
    return out^


def agent_command(version: String) -> Command:
    """The command line of the agent as this release reads it: the served
    flags and the two ignored ones, in the order clap lists them, answering
    `--version` with `js-agent {version}`."""
    var command = Command(String(PROGRAM), String(ABOUT)).with_version(version)
    command = command^.flag(
        Flag.string(
            "server",
            "The lease server, such as `https://leases.example:7300`. Plain"
            " `http://` is accepted for a loopback host only: the host"
            " certificate is presented in a TLS handshake, which a plain"
            " connection has none of",
        ).value("URL").required()
    )
    command = command^.flag(
        Flag.string(
            "token-file",
            "Accepted and ignored: a host is identified by its certificate"
            " (`--host-cert` and `--host-key`). Kept so a unit that still"
            " passes it starts; the agent warns once and never reads the file",
        ).value("PATH").hidden()
    )
    command = command^.flag(
        Flag.string(
            "instance-file",
            "Accepted and ignored: a host is identified by its certificate"
            " (`--host-cert` and `--host-key`). Kept so a unit that still"
            " passes it starts; the agent warns once and never reads the file",
        ).value("PATH").hidden()
    )
    command = command^.flag(
        Flag.string("pool", "The pool this host asks to join").value("NAME").required()
    )
    command = command^.flag(
        Flag.string(
            "host-id",
            "The id this host registers under. By default a salted hash of the"
            " machine id (`/etc/machine-id`, or the platform UUID on a Mac),"
            " never the machine id itself. With the crun runtime one agent may"
            " hold a host id: the claim is a lock file in the directory above"
            " `--scratch-root`, so agents that share a host id must share that"
            " directory to be refused",
        ).value("ID").conflicts_with("host-id-from-facts")
    )
    command = command^.flag(
        Flag.string(
            "host-id-from-facts",
            "A facts file of hostkeeper's daemon"
            " (`/var/lib/hostkeeper/facts.json`): the id this host registers"
            " under is its `host_id`. Read when the agent starts; a file that"
            " cannot be read or used stops the agent",
        ).value("PATH")
    )
    command = command^.flag(
        Flag.string(
            "label",
            "A label to put on the host, as `key=value`. May be given more"
            " than once; a key given twice takes its last value",
        ).value("KEY=VALUE").repeatable()
    )
    command = command^.flag(
        Flag.string(
            "capability",
            "A capability to report, as `key=value`. May be given more than"
            " once. `os` and `arch` are detected and cannot be set",
        ).value("KEY=VALUE").repeatable()
    )
    command = command^.flag(
        Flag.unsigned(
            "cpu-millis",
            "Offer at most this many thousandths of a CPU core. A flag only"
            " lowers what is detected",
        ).value("N")
    )
    command = command^.flag(
        Flag.unsigned(
            "memory-bytes",
            "Offer at most this many bytes of memory. A flag only lowers what"
            " is detected",
        ).value("N")
    )
    command = command^.flag(
        Flag.unsigned(
            "gpus",
            "Offer at most this many GPUs; `0` offers none. A flag only lowers"
            " what is detected",
        ).value("N")
    )
    command = command^.flag(
        Flag.string(
            "gpu-class",
            "Name the offered GPUs' class, instead of the one derived from the"
            " detected model. Allowed only when at least one GPU is offered",
        ).value("CLASS")
    )
    command = command^.flag(
        Flag.unsigned(
            "scratch-low-water-gib",
            "The most GiB of the scratch root's free disk the agent keeps back"
            " from jobs: the disk it offers is the free space of that volume"
            " when the agent starts minus this (0 when this is more). Needs"
            " `--scratch-root`. Without it, the free space is offered",
        ).value("GIB")
    )
    command = command^.flag(
        Flag.string(
            "scratch-root",
            "The directory under which every run gets a private scratch"
            " directory (`0700`). It must be owned by the user running the"
            " agent, with no permission for group or others. Required unless"
            " `--no-jobs`. With the crun runtime the image store and the claim"
            " files are kept in the directory above it, which must be on the"
            " same file system, and every directory above the root must be"
            " owned by root or by the agent's user with no group or other"
            " write",
        ).value("PATH")
    )
    command = command^.flag(
        Flag.switch(
            "no-jobs",
            "Start an agent that runs no job: it registers, says hello and"
            " heartbeats, and reports none of the runtime capabilities. It"
            " takes no flag of the runtime this build runs (Linux: crun, or the"
            " container engine; macOS: the native runtime)",
        )
    )
    return command^


struct AgentRefusal(Copyable, Movable, Writable):
    """Why the agent does not start: the text to print, the status to exit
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
        """Writes the text."""
        writer.write(self.text)


def _usage(why: String) -> AgentRefusal:
    """The refusal `js-agent: <why>` with the status of a bad flag."""
    return AgentRefusal(EXIT_USAGE, String("js-agent: ", why, "\n"), False)


def _optional(parsed: Parsed, name: String) raises CliError -> Optional[String]:
    """The string flag `--<name>` when given."""
    if parsed.has(name):
        return Optional[String](parsed.string(name))
    return None


def _optional_number(
    parsed: Parsed, name: String
) raises CliError -> Optional[UInt64]:
    """The unsigned flag `--<name>` when given."""
    if parsed.has(name):
        return Optional[UInt64](parsed.unsigned(name))
    return None


def _pairs(
    parsed: Parsed, name: String, spec: String
) raises CliError -> List[KeyValue]:
    """Every value of the repeatable `--<name>` as `KEY=VALUE`, in order; the
    first that is not one is raised as the parser words a refused value."""
    var out = List[KeyValue]()
    for text in parsed.strings(name):
        try:
            out.append(key_value(text))
        except e:
            raise CliError(
                CliErrorKind.INVALID_VALUE,
                String("--", name),
                String(
                    "error: invalid value '",
                    text,
                    "' for '--",
                    name,
                    " <",
                    spec,
                    ">': ",
                    e.reason,
                    _MORE_INFO,
                ),
                EXIT_USAGE,
            )
    return out^


def _read(parsed: Parsed) raises CliError -> AgentFlags:
    """The flags the parser found, each through its reader."""
    var flags = AgentFlags(parsed.string("server"), parsed.string("pool"))
    flags.host_id = _optional(parsed, "host-id")
    flags.host_id_from_facts = _optional(parsed, "host-id-from-facts")
    flags.labels = _pairs(parsed, "label", "KEY=VALUE")
    flags.capabilities = _pairs(parsed, "capability", "KEY=VALUE")
    flags.cpu_millis = _optional_number(parsed, "cpu-millis")
    flags.memory_bytes = _optional_number(parsed, "memory-bytes")
    flags.gpus = _optional_number(parsed, "gpus")
    flags.gpu_class = _optional(parsed, "gpu-class")
    flags.scratch_root = _optional(parsed, "scratch-root")
    flags.scratch_low_water_gib = _optional_number(
        parsed, "scratch-low-water-gib"
    )
    flags.no_jobs = parsed.switch("no-jobs")
    flags.token_file = _optional(parsed, "token-file")
    flags.instance_file = _optional(parsed, "instance-file")
    return flags^


def read_agent_flags[
    R: FileReader
](
    args: List[String], euid: UInt32, files: R, version: String
) raises AgentRefusal -> AgentFlags:
    """The flags of the command line `args` (the program name first), read as
    the agent reads them: a `--flags-file` is expanded as user `euid` through
    `files`, a removed flag, a flag of the other platform and a flag of a part
    this release does not serve are refused by name, and the rest goes to the
    parser of `agent_command(version)`. A refusal is raised with the text to
    print, the status to exit with and the stream the text goes to."""
    var words = args.copy()
    try:
        words = expand_with(args, euid, files)
    except e:
        raise _usage(String(e))
    var removed = removed_flag(words)
    if removed:
        raise _usage(removed.value())
    var unserved = not_served_flag(words)
    if unserved:
        raise _usage(unserved.value())
    var rest = List[String]()
    for i in range(1, len(words)):
        rest.append(words[i].copy())
    try:
        var parsed = agent_command(version).parse(rest)
        return _read(parsed)
    except e:
        raise AgentRefusal(e.exit_status, e.text.copy(), e.to_stdout())
