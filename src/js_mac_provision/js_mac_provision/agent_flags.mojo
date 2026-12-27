# =============================================================================
# agent_flags.mojo: the pf policy that the macOS agent's flags file gives: what `apply` loads.
#
# The port of `crates/js-mac-provision/src/agent_flags.rs`. A Mac's agent reads its host's own flags from a file
# (`js-agent --flags-file /etc/js-agent/flags`, one argument per line, such as `--native-pf-uid-start=600`). Its
# `--native-network` and `--native-pf-*` flags name the anchor the agent checks before it runs a job with the
# network on. `read` takes the same flags from the same file, so that the anchor the LaunchDaemon loads is the one
# the agent checks, and a configuration package that changes the file changes both:
#
# - the file is trusted as the agent trusts it: a regular file (a link is followed), owned by root or by the user
#   running this program, not writable by group or others, at most `MAX_BYTES` of UTF-8;
# - a line is one argument with its surrounding whitespace trimmed, and a flag and its value are one line,
#   `--flag=value`. Only the flags named here are read; every other line is the agent's (comments and empty lines
#   included) and is skipped;
# - `--native-network` (`off` when absent; `off`, `loopback`, `on` or `open`) decides: with any value but `on`
#   there is no anchor to load (`AgentPf.OFF`), and a pf flag beside it is refused, as the agent refuses it;
# - with `on`, `--native-pf-uid-start` and `--native-pf-uid-count` are required, each `--native-pf-endpoint` is an
#   endpoint, and `--native-pf-anchor`, `--native-pf-state-dir` and `--native-pfctl` take the agent's defaults when
#   absent; the two paths are absolute;
# - a flag read here other than `--native-pf-endpoint` may be given once.
#
# A file that is not there is `AgentPf.NO_FILE`: a host whose configuration package has not arrived yet.
#
# Differences from the Rust code:
# - the Rust `facts` closure is the trait `FactsSource`, with `SystemFacts` the one `read_system` gives;
# - `read_system` opens the file once, follows a link, takes its facts with `libc.file_calls.fstat` on that
#   descriptor and reads at most `MAX_BYTES + 1` bytes from it (komira's `Supervisor.read_available` reads a
#   descriptor); a file that is not regular is opened with `O_NONBLOCK` and never read, so a named pipe is not
#   waited on;
# - the enums with payloads (`AgentPf`, `FlagFault`, `FlagsError`) are structs with a `kind`.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fstat
from libc.path_calls import FileKind
from libc.sys_error import SysError
from supervisor import Supervisor

from ._text import debug_str, find_byte, is_utf8, lines_of, octal4, parse_unsigned, slice_of, trim
from .io_error import IoError
from .pfctl import SYSTEM_PFCTL
from .policy import AnchorName, Endpoint, PolicyError, UidRange

# The anchor when none is named: a child of `com.apple`, which the stock `/etc/pf.conf` evaluates with
# `anchor "com.apple/*"`, so no edit of the main ruleset is needed.
comptime DEFAULT_ANCHOR = "com.apple/com.komira.js.pool"
# The state directory when none is named.
comptime DEFAULT_STATE_DIR = "/var/db/com.komira.js-pf"
# The most bytes a flags file may hold, as the agent allows.
comptime MAX_BYTES: Int = 64 * 1024

# The agent's network ceiling.
comptime NETWORK = "--native-network"
# The `pfctl` the agent runs.
comptime PFCTL = "--native-pfctl"
# The anchor the agent checks.
comptime ANCHOR = "--native-pf-anchor"
# The state directory of the anchor the agent checks.
comptime STATE_DIR = "--native-pf-state-dir"
# The first uid of the pool.
comptime UID_START = "--native-pf-uid-start"
# How many uids the pool holds.
comptime UID_COUNT = "--native-pf-uid-count"
# An endpoint the pool may reach; the one flag that may be repeated.
comptime ENDPOINT = "--native-pf-endpoint"


def _flags() -> List[String]:
    """Every flag read here: the network ceiling first, then the pf flags."""
    var out = List[String]()
    out.append(NETWORK)
    out.append(PFCTL)
    out.append(ANCHOR)
    out.append(STATE_DIR)
    out.append(UID_START)
    out.append(UID_COUNT)
    out.append(ENDPOINT)
    return out^


