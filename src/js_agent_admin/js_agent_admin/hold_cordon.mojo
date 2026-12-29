# =============================================================================
# hold_cordon.mojo: the cordon of a held host.
#
# The port of crates/js-agent/src/hold_cordon.rs, with the reader of the hold
# file of crates/js-agent/src/lifecycle/hold.rs (`read_hold`; js_agent_core has
# none, and the writer of the file belongs to the step that drains the host).
# While the state root holds the hold file and it has not lapsed, the `Keeper`
# keeps the host cordoned through the lease server's own-host route:
#
# - it asks as soon as a hello has made the host known, and at once after each
#   hello (the route answers `unknown-host` until the server heard the hello);
# - it renews every `HOLD_RENEW_MS`, a third of the `HOLD_LEASE_SECS` it asks
#   for each time; a request that fails is asked again after `HOLD_RETRY_MS`
#   (or at the next hello, if that is sooner);
# - it names no holder, so a cordon in force is extended whoever placed it;
# - it lifts nothing: when the hold file is gone or has lapsed it stops
#   renewing and says so once.
#
# The hold file is looked at without following a link; it must be a regular
# file of the agent's user that group and others have no permission on. A file
# that breaks the rule is refused as a hold and still holds the host. Time is
# read from the clock the keeper is given (whole milliseconds), so a test moves
# it by hand; the lines the keeper has to say are returned to its caller.
# =============================================================================

from std.pathlib import Path

from clock import Clock, now_unix_ms
from libc.path_calls import FileKind, FileStat, lstat

from js_agent_host.text import debug_quoted, octal, rust_lines
from js_client import JobError

from .own_host import Cordoned, HttpLease, Lease, LeaseError, MAX_CORDON_SECS, RequestLimit

comptime HOLD_LEASE_SECS: UInt64 = MAX_CORDON_SECS
"""The length of the lease each cordon request asks for."""

comptime HOLD_RENEW_MS: UInt64 = HOLD_LEASE_SECS * 1000 // 3
"""How often the cordon is renewed: a third of its lease, in milliseconds."""

comptime HOLD_RETRY_MS: UInt64 = 15_000
"""How long after a failed request the cordon is asked for again."""

comptime HOLD_FILE = "hold"
"""The name of the hold file in the state root."""

comptime HOLD_TEMP_FILE = "hold.tmp"
"""The temporary file the hold file is written through."""

comptime HOLD_RESUME_FILE = "hold.resume"
"""The name the step that puts the host back renames the hold file to."""

comptime HOLD_EXPIRES = "expires_unix="
"""The key of the line that says when the hold lapses, in whole seconds since
the Unix epoch."""

comptime HOLD_TEXT = "js-agent starts no work on this host and keeps it cordoned while this file is here\n"
"""The text the writer puts in the hold file, for a person who finds it."""

comptime _FORBIDDEN_MODE = 0o077


struct Hold(Copyable, Movable):
    """What the state root says of the hold: none, held, lapsed (at an expiry)
    or refused (a file is there that breaks the rule of its form)."""

    comptime _ABSENT: Int = 0
    comptime _HELD: Int = 1
    comptime _LAPSED: Int = 2
    comptime _REFUSED: Int = 3

    var _kind: Int
    var at: UInt64
    """The expiry of a lapsed hold, in seconds since the Unix epoch."""
    var reason: String
    """Why a refused hold file is refused."""

    def __init__(out self, kind: Int, at: UInt64, var reason: String):
        """A hold of `kind`."""
        self._kind = kind
        self.at = at
        self.reason = reason^

    def is_absent(self) -> Bool:
        """Whether there is no hold file: the host is not held."""
        return self._kind == Self._ABSENT

    def is_held(self) -> Bool:
        """Whether the hold file is there and of its form."""
        return self._kind == Self._HELD

    def is_lapsed(self) -> Bool:
        """Whether the hold file names an expiry that is not after now."""
        return self._kind == Self._LAPSED

    def is_refused(self) -> Bool:
        """Whether a file is there that breaks the rule of its form."""
        return self._kind == Self._REFUSED

    def holds(self) -> Bool:
        """Whether the host is held: a hold file is there that has not
        lapsed, refused or not."""
        return self._kind == Self._HELD or self._kind == Self._REFUSED

    def why(self) -> Optional[String]:
        """Why a start is refused while the host is held; none when it is
        not held."""
        if self._kind == Self._HELD:
            return Optional[String](String("this host is held (its hold file is there)"))
        if self._kind == Self._REFUSED:
            return Optional[String](
                "this host is held: its hold file is refused (" + self.reason + ") and holds it until it is removed"
            )
        return None


