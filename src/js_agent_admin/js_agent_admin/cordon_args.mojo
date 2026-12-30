# =============================================================================
# cordon_args.mojo: the command line of `js-agent cordon` and where it connects.
#
# The port of crates/js-agent/src/cordon/args.rs, on komira's `cli_flags`.
# `parse_args` reads the flags after the verb: `--for` (required), `--server`
# (required unless `--flags-file` names it), the connection and identity flags,
# `--lease-secs` (1 to 3600, default 300), `--holder` and `--take-over`, and
# the two hidden flags of an earlier release (`--state-root`, `--token-file`).
# A refused command line (or the help) is raised as a `Refusal` with the text
# to print. `settings` is where the verb connects: the verb's own flags, or,
# with `--flags-file`, the session flags of the agent's flags file read as the
# agent reads it (the same owner and mode rules). `login` is the host
# certificate and key the verb presents.
#
# Differences from Rust: `--for` is counted in whole seconds, and a total past
# the seconds a millisecond count holds is refused like any other too large
# one; the words of a refused command line are komira's `cli_flags` (clap's
# form); a flags file may carry agent flags this verb does not read, which are
# passed over, and the verb reads the session flags of the file itself.
# =============================================================================

from cli_flags import CliError, CliErrorKind, Command, Flag, Parsed

from js_agent_host.flags import BadValue, agent_command
from js_agent_host.flags_file import expand_with
from js_agent_host.seams import FileReader
from js_agent_host.text import debug_quoted
from js_types import CordonHolder

from .own_host import MAX_CORDON_SECS

comptime MAX_WINDOW_SECS: UInt64 = 18_446_744_073_709_551
"""The most seconds `--for` may name: what a count of milliseconds holds."""

comptime DEFAULT_LEASE_SECS: UInt64 = 300
"""The length of each cordon request when `--lease-secs` is not given."""

comptime AFTER_HELP = (
    "The verb cordons this host on the lease server (no new lease is placed on it) as a named holder (--holder, by"
    " default a name made for this run and printed on the cordoned line), renews the cordon every third of"
    " --lease-secs until --for has passed, and lifts it. Every call names the holder, so the server says whose the"
    " cordon is: the verb extends and lifts its own and never another holder's. It prints one line per state change"
    " on standard output:\n"
    "\n"
    "  cordoned host=<id> holder=<h> expires_in_ms=<n> leases=<n>\n"
    "                                                    the cordon was placed (or taken over, or\n"
    "                                                    placed again after a lapse of ours)\n"
    "  idle host=<id>                                    once: no lease, not releasing, no mark\n"
    "  lifted host=<id>                                  the cordon was lifted at the end or on a stop\n"
    "  lapsed host=<id>                                  the cordon had lapsed already, nothing to lift\n"
    "  kept host=<id> reason=already_cordoned holder=<h|-> expires_in_ms=<n>\n"
    "                                                    another holder's cordon was found; it is not\n"
    "                                                    extended and not lifted\n"
    "  kept host=<id> reason=taken_over holder=<h|->     our cordon lapsed and another holder's took\n"
    "                                                    its place, or it was taken over; not lifted\n"
    "\n"
    "With --take-over the cordon in force is taken over whoever holds it, and held and lifted as the verb's own. A"
    " cordon found is not extended: one whose holder died lapses within its last --lease-secs, and the next run"
    " then places its own cordon; to go on sooner, take it over, or lift it with `js host uncordon --host-id <id>`."
    " The verb needs a lease server of this release (an earlier one refuses the holder with invalid-cordon).\n"
    "\n"
    "On a host the agent runs on, give the agent's own flags file (--flags-file /etc/js-agent/flags): the server,"
    " the host id and the host certificate are then the agent's. When the server refuses the certificate, standard"
    " error says what was sent and for which host.\n"
    "\n"
    "SIGTERM, SIGINT and SIGHUP (the end of an ssh session) end the window early and lift the cordon. A process that"
    " is killed with SIGKILL (or loses the machine) lifts nothing: the cordon is a lease that is renewed, and it"
    " lapses by itself within --lease-secs of the last renewal.\n"
    "\n"
    "Exit status: 0 held and lifted (or lapsed), 1 a server or credential error, 2 a wrong flag or file, 3 another"
    " holder's cordon was found, at the start or later (it is left in place)."
)
"""What `--help` says after the flags."""