struct FileFacts(Copyable, Movable, Equatable):
    """What is known of a flags file: the facts `read` judges it by: whether it is a `regular` file after following
    links, its permission bits (`mode`), its owner (`uid`) and its content (`bytes`), at most `MAX_BYTES` and one
    byte more when the file is larger; empty when it is not a regular file."""

    var regular: Bool
    var mode: Int
    var uid: UInt32
    var bytes: List[UInt8]

    def __init__(out self, regular: Bool, mode: Int, uid: UInt32, var bytes: List[UInt8]):
        self.regular = regular
        self.mode = mode
        self.uid = uid
        self.bytes = bytes^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.regular == other.regular
            and self.mode == other.mode
            and self.uid == other.uid
            and self.bytes == other.bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Policy(Copyable, Movable, Equatable):
    """The anchor the agent's flags name: the `pfctl` program (`--native-pfctl`, or `/sbin/pfctl`), the `anchor`
    (`--native-pf-anchor`, or the default one), the `state_dir` (`--native-pf-state-dir`, or the default), the
    `uids` (`--native-pf-uid-start` and `--native-pf-uid-count`) and each `--native-pf-endpoint`, in the file's
    order."""

    var pfctl: String
    var anchor: AnchorName
    var state_dir: String
    var uids: UidRange
    var endpoints: List[Endpoint]

    def __init__(
        out self,
        var pfctl: String,
        var anchor: AnchorName,
        var state_dir: String,
        var uids: UidRange,
        var endpoints: List[Endpoint],
    ):
        self.pfctl = pfctl^
        self.anchor = anchor^
        self.state_dir = state_dir^
        self.uids = uids^
        self.endpoints = endpoints^

    def __eq__(self, other: Self) -> Bool:
        if (
            self.pfctl != other.pfctl
            or self.anchor != other.anchor
            or self.state_dir != other.state_dir
            or self.uids != other.uids
            or len(self.endpoints) != len(other.endpoints)
        ):
            return False
        for i in range(len(self.endpoints)):
            if self.endpoints[i] != other.endpoints[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct AgentPf(Copyable, Movable, Equatable):
    """What the flags file says of the anchor: `NO_FILE` (there is no flags file), `OFF` (the network ceiling,
    `network`, is not `on`: the agent checks no anchor) or `ON` (the ceiling is `on`, and the agent checks the
    `policy`)."""

    # There is no flags file.
    comptime NO_FILE: UInt8 = 0
    # The network ceiling is not `on`.
    comptime OFF: UInt8 = 1
    # The network ceiling is `on`.
    comptime ON: UInt8 = 2

    var kind: UInt8
    var network: String
    var policy: Optional[Policy]

    def __init__(out self, kind: UInt8, var network: String, var policy: Optional[Policy]):
        """Internal: build a value from its raw parts. Use `no_file`, `off` or `on`."""
        self.kind = kind
        self.network = network^
        self.policy = policy^

    @staticmethod
    def no_file() -> Self:
        """There is no flags file."""
        return Self(Self.NO_FILE, String(), Optional[Policy]())

    @staticmethod
    def off(var network: String) -> Self:
        """The ceiling is `network` (`off` when the file gives none)."""
        return Self(Self.OFF, network^, Optional[Policy]())

    @staticmethod
    def on(var policy: Policy) -> Self:
        """The ceiling is `on` and the agent checks `policy`."""
        return Self(Self.ON, String("on"), Optional[Policy](policy^))

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind or self.network != other.network:
            return False
        if Bool(self.policy) != Bool(other.policy):
            return False
        return not Bool(self.policy) or self.policy.value() == other.policy.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct FlagFault(Copyable, Movable, Equatable, Writable):
    """Why a flag of the file was refused. `kind` names the variant; `text` is the value a variant names, and
    `policy` the refusal of the `POLICY` variant."""

    # The flag was given more than once.
    comptime REPEATED: UInt8 = 0
    # The flag's line has no `=value`.
    comptime NO_VALUE: UInt8 = 1
    # `--native-network` is not one of the agent's ceilings (`text`).
    comptime NETWORK: UInt8 = 2
    # A pf flag beside a network ceiling that is not `on`.
    comptime NEEDS_ON: UInt8 = 3
    # A pf flag that `on` requires is absent.
    comptime MISSING: UInt8 = 4
    # A uid flag that is not a whole number (`text`).
    comptime NOT_A_NUMBER: UInt8 = 5
    # A path that is not absolute (`text`).
    comptime RELATIVE: UInt8 = 6
    # The provisioner refuses the value (`policy`).
    comptime POLICY: UInt8 = 7

    var kind: UInt8
    var text: String
    var policy: Optional[PolicyError]

    def __init__(out self, kind: UInt8, var text: String, var policy: Optional[PolicyError]):
        """Internal: build a value from its raw parts. Use the constructors named for the variants."""
        self.kind = kind
        self.text = text^
        self.policy = policy^

    @staticmethod
    def repeated() -> Self:
        """The flag was given more than once."""
        return Self(Self.REPEATED, String(), Optional[PolicyError]())

    @staticmethod
    def no_value() -> Self:
        """The flag's line has no value."""
        return Self(Self.NO_VALUE, String(), Optional[PolicyError]())

    @staticmethod
    def network(var value: String) -> Self:
        """`value` is not a network ceiling."""
        return Self(Self.NETWORK, value^, Optional[PolicyError]())

    @staticmethod
    def needs_on() -> Self:
        """The flag needs `--native-network=on`."""
        return Self(Self.NEEDS_ON, String(), Optional[PolicyError]())

    @staticmethod
    def missing() -> Self:
        """The flag is required with `--native-network=on`."""
        return Self(Self.MISSING, String(), Optional[PolicyError]())

    @staticmethod
    def not_a_number(var value: String) -> Self:
        """`value` is not a whole number."""
        return Self(Self.NOT_A_NUMBER, value^, Optional[PolicyError]())

    @staticmethod
    def relative(var path: String) -> Self:
        """`path` is not an absolute path."""
        return Self(Self.RELATIVE, path^, Optional[PolicyError]())

    @staticmethod
    def of_policy(var why: PolicyError) -> Self:
        """The provisioner refuses the value, for the reason `why`."""
        return Self(Self.POLICY, String(), Optional[PolicyError](why^))

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind or self.text != other.text:
            return False
        if Bool(self.policy) != Bool(other.policy):
            return False
        return not Bool(self.policy) or self.policy.value() == other.policy.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message of the variant."""
        if self.kind == Self.REPEATED:
            writer.write("given more than once")
        elif self.kind == Self.NO_VALUE:
            writer.write("has no value: the line must be the flag, = and the value")
        elif self.kind == Self.NETWORK:
            writer.write(debug_str(self.text), " is not one of off, loopback, on, open")
        elif self.kind == Self.NEEDS_ON:
            writer.write("needs --native-network on")
        elif self.kind == Self.MISSING:
            writer.write("required with --native-network on")
        elif self.kind == Self.NOT_A_NUMBER:
            writer.write(debug_str(self.text), " is not a whole number")
        elif self.kind == Self.RELATIVE:
            writer.write(self.text, " is not an absolute path")
        else:
            writer.write(self.policy.value())


struct FlagsError(Copyable, Movable, Writable):
    """Why a flags file was refused. `kind` names the variant; the other fields hold what that variant carries."""

    # The file is there and cannot be read (`path`, `source`).
    comptime UNREADABLE: UInt8 = 0
    # The file, after following links, is not a regular file (`path`).
    comptime NOT_REGULAR: UInt8 = 1
    # Group or others can write the file (`path`, `mode`).
    comptime WRITABLE: UInt8 = 2
    # The file belongs to neither root nor the user running this program (`path`, `uid`).
    comptime OWNER: UInt8 = 3
    # The file is larger than `MAX_BYTES` (`path`).
    comptime TOO_LARGE: UInt8 = 4
    # The file is not UTF-8 (`path`).
    comptime NOT_UTF8: UInt8 = 5
    # A flag of the file was refused (`path`, `flag`, `fault`).
    comptime FLAG: UInt8 = 6

    var kind: UInt8
    var path: String
    var source: IoError
    var mode: Int
    var uid: UInt32
    var flag: String
    var fault: FlagFault

    def __init__(out self, kind: UInt8, var path: String):
        """Internal: a value of `kind` for the file at `path`, with every other field empty."""
        self.kind = kind
        self.path = path^
        self.source = IoError(IoError.OTHER, String())
        self.mode = 0
        self.uid = 0
        self.flag = String()
        self.fault = FlagFault.repeated()

    @staticmethod
    def unreadable(var path: String, var source: IoError) -> Self:
        """The file at `path` cannot be read."""
        var e = Self(Self.UNREADABLE, path^)
        e.source = source^
        return e^

    @staticmethod
    def not_regular(var path: String) -> Self:
        """The file at `path` is not a regular file."""
        return Self(Self.NOT_REGULAR, path^)

    @staticmethod
    def writable(var path: String, mode: Int) -> Self:
        """The file at `path` has the permission bits `mode`, which let group or others write it."""
        var e = Self(Self.WRITABLE, path^)
        e.mode = mode
        return e^

    @staticmethod
    def owner(var path: String, uid: UInt32) -> Self:
        """The file at `path` belongs to user `uid`."""
        var e = Self(Self.OWNER, path^)
        e.uid = uid
        return e^

    @staticmethod
    def too_large(var path: String) -> Self:
        """The file at `path` is larger than `MAX_BYTES`."""
        return Self(Self.TOO_LARGE, path^)

    @staticmethod
    def not_utf8(var path: String) -> Self:
        """The file at `path` is not UTF-8 text."""
        return Self(Self.NOT_UTF8, path^)

    @staticmethod
    def of_flag(var path: String, var flag: String, var fault: FlagFault) -> Self:
        """The `flag` of the file at `path` was refused, for `fault`."""
        var e = Self(Self.FLAG, path^)
        e.flag = flag^
        e.fault = fault^
        return e^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message of the variant."""
        if self.kind == Self.UNREADABLE:
            writer.write(self.path, ": cannot be read: ", self.source)
        elif self.kind == Self.NOT_REGULAR:
            writer.write(self.path, ": not a regular file")
        elif self.kind == Self.WRITABLE:
            writer.write(self.path, ": writable by group or others (mode ", octal4(self.mode), ")")
        elif self.kind == Self.OWNER:
            writer.write(
                self.path, ": owned by user ", self.uid, ", not by root or the user running this program"
            )
        elif self.kind == Self.TOO_LARGE:
            writer.write(self.path, ": larger than ", MAX_BYTES, " bytes")
        elif self.kind == Self.NOT_UTF8:
            writer.write(self.path, ": not UTF-8 text")
        else:
            writer.write(self.path, ": ", self.flag, ": ", self.fault)


trait FactsSource:
    """Looks at a flags file: what `read` judges it by."""

    def facts(self, path: String) raises IoError -> FileFacts:
        """The facts of the file at `path`. Raises `IoError` (`NOT_FOUND` for a file that is not there)."""
        ...


struct SystemFacts(Copyable, Movable, FactsSource):
    """The facts of a file on this machine: `read_system`."""

    def __init__(out self):
        pass

    def facts(self, path: String) raises IoError -> FileFacts:
        """The facts of the file at `path`, as `read_system` reads them."""
        return read_system(path)


def read_system(path: String) raises IoError -> FileFacts:
    """Reads the facts of the file at `path` from the system. A link is followed; a file that is not regular is not
    read, so a named pipe is not waited on. Raises `IoError` when the file cannot be opened or looked at."""
    try:
        var fd = openat(at_cwd(), path, OpenFlags.READ_ONLY | OpenFlags.NONBLOCK)
        var stat = fstat(fd.raw())
        var regular = stat.kind == FileKind.REGULAR
        var bytes = List[UInt8]()
        if regular:
            var reader = Supervisor()
            while len(bytes) <= MAX_BYTES:
                var chunk = reader.read_available(fd.raw())
                if chunk.text.byte_length() == 0:
                    break
                bytes.extend(chunk.text.as_bytes())
            if len(bytes) > MAX_BYTES + 1:
                bytes.resize(MAX_BYTES + 1, 0)
        return FileFacts(regular, stat.mode & 0o7777, stat.uid, bytes^)
    except e:
        raise IoError.of_sys(e)


def _absolute(path: String) -> Bool:
    return path.startswith("/")


struct _Refused(Copyable, Movable, Writable):
    """A flag and why it was refused."""

    var flag: String
    var fault: FlagFault

    def __init__(out self, var flag: String, var fault: FlagFault):
        self.flag = flag^
        self.fault = fault^

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.flag, ": ", self.fault)


