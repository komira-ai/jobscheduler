# =============================================================================
# cordon.mojo: `js-agent cordon`: keeps leases off this host for a window, then
# lets them back.
#
# The port of crates/js-agent/src/cordon/mod.rs. `run` takes the verb's words
# (the program name and the verb first), reads the flags (`cordon_args`),
# settles the host id, the holder and the certificate the verb presents,
# connects through the `Connector` it is given, and runs the window
# (`cordon_hold`). Standard output gets one line per state change; standard
# error gets `js-agent cordon: <text>`, and, when the server did not accept the
# host certificate, a second line that says what was sent and for which host.
#
# Exit status: 0 the cordon was held to the end (or a stop) and lifted, or had
# lapsed; 1 a server or credential error; 2 a wrong flag or a file it names;
# 3 another holder's cordon was found and is left in place.
#
# Not ported: the process entry (`run_system`, the signal handling, the clock of
# a running process); `default_holder_name` is the pure part of it.
# =============================================================================

from hostkeeper_hook import CommandRunner

from js_agent_host.facts import Platform, host_id, machine_id
from js_agent_host.host_id import host_id_of
from js_agent_host.seams import FileReader
from js_client import JobError
from js_types import CordonHolder, HostId

from .cordon_args import Args, Refusal, Settings, login, parse_args, settings
from .cordon_hold import CREDENTIAL_ERROR, Pace, Plan, hold
from .own_host import HeldLease, HttpLease, RequestLimit

comptime VERB = "cordon"
"""The name of the verb."""

comptime EXIT_OK: Int = 0
"""Held to the end and lifted, or had lapsed."""

comptime EXIT_FAILED: Int = 1
"""A server or credential error."""

comptime EXIT_USAGE: Int = 2
"""A wrong flag or a file it names."""

comptime EXIT_OTHER_HOLDER: Int = 3
"""Another holder's cordon was found and is left in place."""


struct Connection(Copyable, Movable):
    """What the verb connects with: the server, the host's certificate and key
    (presented in TLS), the certificate to trust, and the host it asks for."""

    var server: String
    """The lease server."""
    var host_cert: String
    """The host's certificate file."""
    var host_key: String
    """The host's key file."""
    var ca_cert: Optional[String]
    """The certificate to trust, when one is named."""
    var host: String
    """The host to cordon."""

    def __init__(
        out self,
        var server: String,
        var host_cert: String,
        var host_key: String,
        var ca_cert: Optional[String],
        var host: String,
    ):
        """A connection of the given parts."""
        self.server = server^
        self.host_cert = host_cert^
        self.host_key = host_key^
        self.ca_cert = ca_cert^
        self.host = host^


trait Connector(Movable, Deinitable):
    """Makes the client of the lease server for a connection."""

    comptime Wire: HeldLease

    def connect(mut self, at: Connection) raises JobError -> Self.Wire:
        """The client for `at`; refused with the flag the client cannot use."""
        ...


struct SystemConnector(Connector, Copyable, Movable):
    """The connector of the program: the lease server over HTTP and TLS, with
    the agent's request limit."""

    comptime Wire = HttpLease

    def __init__(out self):
        """The connector of the program."""
        pass

    def connect(mut self, at: Connection) raises JobError -> HttpLease:
        """The client for `at`."""
        return HttpLease.connect(
            at.server, at.host_cert, at.host_key, at.ca_cert, at.host, RequestLimit.default()
        )


struct Host[C: Connector, P: Pace, R: CommandRunner, F: FileReader](Movable):
    """What the verb runs on: the platform, its programs and files, the
    connector, the pace of the window, the holder name made for the run, and
    the user the verb runs as."""

    var platform: Platform
    """The operating system the verb runs on."""
    var commands: Self.R
    """The programs it runs."""
    var files: Self.F
    """The files it reads."""
    var connector: Self.C
    """Makes the client of the lease server."""
    var pace: Self.P
    """Time and the stop request."""
    var default_holder: String
    """The holder name used when `--holder` is not given."""
    var euid: UInt32
    """The user the verb runs as."""

    def __init__(
        out self,
        var platform: Platform,
        var commands: Self.R,
        var files: Self.F,
        var connector: Self.C,
        var pace: Self.P,
        var default_holder: String,
        euid: UInt32,
    ):
        """A host of the given parts."""
        self.platform = platform^
        self.commands = commands^
        self.files = files^
        self.connector = connector^
        self.pace = pace^
        self.default_holder = default_holder^
        self.euid = euid