@fieldwise_init
struct Refusal(Copyable, Movable, Writable):
    """A command line or flags file the verb refuses: the text to print and
    whether it is the help (standard output, status 0) or a refusal (standard
    error, status 2)."""

    var text: String
    """The text, without a final line end."""
    var help: Bool
    """Whether it is the help."""

    def write_to(self, mut writer: Some[Writer]):
        """Writes the text."""
        writer.write(self.text)


struct Args(Copyable, Movable):
    """The flags of `js-agent cordon`."""

    var flags_file: Optional[String]
    """`--flags-file`: the agent's flags file."""
    var server: Optional[String]
    """`--server`: the lease server."""
    var state_root: Optional[String]
    """`--state-root`: accepted and ignored."""
    var token_file: Optional[String]
    """`--token-file`: accepted and ignored."""
    var host_cert: Optional[String]
    """`--host-cert`: the host's certificate."""
    var host_key: Optional[String]
    """`--host-key`: the key of `--host-cert`."""
    var ca_cert: Optional[String]
    """`--ca-cert`: the certificate to trust."""
    var host_id: Optional[String]
    """`--host-id`: the host to cordon."""
    var host_id_from_facts: Optional[String]
    """`--host-id-from-facts`: the facts file that names the host."""
    var window_secs: UInt64
    """`--for` in seconds."""
    var lease_secs: UInt64
    """`--lease-secs`."""
    var holder: Optional[CordonHolder]
    """`--holder`."""
    var take_over: Bool
    """`--take-over`."""

    def __init__(out self):
        """The flags of a command line that gave none."""
        self.flags_file = None
        self.server = None
        self.state_root = None
        self.token_file = None
        self.host_cert = None
        self.host_key = None
        self.ca_cert = None
        self.host_id = None
        self.host_id_from_facts = None
        self.window_secs = 0
        self.lease_secs = DEFAULT_LEASE_SECS
        self.holder = None
        self.take_over = False


def _bad(text: String) -> BadValue:
    return BadValue(debug_quoted(text) + " is not a duration such as 90m, 2h or 1h30m (units s, m, h, d)")


def parse_window(text: String) raises BadValue -> UInt64:
    """A length of time as `<n><unit>` terms, such as `90m` or `1h30m`, in
    seconds. Units are `s`, `m`, `h` and `d`; a total of zero, one past
    `MAX_WINDOW_SECS` or a number left without a unit is refused."""
    var total: UInt64 = 0
    var ok = True
    var number: UInt64 = 0
    var digits = 0
    var number_ok = True
    for b in text.as_bytes():
        if b >= UInt8(48) and b <= UInt8(57):
            var d = UInt64(Int(b) - 48)
            if number > (UInt64.MAX - d) // 10:
                number_ok = False
            else:
                number = number * 10 + d
            digits += 1
            continue
        var unit: UInt64 = 0
        if b == UInt8(ord("s")):
            unit = 1
        elif b == UInt8(ord("m")):
            unit = 60
        elif b == UInt8(ord("h")):
            unit = 3600
        elif b == UInt8(ord("d")):
            unit = 86400
        else:
            raise _bad(text)
        if digits == 0 or not number_ok or number > UInt64.MAX // unit:
            ok = False
        else:
            var term = number * unit
            if total > UInt64.MAX - term:
                ok = False
            else:
                total += term
        number = 0
        digits = 0
        number_ok = True
    if not ok or digits != 0 or total < 1 or total > MAX_WINDOW_SECS:
        raise _bad(text)
    return total