struct _Given(Movable):
    """The lines of a flags file that name a flag read here, in file order: the flag and its value."""

    var flags: List[String]
    var values: List[String]

    def __init__(out self):
        self.flags = List[String]()
        self.values = List[String]()

    def has(self, flag: String) -> Bool:
        for i in range(len(self.flags)):
            if self.flags[i] == flag:
                return True
        return False

    def of(self, flag: String) -> List[String]:
        var out = List[String]()
        for i in range(len(self.flags)):
            if self.flags[i] == flag:
                out.append(self.values[i])
        return out^

    def one(self, flag: String) raises _Refused -> Optional[String]:
        """The one value of `flag`, none when it is not given; raises `REPEATED` when it is given more than once."""
        var values = self.of(flag)
        if len(values) == 0:
            return None
        if len(values) > 1:
            raise _Refused(flag, FlagFault.repeated())
        return Optional[String](values[0])


def _given_of(text: String) raises _Refused -> _Given:
    """The flags of the file's `text` that are read here."""
    var given = _Given()
    var known = _flags()
    var rows = lines_of(text)
    for i in range(len(rows)):
        var line = trim(rows[i])
        var eq = find_byte(line, 61)
        var name = line if eq < 0 else slice_of(line, 0, eq)
        var found = False
        for k in range(len(known)):
            if known[k] == name:
                found = True
        if not found:
            continue
        if eq < 0:
            raise _Refused(name, FlagFault.no_value())
        given.flags.append(name)
        given.values.append(slice_of(line, eq + 1, line.byte_length()))
    return given^


