# =============================================================================
# cordon_hold.mojo: the window of `js-agent cordon`: cordon, renew, watch for
# idle, lift.
#
# The port of crates/js-agent/src/cordon/hold.rs. Everything outside the
# program (the server, time, the stop request, standard output) is given, so
# the whole of it runs in a test with no wait. Every call names the holder of
# the verb, so the server says whose the cordon is: the first call places the
# cordon, or finds another holder's and leaves it (`kept ...
# reason=already_cordoned`; with a take-over the cordon in force becomes the
# verb's). A renewal that finds another holder's cordon says `kept ...
# reason=taken_over`; one that places the cordon again says `cordoned` again.
# The lift names the holder too, so it ends only the verb's own cordon.
#
# Differences from Rust: times are whole milliseconds (`UInt64`).
# =============================================================================

from js_agent_core.drive import Wake
from js_types import CordonHolder

from .own_host import Cordoned, HeldLease, HostReading, LeaseError, Uncordoned

comptime IDLE_POLL_MS: UInt64 = 5000
"""How often the verb reads the host until it has read it idle."""

comptime CREDENTIAL_ERROR = "credential error: "
"""The start of the message of a refused host certificate."""

comptime _ALREADY = "already_cordoned"
comptime _TAKEN_OVER = "taken_over"


trait Pace(Movable, Deinitable):
    """Time and waiting, given to the window so a test moves time by hand."""

    def now_ms(self) -> UInt64:
        """The time now, in milliseconds from any fixed start."""
        ...

    def wait(mut self, ms: UInt64) -> Wake:
        """Waits `ms` milliseconds, or until the process is asked to stop."""
        ...


struct Plan(Copyable, Movable):
    """What the window does."""

    var host: String
    """The host to cordon."""
    var lease_secs: UInt64
    """The length of each cordon request."""
    var window_ms: UInt64
    """How long the host stays cordoned."""
    var holder: CordonHolder
    """Who holds the cordon."""
    var take_over: Bool
    """Whether the first call takes a cordon in force over."""

    def __init__(out self, var host: String, lease_secs: UInt64, window_ms: UInt64, var holder: CordonHolder, take_over: Bool):
        """A plan of the given parts."""
        self.host = host^
        self.lease_secs = lease_secs
        self.window_ms = window_ms
        self.holder = holder^
        self.take_over = take_over


struct Outcome(Copyable, Movable):
    """How the window ended: the cordon held and lifted, another holder's
    cordon left in place, or a failure with its message."""

    comptime _DONE: Int = 0
    comptime _OTHER: Int = 1
    comptime _FAILED: Int = 2

    var _kind: Int
    var text: String
    """The message of a failure; empty otherwise."""

    def __init__(out self, kind: Int, var text: String):
        """An outcome of `kind` with `text`."""
        self._kind = kind
        self.text = text^

    @staticmethod
    def done() -> Outcome:
        """Held to the end (or a stop) and lifted, or lapsed."""
        return Outcome(Self._DONE, String())

    @staticmethod
    def other_holder() -> Outcome:
        """Another holder's cordon was found and is left in place."""
        return Outcome(Self._OTHER, String())

    @staticmethod
    def failed(var text: String) -> Outcome:
        """A server or credential error, with its message."""
        return Outcome(Self._FAILED, text^)

    def is_done(self) -> Bool:
        """Whether the window was held and lifted."""
        return self._kind == Self._DONE

    def is_other_holder(self) -> Bool:
        """Whether another holder's cordon was left in place."""
        return self._kind == Self._OTHER

    def is_failed(self) -> Bool:
        """Whether the window failed."""
        return self._kind == Self._FAILED


struct _Trouble(Copyable, Movable, Writable):
    """Why the window cannot go on: its message, whether it is about the
    identity of a reply (nothing is lifted then), and the `kept` line to print
    when another holder's cordon is the cause."""

    var text: String
    var identity: Bool
    var kept: Optional[String]

    def __init__(out self, var text: String, identity: Bool, var kept: Optional[String]):
        self.text = text^
        self.identity = identity
        self.kept = kept^

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def idle(host: HostReading) -> Bool:
    """Whether the host reads quiet: no lease, no lease count, not releasing
    and no mark."""
    return not host.lease and host.leases == 0 and not host.releasing and not host.mark


def is_credential_code(code: String) -> Bool:
    """Whether the refusal `code` means the server did not accept the host
    certificate."""
    return code == "host-certificate-required" or code == "certificate-host-mismatch" or code == "http-401"


def explain(what: String, why: LeaseError) -> String:
    """The message of the lease error `why` met while `what`."""
    if why.is_unknown_host():
        return (
            "server error: "
            + what
            + ": the server holds no such host (it has not said hello since the server started)"
        )
    if why.is_refused() and is_credential_code(why.text):
        return String(CREDENTIAL_ERROR) + what + ": the server refused the host certificate (" + why.text + ")"
    if why.is_refused():
        return "server error: " + what + ": the server refused (" + why.text + ")"
    return "server error: " + what + ": " + why.text


def _trouble(what: String, why: LeaseError) -> _Trouble:
    return _Trouble(explain(what, why), False, None)


def _holder_of(host: HostReading) -> String:
    if host.cordon and host.cordon.value().holder:
        return host.cordon.value().holder.value().copy()
    return String("-")


def _left(host: HostReading) -> UInt64:
    if host.cordon and host.cordon.value().expires_in_ms:
        return host.cordon.value().expires_in_ms.value()
    return 0