def _number(text: String) -> Optional[UInt64]:
    """The whole number `text` is as Rust's `u64::from_str` reads it: digits
    with an optional leading `+`, in range."""
    var bytes = text.as_bytes()
    var start = 1 if len(bytes) > 1 and bytes[0] == UInt8(ord("+")) else 0
    if start >= len(bytes):
        return None
    var n: UInt64 = 0
    for i in range(start, len(bytes)):
        var b = bytes[i]
        if b < UInt8(48) or b > UInt8(57):
            return None
        var d = UInt64(Int(b) - 48)
        if n > (UInt64.MAX - d) // 10:
            return None
        n = n * 10 + d
    return Optional[UInt64](n)


def _expiry(path: String) -> Optional[UInt64]:
    """The expiry the hold file at `path` names; none when its text cannot be
    read, has no such line, or the line's value is not a whole number."""
    var text: String
    try:
        text = Path(path).read_text()
    except:
        return None
    for line in rust_lines(text):
        if line.startswith(String(HOLD_EXPIRES)):
            return _number(String(line[byte = String(HOLD_EXPIRES).byte_length() :]))
    return None


def read_hold(dir: String, owner: UInt32, now_unix: UInt64) -> Hold:
    """The hold of the state root `dir`, whose files belong to the user
    `owner`, at the time `now_unix` (whole seconds since the Unix epoch): the
    hold file looked at without following a link, and, when it is of its form,
    the expiry it names read."""
    var path = dir + "/" + String(HOLD_FILE)
    var found: Optional[FileStat]
    try:
        found = lstat(path)
    except e:
        return Hold(Hold._REFUSED, 0, "it cannot be looked at: " + String(e))
    if not found:
        return Hold(Hold._ABSENT, 0, String())
    var facts = found.value()
    if facts.kind != FileKind.REGULAR:
        return Hold(Hold._REFUSED, 0, String("it is not a regular file (a link is not accepted)"))
    if facts.uid != owner:
        return Hold(
            Hold._REFUSED,
            0,
            "it is owned by user " + String(Int(facts.uid)) + ", not by the user running the agent (" + String(Int(owner)) + ")",
        )
    var mode = facts.mode & 0o7777
    if mode & _FORBIDDEN_MODE != 0:
        return Hold(Hold._REFUSED, 0, "group or others have permission on it (mode " + octal(mode, 4) + ")")
    var at = _expiry(path)
    if at and at.value() <= now_unix:
        return Hold(Hold._LAPSED, at.value(), String())
    return Hold(Hold._HELD, 0, String())


@fieldwise_init
struct ConnectFailed(Copyable, Movable, Writable):
    """A connection that could not be made: what the client could not use."""

    var text: String
    """The client's own words."""

    def write_to(self, mut writer: Some[Writer]):
        """Writes the text."""
        writer.write(self.text)


trait HoldConnector(Movable, Deinitable):
    """Makes the client of the lease server for the keeper."""

    comptime Wire: Lease

    def connect(mut self) raises ConnectFailed -> Self.Wire:
        """A client of the lease server; the text of what it could not use
        when there is none."""
        ...


struct HttpHoldConnector(HoldConnector, Copyable, Movable):
    """The connector of the daemon: the lease server over HTTP and TLS,
    presenting the host's certificate, with the agent's request limit."""

    comptime Wire = HttpLease

    var _server: String
    var _host_cert: String
    var _host_key: String
    var _ca_cert: Optional[String]
    var _host: String

    def __init__(
        out self,
        server: String,
        host_cert: String,
        host_key: String,
        var ca_cert: Optional[String],
        host: String,
    ):
        """A connector to `server` for `host` with the certificate and key
        named, trusting `ca_cert` when one is given."""
        self._server = server.copy()
        self._host_cert = host_cert.copy()
        self._host_key = host_key.copy()
        self._ca_cert = ca_cert^
        self._host = host.copy()

    def connect(mut self) raises ConnectFailed -> HttpLease:
        """The client; the client's own text when a flag or file it would use
        cannot be used."""
        try:
            return HttpLease.connect(
                self._server, self._host_cert, self._host_key, self._ca_cert, self._host, RequestLimit.default()
            )
        except e:
            raise ConnectFailed(e.message())