def _number(given: _Given, flag: String) raises _Refused -> UInt32:
    var text = given.one(flag)
    if not text:
        raise _Refused(flag, FlagFault.missing())
    var value = parse_unsigned(text.value(), 4294967295)
    if not value:
        raise _Refused(flag, FlagFault.not_a_number(text.value()))
    return UInt32(value.value())


def _path(given: _Given, flag: String, default: String) raises _Refused -> String:
    var chosen = given.one(flag)
    var path = chosen.value() if chosen else default
    if _absolute(path):
        return path
    raise _Refused(flag, FlagFault.relative(path))


def _pf_of(text: String) raises _Refused -> AgentPf:
    """The anchor of a flags file's text."""
    var given = _given_of(text)
    var chosen = given.one(NETWORK)
    var network = chosen.value() if chosen else String("off")
    if network != "on":
        if network != "off" and network != "loopback" and network != "open":
            raise _Refused(NETWORK, FlagFault.network(network))
        var known = _flags()
        for k in range(1, len(known)):
            if given.has(known[k]):
                raise _Refused(known[k], FlagFault.needs_on())
        return AgentPf.off(network^)
    var start = _number(given, UID_START)
    var count = _number(given, UID_COUNT)
    var uids = UidRange(0, 0)
    try:
        uids = UidRange.new(start, count)
    except e:
        raise _Refused(UID_START, FlagFault.of_policy(e^))
    var anchor_name = given.one(ANCHOR)
    var anchor = AnchorName(String())
    try:
        anchor = AnchorName.new(anchor_name.value() if anchor_name else String(DEFAULT_ANCHOR))
    except e:
        raise _Refused(ANCHOR, FlagFault.of_policy(e^))
    var endpoints = List[Endpoint]()
    var listed = given.of(ENDPOINT)
    for i in range(len(listed)):
        try:
            endpoints.append(Endpoint.parse(listed[i]))
        except e:
            raise _Refused(ENDPOINT, FlagFault.of_policy(e^))
    var pfctl = _path(given, PFCTL, String(SYSTEM_PFCTL))
    var state_dir = _path(given, STATE_DIR, String(DEFAULT_STATE_DIR))
    return AgentPf.on(Policy(pfctl^, anchor^, state_dir^, uids^, endpoints^))