def parse_holder(text: String) raises BadValue -> CordonHolder:
    """A holder name, as `--holder` takes it: 1 to 63 characters of
    `[a-z0-9._-]`."""
    try:
        return CordonHolder.new(text)
    except e:
        raise BadValue(String(e))


def _command() -> Command:
    """The command line of the verb, in the order the help lists the flags."""
    return (
        Command("js-agent cordon", "Keeps leases off this host for a window, then lets them back")
        .flag(
            Flag.string(
                "flags-file",
                "The agent's own flags file (the file `js-agent --flags-file` reads, such as /etc/js-agent/flags): the"
                " lease server, the certificate to trust, the host id and the host's certificate and key are taken"
                " from it, so the verb cordons the host the agent registers and presents what the agent presents."
                " The flags the file names may not be given beside it",
            )
            .value("PATH")
            .conflicts_with("server")
            .conflicts_with("ca-cert")
            .conflicts_with("host-id")
            .conflicts_with("host-id-from-facts")
            .conflicts_with("host-cert")
            .conflicts_with("host-key")
        )
        .flag(
            Flag.string(
                "server",
                "The lease server, such as `https://leases.example:7300`. Plain `http://` is accepted for a loopback"
                " host only. Required unless `--flags-file` names it",
            ).value("URL")
        )
        .flag(
            Flag.string("state-root", "Accepted and ignored, so a command line written for an earlier release still runs")
            .value("DIR")
            .hidden()
        )
        .flag(Flag.string("token-file", "Accepted and ignored, as `--state-root` is").value("PATH").hidden())
        .flag(
            Flag.string(
                "host-cert",
                "The host's own certificate, the file `--host-cert` of the agent's flags file names. With `--host-key`"
                " it is presented to the lease server, as the agent presents it: it is the only identity the verb"
                " has, so it is required here or in `--flags-file`. Both flags or neither",
            )
            .value("PATH")
            .requires("host-key")
        )
        .flag(
            Flag.string(
                "host-key",
                "The key of `--host-cert`, which must pass the agent's rule for it: owned by root or by the user"
                " running the verb, no access for others, not writable by its group. Both flags or neither",
            )
            .value("PATH")
            .requires("host-cert")
        )
        .flag(
            Flag.string(
                "ca-cert",
                "A PEM file with the certificate to trust for `https://`; only that is trusted then. Without it the"
                " public roots bundled in the program are",
            ).value("PATH")
        )
        .flag(
            Flag.string(
                "host-id",
                "The host to cordon. By default the id the agent registers under without `--host-id`: `h-` and 32 hex"
                " digits of a salted hash of the machine id",
            )
            .value("ID")
            .conflicts_with("host-id-from-facts")
        )
        .flag(
            Flag.string(
                "host-id-from-facts",
                "The host to cordon is the `host_id` of this facts file of hostkeeper's daemon"
                " (`/var/lib/hostkeeper/facts.json`), for an agent that registers with the same flag",
            ).value("PATH")
        )
        .flag(
            Flag.string(
                "for",
                "How long to keep the host cordoned, such as `90m`, `2h` or `1h30m` (units `s`, `m`, `h`, `d`)",
            )
            .value("DURATION")
            .required()
        )
        .flag(
            Flag.unsigned(
                "lease-secs",
                "The length of each cordon request in seconds, from 1 to 3600 (the server cuts a longer one). The"
                " cordon is renewed every third of it",
            )
            .value("N")
            .default("300")
        )
        .flag(
            Flag.string(
                "holder",
                "Who holds the cordon: 1 to 63 characters of `[a-z0-9._-]`, sent with every request. The cordon is"
                " renewed and lifted for this holder only, and a cordon of another holder is left as it is. By"
                " default a name made for this run, which the `cordoned` line prints",
            ).value("NAME")
        )
        .flag(
            Flag.switch(
                "take-over",
                "Takes the cordon in force over, whoever holds it, and holds and lifts it as the verb's own. Without"
                " it a cordon found is another holder's and is left as it is",
            )
        )
    )