@fieldwise_init
struct _Failed(Copyable, Movable, Writable):
    """Why a cordon request failed."""

    var text: String

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct Keeper[C: HoldConnector, K: Clock](Movable):
    """Keeps a held host cordoned. Its `step` is called between two exchanges
    with the server, with whether a hello was accepted since the last step."""

    var _state_dir: String
    var _owner: UInt32
    var _host: String
    var _connector: Self.C
    var _clock: Self.K
    var _lease: Optional[Self.C.Wire]
    var _heard: Bool
    var _due_ms: Optional[UInt64]
    var _holding: Bool
    var _placed: Bool
    var _told: Optional[String]

    def __init__(out self, var state_dir: String, owner: UInt32, var host: String, var connector: Self.C, var clock: Self.K):
        """A keeper of `host` whose state root is `state_dir`, whose files
        belong to `owner`."""
        self._state_dir = state_dir^
        self._owner = owner
        self._host = host^
        self._connector = connector^
        self._clock = clock^
        self._lease = None
        self._heard = False
        self._due_ms = None
        self._holding = False
        self._placed = False
        self._told = None

    def step(mut self, hello: Bool) -> List[String]:
        """The lines to log for this step, after asking the server to keep the
        host cordoned when the host is held and the ask is due."""
        if hello:
            self._heard = True
            self._due_ms = None
        var found = read_hold(self._state_dir, self._owner, UInt64(max(now_unix_ms(), Int64(0))) // 1000)
        var lines = List[String]()
        var why = found.why()
        if not why:
            if self._holding:
                self._holding = False
                if found.is_lapsed():
                    lines.append(
                        "hold: the hold file lapsed at "
                        + String(found.at)
                        + " (expires_unix): the cordon of this host is no longer renewed"
                    )
                else:
                    lines.append("hold: the hold file is gone: the cordon of this host is no longer renewed")
            self._due_ms = None
            self._placed = False
            self._told = None
            return lines^
        if not self._holding:
            self._holding = True
            lines.append("hold: " + why.value() + ": it starts no work and keeps itself cordoned")
        var now = self._clock.now_ns() // 1_000_000
        if self._heard and (not self._due_ms or now >= self._due_ms.value()):
            var line = self._ask(now)
            if line:
                lines.append(line.value().copy())
        return lines^

    def _ask(mut self, now: UInt64) -> Optional[String]:
        """Asks for the cordon and says what came of it, when it is news."""
        try:
            var cordoned = self._cordon()
            self._due_ms = Optional[UInt64](now + HOLD_RENEW_MS)
            self._told = None
            var was_placed = self._placed
            self._placed = True
            if was_placed and cordoned.already_cordoned:
                return None
            var left: UInt64 = 0
            if cordoned.host.cordon and cordoned.host.cordon.value().expires_in_ms:
                left = cordoned.host.cordon.value().expires_in_ms.value()
            return Optional[String]("hold: cordoned host=" + self._host + " expires_in_ms=" + String(left))
        except why:
            self._due_ms = Optional[UInt64](now + HOLD_RETRY_MS)
            self._placed = False
            var line = (
                "hold: cannot cordon host " + self._host + ": " + why.text + "; asked again in 15s or at the next hello"
            )
            if self._told and self._told.value() == line:
                return None
            self._told = Optional[String](line.copy())
            return Optional[String](line^)

    def _cordon(mut self) raises _Failed -> Cordoned:
        """One cordon request on the connection kept, or on a new one; the
        connection is kept when the answer is for this host or the server has
        not heard the host, and dropped otherwise."""
        var lease: Self.C.Wire
        if self._lease:
            lease = self._lease.take()
        else:
            try:
                lease = self._connector.connect()
            except e:
                raise _Failed(e.text.copy())
        var answer: Cordoned
        try:
            answer = lease.cordon(HOLD_LEASE_SECS)
        except e:
            if e.is_unknown_host():
                self._lease = Optional[Self.C.Wire](lease^)
            raise _Failed(String(e))
        if answer.host.id != self._host:
            raise _Failed("the reply names host " + debug_quoted(answer.host.id))
        self._lease = Optional[Self.C.Wire](lease^)
        return answer^