def read[F: FactsSource](path: String, euid: UInt32, facts: F) raises FlagsError -> AgentPf:
    """What the flags file at `path` says of the anchor. `euid` is the user the file may belong to besides root;
    `facts` looks at the file (`SystemFacts` on a machine).

    Raises `FlagsError`: the file is there and cannot be read, is not a regular file, is writable by group or
    others, belongs to another user, is too large or not UTF-8, or a flag read here is refused (see the module's
    rules)."""
    var found = FileFacts(False, 0, 0, List[UInt8]())
    try:
        found = facts.facts(path)
    except why:
        if why.is_not_found():
            return AgentPf.no_file()
        raise FlagsError.unreadable(path, why^)
    if not found.regular:
        raise FlagsError.not_regular(path)
    if found.mode & 0o022 != 0:
        raise FlagsError.writable(path, found.mode)
    if found.uid != euid and found.uid != 0:
        raise FlagsError.owner(path, found.uid)
    if len(found.bytes) > MAX_BYTES:
        raise FlagsError.too_large(path)
    if not is_utf8(Span(found.bytes)):
        raise FlagsError.not_utf8(path)
    var text = String(unsafe_from_utf8=Span(found.bytes))
    try:
        return _pf_of(text)
    except refused:
        raise FlagsError.of_flag(path, refused.flag, refused.fault.copy())