def default_holder_name(pid: UInt64, unix_ms: UInt64) -> String:
    """The holder name made for a run: `cordon-<pid>-<unix millis>`."""
    return "cordon-" + String(pid) + "-" + String(unix_ms)


def _refused_note(said: String, id: String, with_flags_file: Bool) -> String:
    """What was sent and for which host, and how to send what the agent
    presents when the verb was not given its flags file."""
    var sent = "it sent " + said + " for host " + id
    if with_flags_file:
        return sent^
    return sent + (
        "; to cordon with what the agent on this host presents, give the agent's flags file with --flags-file (such as"
        " /etc/js-agent/flags)"
    )


def _id_of[
    R: CommandRunner, F: FileReader
](
    given: Settings, euid: UInt32, platform: Platform, mut commands: R, files: F
) raises Refusal -> String:
    """The host to cordon: `--host-id`, the host id of the facts file, or the
    id derived from the machine id."""
    var named: Optional[String]
    try:
        named = host_id_of(given.host_id, given.host_id_from_facts, euid, files)
    except e:
        raise Refusal(String(e), False)
    var id = String()
    if named:
        id = named.value().copy()
    else:
        try:
            id = host_id(machine_id(platform, commands, files))
        except e:
            raise Refusal("cannot read the machine id (" + String(e) + "); pass --host-id", False)
    try:
        _ = HostId.new(id)
    except e:
        raise Refusal("--host-id: " + String(e), False)
    return id^


def _holder_of(args: Args, default_holder: String) raises Refusal -> CordonHolder:
    """`--holder`, or the name made for the run."""
    if args.holder:
        return args.holder.value().copy()
    try:
        return CordonHolder.new(default_holder)
    except e:
        raise Refusal("--holder: " + String(e), False)


def run[
    C: Connector, P: Pace, R: CommandRunner, F: FileReader
](args: List[String], mut out: String, mut err: String, mut host: Host[C, P, R, F]) -> Int:
    """Runs the verb on `args` (the program name and the verb first) on
    `host`; appends to `out` and `err`. The exit status: 0, 1, 2 or 3."""
    var flags = List[String]()
    for i in range(2, len(args)):
        flags.append(args[i].copy())
    var parsed: Args
    var given: Settings
    var id: String
    var holder: CordonHolder
    var wire: C.Wire
    var said: String
    try:
        parsed = parse_args(flags)
        given = settings(parsed, host.euid, host.files)
        id = _id_of(given, host.euid, host.platform, host.commands, host.files)
        holder = _holder_of(parsed, host.default_holder)
        var chosen = login(given)
        said = chosen.said.copy()
        try:
            wire = host.connector.connect(
                Connection(given.server.copy(), chosen.host_cert.copy(), chosen.host_key.copy(), given.ca_cert.copy(), id.copy())
            )
        except e:
            raise Refusal(e.message(), False)
    except early:
        if early.help:
            out += early.text
            return EXIT_OK
        err += "js-agent cordon: " + early.text + "\n"
        return EXIT_USAGE
    var plan = Plan(id.copy(), parsed.lease_secs, parsed.window_secs * 1000, holder^, parsed.take_over)
    var outcome = hold(wire, host.pace, plan, out)
    if outcome.is_done():
        return EXIT_OK
    if outcome.is_other_holder():
        err += (
            "js-agent cordon: host "
            + id
            + " is cordoned by another holder; it is left in place (--take-over takes it over)\n"
        )
        return EXIT_OTHER_HOLDER
    err += "js-agent cordon: " + outcome.text + "\n"
    if outcome.text.startswith(CREDENTIAL_ERROR):
        err += "js-agent cordon: " + _refused_note(said, id, Bool(parsed.flags_file)) + "\n"
    return EXIT_FAILED