def help_text() -> String:
    """The help of the verb: the flags, then `AFTER_HELP`."""
    return _command().help() + "\n" + String(AFTER_HELP) + "\n"


def visible_flag_names() -> List[String]:
    """The flags the help lists, as `--name`, in the order it lists them."""
    return [
        String("--flags-file"),
        String("--server"),
        String("--host-cert"),
        String("--host-key"),
        String("--ca-cert"),
        String("--host-id"),
        String("--host-id-from-facts"),
        String("--for"),
        String("--lease-secs"),
        String("--holder"),
        String("--take-over"),
    ]


def hidden_flag_names() -> List[String]:
    """The flags the verb accepts and the help does not list."""
    return [String("--state-root"), String("--token-file")]


def _optional(parsed: Parsed, name: String) raises CliError -> Optional[String]:
    """The string flag `--<name>` when it was given."""
    if parsed.given(name):
        return Optional[String](parsed.string(name))
    return None


def _args_of(parsed: Parsed) raises CliError -> Args:
    """The flags of a parsed command line, each through its reader."""
    var args = Args()
    args.flags_file = _optional(parsed, "flags-file")
    args.server = _optional(parsed, "server")
    args.state_root = _optional(parsed, "state-root")
    args.token_file = _optional(parsed, "token-file")
    args.host_cert = _optional(parsed, "host-cert")
    args.host_key = _optional(parsed, "host-key")
    args.ca_cert = _optional(parsed, "ca-cert")
    args.host_id = _optional(parsed, "host-id")
    args.host_id_from_facts = _optional(parsed, "host-id-from-facts")
    var window_text = parsed.string("for")
    var window_why = String()
    try:
        args.window_secs = parse_window(window_text)
    except e:
        window_why = e.reason.copy()
    if window_why:
        var refusal = parsed.value_error("for", window_why)
        raise refusal^
    args.lease_secs = parsed.unsigned("lease-secs")
    if args.lease_secs < 1 or args.lease_secs > MAX_CORDON_SECS:
        var why = String(args.lease_secs) + " is not in 1..=" + String(MAX_CORDON_SECS)
        var refusal = parsed.value_error("lease-secs", why)
        raise refusal^
    var holder = _optional(parsed, "holder")
    if holder:
        var holder_why = String()
        try:
            args.holder = Optional[CordonHolder](parse_holder(holder.value()))
        except e:
            holder_why = e.reason.copy()
        if holder_why:
            var refusal = parsed.value_error("holder", holder_why)
            raise refusal^
    args.take_over = parsed.switch("take-over")
    if not args.flags_file and not args.server:
        raise CliError(
            CliErrorKind.MISSING_REQUIRED,
            String("--server"),
            String(
                "error: the following required arguments were not provided:\n  --server <URL>\n\n"
                "For more information, try '--help'.\n"
            ),
            2,
        )
    return args^


def _names_server(flags: List[String]) -> Bool:
    """Whether `--server` or `--flags-file` is among `flags`."""
    for flag in flags:
        if flag == "--server" or flag == "--flags-file" or flag.startswith("--server=") or flag.startswith("--flags-file="):
            return True
    return False


def parse_args(flags: List[String]) raises Refusal -> Args:
    """The flags after the verb. The help is raised as a `Refusal` of the
    help; a refused command line as one with the text of the refusal."""
    try:
        return _args_of(_command().parse(flags))
    except e:
        if e.kind == CliErrorKind.HELP:
            raise Refusal(help_text(), True)
        var text = String(e.text.rstrip())
        var lead = String("the following required arguments were not provided:\n")
        if e.kind == CliErrorKind.MISSING_REQUIRED and not _names_server(flags):
            # clap lists `--server` first when the flags file that would name it is not given either.
            text = text.replace(lead, lead + "  --server <URL>\n")
        raise Refusal(text^, False)