def _named(plan: Plan, reading: HostReading) raises _Trouble:
    """Refuses a reply that names another host."""
    if reading.id != plan.host:
        raise _Trouble(
            'server error: a reply names host "' + reading.id + '", not "' + plan.host + '"; nothing is lifted',
            True,
            None,
        )


def _observe[W: Writer](plan: Plan, reading: HostReading, mut said_idle: Bool, mut out: W) raises _Trouble:
    """Checks the reply names the host, and says `idle` once when it reads
    idle."""
    _named(plan, reading)
    if idle(reading) and not said_idle:
        said_idle = True
        out.write("idle host=", plan.host, "\n")


def _say_cordoned[W: Writer](plan: Plan, host: HostReading, mut out: W):
    out.write(
        "cordoned host=", plan.host, " holder=", plan.holder, " expires_in_ms=", _left(host), " leases=", host.leases, "\n"
    )


def _kept_line(plan: Plan, reason: String, host: HostReading) -> String:
    var line = "kept host=" + plan.host + " reason=" + reason + " holder=" + _holder_of(host)
    if reason == _ALREADY:
        line += " expires_in_ms=" + String(_left(host))
    return line^


def _taken_over(plan: Plan, host: HostReading) -> _Trouble:
    return _Trouble(
        'the cordon of host "' + plan.host + '" is held by another holder; nothing is lifted',
        True,
        Optional[String](_kept_line(plan, String(_TAKEN_OVER), host)),
    )


def _renew[L: HeldLease, W: Writer](mut lease: L, plan: Plan, mut said_idle: Bool, mut out: W) raises _Trouble:
    """Renews the cordon for the holder."""
    var renewed: Cordoned
    try:
        renewed = lease.cordon_held(plan.lease_secs, plan.holder, False)
    except e:
        raise _trouble("cannot renew the cordon", e)
    _named(plan, renewed.host)
    if renewed.held_by_other:
        raise _taken_over(plan, renewed.host)
    if not renewed.already_cordoned:
        _say_cordoned(plan, renewed.host, out)
    _observe(plan, renewed.host, said_idle, out)


def _poll[L: HeldLease, W: Writer](mut lease: L, plan: Plan, mut said_idle: Bool, mut out: W) raises _Trouble:
    """Reads the host."""
    var read: HostReading
    try:
        read = lease.host()
    except e:
        raise _trouble("cannot read the host", e)
    _observe(plan, read, said_idle, out)


def _hold[
    L: HeldLease, P: Pace, W: Writer
](mut lease: L, mut pace: P, plan: Plan, begun: UInt64, mut said_idle: Bool, mut out: W) raises _Trouble:
    """Renews every third of a lease and reads the host every `IDLE_POLL_MS`
    until it reads idle, until the window ends or a stop is asked for."""
    var end = begun + plan.window_ms
    var every = plan.lease_secs * 1000 // 3
    var renew_at = begun + every
    var poll_at = begun + IDLE_POLL_MS
    while True:
        var now = pace.now_ms()
        if now >= end:
            return
        if now >= renew_at:
            _renew(lease, plan, said_idle, out)
            renew_at = now + every
            continue
        if not said_idle and now >= poll_at:
            _poll(lease, plan, said_idle, out)
            poll_at = now + IDLE_POLL_MS
            continue
        var next = renew_at
        if not said_idle and poll_at < renew_at:
            next = poll_at
        if end < next:
            next = end
        if pace.wait(next - now) == Wake.Stop:
            return


def _lift[L: HeldLease, W: Writer](mut lease: L, plan: Plan, mut out: W) raises _Trouble:
    """Lifts the cordon for the holder."""
    var done: Uncordoned
    try:
        done = lease.uncordon_held(plan.holder)
    except e:
        raise _trouble("cannot lift the cordon", e)
    _named(plan, done.host)
    if not done.lifted and done.held_by_other:
        raise _taken_over(plan, done.host)
    if done.lifted:
        out.write("lifted host=", plan.host, "\n")
    else:
        out.write("lapsed host=", plan.host, "\n")


def hold[
    L: HeldLease, P: Pace, W: Writer
](mut lease: L, mut pace: P, plan: Plan, mut out: W) -> Outcome:
    """Cordons the host for the holder, keeps the cordon for the window (and
    reads the host until it says idle), and lifts it. Prints one line per state
    change on `out`."""
    var said_idle = False
    var first: Cordoned
    try:
        first = lease.cordon_held(plan.lease_secs, plan.holder, plan.take_over)
    except e:
        return Outcome.failed(explain("cannot cordon the host", e))
    try:
        _named(plan, first.host)
    except t:
        return Outcome.failed(t.text.copy())
    if first.held_by_other:
        out.write(_kept_line(plan, String(_ALREADY), first.host), "\n")
        return Outcome.other_holder()
    _say_cordoned(plan, first.host, out)
    var begun = pace.now_ms()
    var held = Optional[_Trouble]()
    try:
        _observe(plan, first.host, said_idle, out)
        _hold(lease, pace, plan, begun, said_idle, out)
    except t:
        held = Optional[_Trouble](t^)
    var lifted = Optional[_Trouble]()
    if not held or not held.value().identity:
        try:
            _lift(lease, plan, out)
        except t:
            lifted = Optional[_Trouble](t^)
    var trouble = lifted^
    if held:
        trouble = held^
    if not trouble:
        return Outcome.done()
    if trouble.value().kept:
        out.write(trouble.value().kept.value(), "\n")
        return Outcome.other_holder()
    return Outcome.failed(trouble.value().text.copy())