struct Settings(Copyable, Movable):
    """Where the verb connects and as whom: the flags of the agent's flags
    file when `--flags-file` is given, otherwise the verb's own."""

    var server: String
    """The lease server."""
    var ca_cert: Optional[String]
    """The certificate to trust for `https://`."""
    var host_id: Optional[String]
    """`--host-id`."""
    var host_id_from_facts: Optional[String]
    """`--host-id-from-facts`."""
    var host_cert: Optional[String]
    """`--host-cert`."""
    var host_key: Optional[String]
    """`--host-key`."""

    def __init__(
        out self,
        var server: String,
        var ca_cert: Optional[String],
        var host_id: Optional[String],
        var host_id_from_facts: Optional[String],
        var host_cert: Optional[String],
        var host_key: Optional[String],
    ):
        """Settings of the given parts."""
        self.server = server^
        self.ca_cert = ca_cert^
        self.host_id = host_id^
        self.host_id_from_facts = host_id_from_facts^
        self.host_cert = host_cert^
        self.host_key = host_key^


def _session_command() -> Command:
    """The agent's command line with the three session flags the agent's
    parser leaves to the files that name them."""
    return (
        agent_command("")
        .flag(Flag.string("ca-cert", "The certificate to trust for https://").value("PATH"))
        .flag(Flag.string("host-cert", "The host's certificate").value("PATH").requires("host-key"))
        .flag(Flag.string("host-key", "The key of the host's certificate").value("PATH").requires("host-cert"))
    )


def _session_settings(words: List[String]) raises CliError -> Settings:
    """The settings the words of an agent flags file name."""
    var parsed = _session_command().parse(words)
    return Settings(
        parsed.string("server"),
        _optional(parsed, "ca-cert"),
        _optional(parsed, "host-id"),
        _optional(parsed, "host-id-from-facts"),
        _optional(parsed, "host-cert"),
        _optional(parsed, "host-key"),
    )


def settings[F: FileReader](args: Args, euid: UInt32, files: F) raises Refusal -> Settings:
    """The settings `args` name. With `--flags-file` the file is read as the
    agent reads it (by the user `euid`, through `files`); the text of a refusal
    names the file or the flag."""
    if not args.flags_file:
        return Settings(
            args.server.or_else(String()),
            args.ca_cert.copy(),
            args.host_id.copy(),
            args.host_id_from_facts.copy(),
            args.host_cert.copy(),
            args.host_key.copy(),
        )
    var words = List[String]()
    words.append(String("js-agent"))
    words.append(String("--flags-file"))
    words.append(args.flags_file.value().copy())
    var rest = List[String]()
    try:
        var expanded = expand_with(words, euid, files)
        for i in range(1, len(expanded)):
            rest.append(expanded[i].copy())
    except e:
        raise Refusal(String(e), False)
    try:
        return _session_settings(rest)
    except e:
        raise Refusal(String(e.text.rstrip()), False)


@fieldwise_init
struct Chosen(Copyable, Movable):
    """How the verb proves who it is, and the words that tell a person which."""

    var host_cert: String
    """The host's certificate file."""
    var host_key: String
    """The host's key file."""
    var said: String
    """What it sends, such as `the host certificate /path/host.crt`: a path
    and never a byte of a file."""


def login(settings: Settings) raises Refusal -> Chosen:
    """The host certificate and key the verb presents, which is what the agent
    presents; refused when there is none, here or in `--flags-file`."""
    if settings.host_cert and settings.host_key:
        var cert = settings.host_cert.value().copy()
        return Chosen(cert.copy(), settings.host_key.value().copy(), "the host certificate " + cert)
    raise Refusal(
        String("--host-cert and --host-key: required, here or in the --flags-file that names them"), False
    )
