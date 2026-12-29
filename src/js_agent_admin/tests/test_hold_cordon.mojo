# =============================================================================
# test_hold_cordon.mojo: the cordon of a held host (js_agent_admin.hold_cordon): when the keeper asks
# the lease server, what it says, how it connects, and how the hold file it follows is read.
#
# Ports crates/js-agent/tests/agent/hold_cordon.rs (all fourteen tests) and the cases of `read`, `Hold::why`
# and `Hold::holds` of crates/js-agent/src/lifecycle/hold.rs that the keeper depends on (this package
# reads the hold file with its own minimal reader, `read_hold`; js_agent_core has none). The server
# is a fake that records each request with the time of a clock the test moves by hand
# (komira's ManualClock); the state root and the hold file are real files in a scratch directory made
# with `mkdtemp`. No thread runs and no time passes. Two tests put the keeper over the real client against
# a stand-in of the lease server on loopback.
#
# Differences from Rust, each tested here: times are whole milliseconds (`UInt64`); the keeper takes the
# state root's path and the owner of its files, and the connector is a trait (`HoldConnector`) whose
# `connect` raises `ConnectFailed`; the writer of the hold file (`hold::write`) belongs to the step that
# drains the host and is not ported, so the tests write the file themselves.
#
# Catches: a keeper that asks while the server cannot know the host, one that asks twice at a hello, one
# that says nothing of the hold, a renewal that is late, early or missing, a lease of another length, a
# line for each renewal, a repeated failure line, a retry at the renewal interval, a connection kept past
# a failed request, a reply of another host taken for this one, a keeper that reads the hold file once,
# repeats the removal, lifts the cordon or treats a second hold as the first, one that takes a refused file for
# an absent one, one that goes on cordoning a lapsed hold, and a reader that follows a link, trusts another
# user's file or lets a file others can reach hold the host without saying why.
# =============================================================================

from std.memory import ArcPointer
from std.os import mkdir, remove
from std.os.path import realpath
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from encoding import pem_decode
from libc.at_calls import at_cwd, fchmodat, symlinkat
from libc.process_calls import geteuid

from js_agent_core.standin import CA_CERT, HOST_CERT, HOST_KEY, Canned, StandIn

from js_agent_admin.hold_cordon import (
    ConnectFailed,
    HOLD_EXPIRES,
    HOLD_FILE,
    HOLD_LEASE_SECS,
    HOLD_RENEW_MS,
    HOLD_RESUME_FILE,
    HOLD_RETRY_MS,
    HOLD_TEMP_FILE,
    HOLD_TEXT,
    HoldConnector,
    HttpHoldConnector,
    Keeper,
    read_hold,
)
from js_agent_admin.own_host import (
    CordonView,
    Cordoned,
    HostReading,
    HttpLease,
    Lease,
    LeaseError,
    RequestLimit,
    Uncordoned,
)

comptime HOST = "h1"
comptime MAX_UNIX = "18446744073709551615"

comptime HELD = "hold: this host is held (its hold file is there): it starts no work and keeps itself cordoned"
comptime CORDONED = "hold: cordoned host=h1 expires_in_ms=3600000"
comptime GONE = "hold: the hold file is gone: the cordon of this host is no longer renewed"
comptime UNKNOWN = "unknown host (409 unknown-host): the lease server has not heard this host say hello since it started"


def _failed(why: String) -> String:
    """The line of a cordon request that failed for `why`."""
    return "hold: cannot cordon host h1: " + why + "; asked again in 15s or at the next hello"


def _j(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += "|"
        out += items[i]
    return out^


def _ju(items: List[UInt64]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += "|"
        out += String(items[i])
    return out^


# ---- the fake server ----------------------------------------------------------------------------------------------------


struct _World(Movable):
    """What the fake server knows."""

    var clock: ManualClock
    var cordoned: Bool
    # The script, one entry per request: 0 answers as the server does, 1 fails with `errs`, 2 names the host in `names`.
    var kinds: List[Int]
    var errs: List[LeaseError]
    var names: List[String]
    var next: Int
    var ask_times: List[UInt64]
    var ask_secs: List[UInt64]
    var uncordons: Int
    var connects: Int
    var down: Bool

    def __init__(out self, var clock: ManualClock):
        self.clock = clock^
        self.cordoned = False
        self.kinds = List[Int]()
        self.errs = List[LeaseError]()
        self.names = List[String]()
        self.next = 0
        self.ask_times = List[UInt64]()
        self.ask_secs = List[UInt64]()
        self.uncordons = 0
        self.connects = 0
        self.down = False


def _reading(id: String, cordoned: Bool) -> HostReading:
    var reading = HostReading.new(id)
    if cordoned:
        reading.cordon = Optional[CordonView](
            CordonView(UInt64(4_600_000), Optional[UInt64](HOLD_LEASE_SECS * 1000), None)
        )
    return reading^


struct _Server(Lease, Copyable):
    """The lease server's own-host routes in memory; its copies share one world."""

    var _w: ArcPointer[_World]

    def __init__(out self, var clock: ManualClock):
        self._w = ArcPointer[_World](_World(clock^))

    def script_ok(self):
        ref w = self._w[]
        w.kinds.append(0)
        w.errs.append(LeaseError.unusable(""))
        w.names.append(String())

    def script_fail(self, var why: LeaseError):
        ref w = self._w[]
        w.kinds.append(1)
        w.errs.append(why^)
        w.names.append(String())

    def script_name(self, id: String):
        ref w = self._w[]
        w.kinds.append(2)
        w.errs.append(LeaseError.unusable(""))
        w.names.append(id.copy())

    def lapse(self):
        ref w = self._w[]
        w.cordoned = False

    def times(self) -> List[UInt64]:
        return self._w[].ask_times.copy()

    def secs(self) -> List[UInt64]:
        return self._w[].ask_secs.copy()

    def uncordons(self) -> Int:
        return self._w[].uncordons

    def connected(self) -> Int:
        return self._w[].connects

    def set_down(self, down: Bool):
        ref w = self._w[]
        w.down = down

    def cordon(mut self, lease_secs: UInt64) raises LeaseError -> Cordoned:
        ref w = self._w[]
        w.ask_times.append(w.clock.now_ns() // 1_000_000)
        w.ask_secs.append(lease_secs)
        var id = String(HOST)
        if w.next < len(w.kinds):
            var at = w.next
            w.next += 1
            if w.kinds[at] == 1:
                raise w.errs[at].copy()
            if w.kinds[at] == 2:
                id = w.names[at].copy()
        var already = w.cordoned
        w.cordoned = True
        return Cordoned(already, False, _reading(id, True))

    def uncordon(mut self) raises LeaseError -> Uncordoned:
        ref w = self._w[]
        w.uncordons += 1
        var lifted = w.cordoned
        w.cordoned = False
        return Uncordoned(lifted, False, _reading(String(HOST), False))

    def host(mut self) raises LeaseError -> HostReading:
        return _reading(String(HOST), self._w[].cordoned)


struct _Connect(HoldConnector, Copyable):
    """The keeper's connector: counts connections, and fails while the server is down."""

    comptime Wire = _Server

    var _server: _Server

    def __init__(out self, var server: _Server):
        self._server = server^

    def connect(mut self) raises ConnectFailed -> _Server:
        ref w = self._server._w[]
        w.connects += 1
        if w.down:
            raise ConnectFailed("cannot connect")
        return self._server.copy()


# ---- the rig: a state root, a fake server, a clock -----------------------------------------------------------------------


struct _Rig(Movable):
    var dir: String
    var owner: UInt32
    var clock: ManualClock
    var server: _Server

    def __init__(out self) raises:
        self.dir = realpath(mkdtemp())
        self.owner = geteuid()
        self.clock = ManualClock()
        self.server = _Server(self.clock.copy())

    def keeper(self) -> Keeper[_Connect, ManualClock]:
        return Keeper[_Connect, ManualClock](
            self.dir.copy(), self.owner, String(HOST), _Connect(self.server.copy()), self.clock.copy()
        )

    def set_time(self, ms: UInt64) raises:
        """Moves the clock to `ms` (it never goes back)."""
        var now = self.clock.now_ns() // 1_000_000
        assert_true(ms >= now, "the test moves the clock forward only")
        self.clock.advance_ns((ms - now) * 1_000_000)

    def write(self, text: String, mode: Int = 0o600) raises:
        _write_hold(self.dir, text, mode)

    def hold(self) raises:
        self.write(String(HOLD_TEXT))

    def hold_until(self, unix: String) raises:
        self.write(String(HOLD_TEXT) + String(HOLD_EXPIRES) + unix + "\n")

    def unhold(self) raises:
        remove(self.dir + "/" + String(HOLD_FILE))


def _write_hold(dir: String, text: String, mode: Int = 0o600) raises:
    """Writes the hold file of the state root `dir` with `text` and `mode`."""
    var path = dir + "/" + String(HOLD_FILE)
    with open(path, "w") as f:
        f.write(text)
    fchmodat(at_cwd(), path, mode)


# ---- the keeper -----------------------------------------------------------------------------------------------------------


def test_nothing_is_asked_before_the_first_hello_and_the_cordon_is_placed_at_it() raises:
    """The ask is made as soon as a hello has been accepted, never before: with the host held and time moving, steps that
    follow no hello connect to nothing, ask nothing and say only that the hold began, once; the step of the first hello
    asks once, for the hour, and says the cordon is placed with its remaining time, over one connection.

    Catches: a keeper that asks while the server cannot know the host, one that asks twice at a hello, and one that says
    nothing of the hold."""
    var rig = _Rig()
    rig.hold()
    var keeper = rig.keeper()
    rig.set_time(10)
    assert_equal(_j(keeper.step(False)), HELD)
    for at in [UInt64(1_000), UInt64(600_000), UInt64(7_200_000)]:
        rig.set_time(at)
        assert_equal(_j(keeper.step(False)), "")
    assert_equal(rig.server.connected(), 0)
    assert_equal(len(rig.server.times()), 0)
    rig.set_time(7_300_000)
    assert_equal(_j(keeper.step(True)), CORDONED)
    assert_equal(_ju(rig.server.times()), "7300000")
    assert_equal(_ju(rig.server.secs()), "3600")
    assert_equal(rig.server.connected(), 1)


def test_the_lease_is_an_hour_renewed_every_third_and_retried_after_fifteen_seconds() raises:
    """The constants the lease and its renewals are asked with are the hour, a third of it, and fifteen seconds; the hold
    file's names are the Rust agent's.

    Catches: a changed interval that no other test would name, and a hold file renamed so that the Rust agent's hold is
    not seen."""
    assert_equal(HOLD_LEASE_SECS, UInt64(3600))
    assert_equal(HOLD_RENEW_MS, UInt64(1_200_000))
    assert_equal(HOLD_RETRY_MS, UInt64(15_000))
    assert_equal(String(HOLD_FILE), "hold")
    assert_equal(String(HOLD_TEMP_FILE), "hold.tmp")
    assert_equal(String(HOLD_RESUME_FILE), "hold.resume")
    assert_equal(String(HOLD_EXPIRES), "expires_unix=")
    assert_equal(
        String(HOLD_TEXT), "js-agent starts no work on this host and keeps it cordoned while this file is here\n"
    )


def test_an_unknown_host_is_retried_at_the_next_hello_on_the_same_connection() raises:
    """A server that has not heard the host (unknown-host) is told of once; no request follows before fifteen seconds
    without a hello; the next hello asks at once, the cordon is placed and said, and the connection made first is the one
    used: one connect in all.

    Catches: a keeper that waits out the retry after a hello, one that repeats the failure line, and one that drops its
    connection for an unknown host."""
    var rig = _Rig()
    rig.hold()
    rig.server.script_fail(LeaseError.unknown_host())
    var keeper = rig.keeper()
    assert_equal(_j(keeper.step(True)), HELD + "|" + _failed(UNKNOWN))
    rig.set_time(14_999)
    assert_equal(_j(keeper.step(False)), "")
    assert_equal(_ju(rig.server.times()), "0")
    rig.set_time(15_000)
    assert_equal(_j(keeper.step(True)), CORDONED)
    assert_equal(_ju(rig.server.times()), "0|15000")
    assert_equal(rig.server.connected(), 1)


def test_the_cordon_is_renewed_every_twenty_minutes_and_says_nothing_of_it() raises:
    """Across three hours of steps a minute apart the cordon is asked for at once and then every twenty minutes exactly,
    each time for the hour, so no gap reaches the hour and the cordon never lapses; the renewals the server answers as
    already cordoned say nothing.

    Catches: a renewal that is late, early or missing, a lease of another length, and a line for each renewal."""
    var rig = _Rig()
    rig.hold()
    var keeper = rig.keeper()
    var said = List[String]()
    for minute in range(181):
        rig.set_time(UInt64(minute) * 60_000)
        said.extend(keeper.step(minute == 0))
    assert_equal(_j(said), HELD + "|" + CORDONED)
    var expected = List[UInt64]()
    for n in range(10):
        expected.append(UInt64(n) * 1_200_000)
    assert_equal(_ju(rig.server.times()), _ju(expected))
    for secs in rig.server.secs():
        assert_equal(secs, UInt64(3600))
    var times = rig.server.times()
    for i in range(1, len(times)):
        assert_true(times[i] - times[i - 1] < 3_600_000)
    assert_equal(rig.server.connected(), 1)


def test_a_cordon_placed_again_after_a_lapse_is_said_again() raises:
    """A renewal the server answers as not already cordoned (the cordon had lapsed and was placed again) says the cordon is
    placed again, and not before the renewal is due.

    Catches: a keeper that says nothing of a lapse and one that asks early."""
    var rig = _Rig()
    rig.hold()
    var keeper = rig.keeper()
    assert_equal(_j(keeper.step(True)), HELD + "|" + CORDONED)
    rig.server.lapse()
    rig.set_time(1_199_999)
    assert_equal(_j(keeper.step(False)), "")
    rig.set_time(1_200_000)
    assert_equal(_j(keeper.step(False)), CORDONED)
    assert_equal(_ju(rig.server.times()), "0|1200000")


def test_a_failed_request_is_said_once_while_it_repeats_and_asked_again_after_fifteen_seconds() raises:
    """A request that fails for another reason than an unknown host is said once while the same text repeats, asked again
    fifteen seconds later and not before, on a new connection each time; a failure of other text is said; the success after
    it says the cordon is placed.

    Catches: a repeated failure line, a retry at the renewal interval, a connection kept past a failed request, and a
    keeper that is silent about a new failure."""
    var rig = _Rig()
    rig.hold()
    rig.server.script_fail(LeaseError.unreachable("down"))
    rig.server.script_fail(LeaseError.unreachable("down"))
    rig.server.script_fail(LeaseError.refused("nope"))
    rig.server.script_ok()
    var keeper = rig.keeper()
    assert_equal(_j(keeper.step(True)), HELD + "|" + _failed("down"))
    rig.set_time(14_999)
    assert_equal(_j(keeper.step(False)), "")
    assert_equal(_ju(rig.server.times()), "0")
    assert_equal(rig.server.connected(), 1)
    rig.set_time(15_000)
    assert_equal(_j(keeper.step(False)), "")
    assert_equal(rig.server.connected(), 2)
    rig.set_time(29_999)
    assert_equal(_j(keeper.step(False)), "")
    rig.set_time(30_000)
    assert_equal(_j(keeper.step(False)), _failed("refused: nope"))
    assert_equal(rig.server.connected(), 3)
    rig.set_time(45_000)
    assert_equal(_j(keeper.step(False)), CORDONED)
    assert_equal(rig.server.connected(), 4)
    assert_equal(_ju(rig.server.times()), "0|15000|30000|45000")
    rig.set_time(45_000 + 1_200_000)
    assert_equal(_j(keeper.step(False)), "")
    assert_equal(rig.server.connected(), 4)


def test_a_reply_naming_another_host_is_a_failure_and_drops_the_connection() raises:
    """A reply that names another host is a failure, said with the name, and the connection is dropped: the next request
    connects again and, answering for this host, is placed.

    Catches: a keeper that takes the cordon of another host for its own and one that keeps a connection that answers for
    the wrong host."""
    var rig = _Rig()
    rig.hold()
    rig.server.script_name("other")
    var keeper = rig.keeper()
    assert_equal(_j(keeper.step(True)), HELD + "|" + _failed('the reply names host "other"'))
    assert_equal(rig.server.connected(), 1)
    rig.set_time(15_000)
    assert_equal(_j(keeper.step(False)), CORDONED)
    assert_equal(rig.server.connected(), 2)


def test_a_connect_that_fails_is_said_and_tried_again_after_fifteen_seconds() raises:
    """A connect that fails is said with its own text and tried again after fifteen seconds and not before, the failure
    said once while it repeats; once it works the cordon is placed.

    Catches: a keeper that gives up on a connect, one that retries at once, and one that repeats the line."""
    var rig = _Rig()
    rig.hold()
    rig.server.set_down(True)
    var keeper = rig.keeper()
    assert_equal(_j(keeper.step(True)), HELD + "|" + _failed("cannot connect"))
    rig.set_time(14_999)
    assert_equal(_j(keeper.step(False)), "")
    assert_equal(rig.server.connected(), 1)
    rig.set_time(15_000)
    assert_equal(_j(keeper.step(False)), "")
    assert_equal(rig.server.connected(), 2)
    assert_equal(len(rig.server.times()), 0)
    rig.server.set_down(False)
    rig.set_time(30_000)
    assert_equal(_j(keeper.step(False)), CORDONED)
    assert_equal(_ju(rig.server.times()), "30000")


def test_a_host_that_is_not_held_is_never_cordoned() raises:
    """A host that is never held is never asked about: through hellos and hours the keeper makes no connection, no
    request and says nothing.

    Catches: a keeper that cordons every host."""
    var rig = _Rig()
    var keeper = rig.keeper()
    for hour in range(4):
        rig.set_time(UInt64(hour) * 3_600_000)
        assert_equal(_j(keeper.step(True)), "")
        assert_equal(_j(keeper.step(False)), "")
    assert_equal(rig.server.connected(), 0)
    assert_equal(len(rig.server.times()), 0)
    assert_equal(rig.server.uncordons(), 0)


def test_a_hold_written_later_is_cordoned_and_its_removal_is_said_once() raises:
    """A hold written while the agent runs is said and cordoned at the next step without a new hello; its removal is said
    once and then nothing, the cordon is never lifted by the keeper, and a hold written after that is said and cordoned
    again at once.

    Catches: a keeper that reads the hold file once, one that repeats the removal, one that lifts the cordon, and one that
    treats a second hold as the first."""
    var rig = _Rig()
    var keeper = rig.keeper()
    assert_equal(_j(keeper.step(True)), "")
    rig.hold()
    rig.set_time(5_000)
    assert_equal(_j(keeper.step(False)), HELD + "|" + CORDONED)
    assert_equal(rig.server.connected(), 1)
    rig.unhold()
    rig.set_time(6_000)
    assert_equal(_j(keeper.step(False)), GONE)
    rig.set_time(2_000_000)
    assert_equal(_j(keeper.step(False)), "")
    assert_equal(_j(keeper.step(True)), "")
    assert_equal(_ju(rig.server.times()), "5000")
    assert_equal(rig.server.uncordons(), 0)
    rig.hold()
    rig.set_time(2_001_000)
    assert_equal(_j(keeper.step(False)), HELD + "|" + CORDONED)
    assert_equal(_ju(rig.server.times()), "5000|2001000")
    assert_equal(rig.server.uncordons(), 0)


def test_a_refused_hold_file_still_cordons_and_the_line_says_why() raises:
    """A hold file that is refused (group and others have permission on it) still holds the host: the keeper cordons it,
    and its first line gives the refusal in full.

    Catches: a keeper that takes a refused file for an absent one, and one that hides why the file is refused."""
    var rig = _Rig()
    rig.write(String(HOLD_TEXT), 0o644)
    var keeper = rig.keeper()
    var line = (
        "hold: this host is held: its hold file is refused (group or others have permission on it (mode 0644)) and holds"
        " it until it is removed: it starts no work and keeps itself cordoned"
    )
    assert_equal(_j(keeper.step(True)), line + "|" + CORDONED)
    assert_equal(_ju(rig.server.times()), "0")


def test_a_hold_that_lapses_is_said_once_and_no_longer_cordoned() raises:
    """A hold whose expiry is far ahead is cordoned like any other. When the file is written again with an expiry in the
    past, the keeper says once that the hold lapsed, naming the expiry (not that the file is gone), asks nothing more, and
    lifts nothing; written again with an expiry ahead it is held and cordoned again at once.

    Catches: a keeper that goes on cordoning a lapsed hold, one that says the file is gone when it is there, and one that
    repeats the line."""
    var rig = _Rig()
    rig.hold_until(String(MAX_UNIX))
    var keeper = rig.keeper()
    assert_equal(_j(keeper.step(True)), HELD + "|" + CORDONED)
    rig.hold_until("1")
    rig.set_time(2_000_000)
    assert_equal(
        _j(keeper.step(False)),
        "hold: the hold file lapsed at 1 (expires_unix): the cordon of this host is no longer renewed",
    )
    assert_equal(_j(keeper.step(False)), "")
    assert_equal(_j(keeper.step(True)), "")
    assert_equal(_ju(rig.server.times()), "0")
    assert_equal(rig.server.uncordons(), 0)
    rig.hold_until(String(MAX_UNIX))
    rig.set_time(2_001_000)
    assert_equal(_j(keeper.step(False)), HELD + "|" + CORDONED)


def test_a_hold_already_lapsed_is_never_cordoned() raises:
    """A hold that has lapsed when the keeper first looks is an absent hold: nothing is said, nothing connected to and
    nothing asked, through a hello.

    Catches: a keeper that cordons a host whose hold has lapsed."""
    var rig = _Rig()
    rig.hold_until("1")
    var keeper = rig.keeper()
    assert_equal(_j(keeper.step(True)), "")
    assert_equal(_j(keeper.step(False)), "")
    assert_equal(rig.server.connected(), 0)
    assert_equal(len(rig.server.times()), 0)


# ---- the daemon's connector, over the real client ---------------------------------------------------------------------------


def _client_text(server: String, cert: String, key: String, ca: Optional[String]) -> String:
    """What `HttpLease.connect` says of the flag or file it cannot use, or `connected`."""
    try:
        _ = HttpLease.connect(server, cert, key, ca, String(HOST), RequestLimit.default())
    except e:
        return e.message()
    return String("connected")


def test_the_daemons_connect_says_what_the_client_could_not_use() raises:
    """The daemon's connect fails with the client's own text, unchanged, when the certificate it would present cannot be
    used: here files that are not there.

    Catches: a connect that hides why it failed, or that turns a certificate it cannot read into a connection."""
    var expected = _client_text("https://localhost:1", "absent.crt", "absent.key", None)
    assert_true(expected != "connected")
    var connector = HttpHoldConnector("https://localhost:1", "absent.crt", "absent.key", None, String(HOST))
    var said = String("connected")
    try:
        _ = connector.connect()
    except e:
        said = e.text.copy()
    assert_equal(said, expected)


def test_the_daemons_connect_uses_the_certificate_the_agent_registered_with() raises:
    """The client the daemon's connect returns, used against a loopback stand-in, presents the host certificate the agent
    registered with (the DER of the certificate file, byte for byte, and not the CA's) and asks for the route of its own
    host.

    Catches: a connect that presents another certificate or none, and one that asks for another host's route."""
    var answers = List[Canned]()
    answers.append(
        Canned.json(
            200,
            '{"id":"h1","state":"live","epoch":1,"leases":0,"releasing":false,"already_cordoned":false,'
            + '"cordon":{"expires_at_ms":9000,"expires_in_ms":60000}}',
        )
    )
    var standin = StandIn.start(answers^)
    var connector = HttpHoldConnector(
        standin.url(), String(HOST_CERT), String(HOST_KEY), Optional[String](String(CA_CERT)), String(HOST)
    )
    var client = connector.connect()
    _ = client.cordon(60)
    var heard = standin.finish()
    assert_equal(len(heard), 1)
    assert_equal(heard[0].path, "/v1/hosts/h1:cordon")
    assert_equal(heard[0].body, '{"lease_secs":60}')
    var registered = pem_decode(Path(String(HOST_CERT)).read_text(), "CERTIFICATE")
    var authority = pem_decode(Path(String(CA_CERT)).read_text(), "CERTIFICATE")
    assert_true(len(registered) > 0)
    assert_true(heard[0].client_leaf == registered, "the registered certificate was presented")
    assert_true(heard[0].client_leaf != authority)


def test_the_keeper_asks_a_real_server_for_the_hour_with_no_holder() raises:
    """Over the real client the step of a hello sends one cordon of 3600 s that names no holder (an unnamed request extends
    whatever cordon is in force) to the host's own route, and says the cordon placed with the time the server gave.

    Catches: a keeper that names a holder, which would let a drain's cordon lapse as another holder's would."""
    var answers = List[Canned]()
    answers.append(
        Canned.json(
            200,
            '{"id":"h1","state":"live","epoch":1,"leases":0,"releasing":false,"already_cordoned":false,'
            + '"cordon":{"expires_at_ms":9000,"expires_in_ms":3600000}}',
        )
    )
    var standin = StandIn.start(answers^)
    var rig = _Rig()
    rig.hold()
    var keeper = Keeper[HttpHoldConnector, ManualClock](
        rig.dir.copy(),
        rig.owner,
        String(HOST),
        HttpHoldConnector(
            standin.url(), String(HOST_CERT), String(HOST_KEY), Optional[String](String(CA_CERT)), String(HOST)
        ),
        rig.clock.copy(),
    )
    assert_equal(_j(keeper.step(True)), HELD + "|" + CORDONED)
    var heard = standin.finish()
    assert_equal(len(heard), 1)
    assert_equal(heard[0].path, "/v1/hosts/h1:cordon")
    assert_equal(heard[0].body, '{"lease_secs":3600}')
    assert_true(len(heard[0].client_leaf) > 0, "the host certificate was presented")


def test_a_real_server_that_has_not_heard_the_host_is_told_of_once() raises:
    """A 409 `unknown-host` from the real client is the keeper's unknown-host line, and the cordon is not placed.

    Catches: an unknown host worded as a refused certificate."""
    var answers = List[Canned]()
    answers.append(Canned.json(409, '{"error":"unknown-host"}'))
    var standin = StandIn.start(answers^)
    var rig = _Rig()
    rig.hold()
    var keeper = Keeper[HttpHoldConnector, ManualClock](
        rig.dir.copy(),
        rig.owner,
        String(HOST),
        HttpHoldConnector(
            standin.url(), String(HOST_CERT), String(HOST_KEY), Optional[String](String(CA_CERT)), String(HOST)
        ),
        rig.clock.copy(),
    )
    assert_equal(_j(keeper.step(True)), HELD + "|" + _failed(UNKNOWN))
    _ = standin.finish()


# ---- the hold file reader ---------------------------------------------------------------------------------------------------


def _dir() raises -> String:
    return realpath(mkdtemp())


def test_no_hold_file_is_no_hold() raises:
    """A state root with no hold file is not held, and says no reason.

    Catches: a reader that takes an absent file for a hold."""
    var found = read_hold(_dir(), geteuid(), 100)
    assert_true(found.is_absent())
    assert_false(found.holds())
    assert_false(Bool(found.why()))


def test_a_hold_file_of_the_form_holds_until_it_lapses_at_the_second() raises:
    """A file of the form holds; with an expiry line it holds until the time reaches the expiry, and a hold whose expiry is
    not after now has lapsed and says when; one second before it still holds.

    Catches: an expiry compared with `<` in place of `<=`."""
    var dir = _dir()
    var owner = geteuid()
    _write_hold(dir, String(HOLD_TEXT))
    var plain = read_hold(dir, owner, 100)
    assert_true(plain.is_held())
    assert_true(plain.holds())
    assert_equal(plain.why().value(), "this host is held (its hold file is there)")

    _write_hold(dir, String(HOLD_TEXT) + String(HOLD_EXPIRES) + "100\n")
    assert_true(read_hold(dir, owner, 99).is_held())
    var lapsed = read_hold(dir, owner, 100)
    assert_true(lapsed.is_lapsed())
    assert_equal(lapsed.at, UInt64(100))
    assert_false(lapsed.holds())
    assert_false(Bool(lapsed.why()))
    assert_true(read_hold(dir, owner, 101).is_lapsed())


def test_an_expiry_that_is_not_a_whole_number_or_is_not_there_holds_until_removed() raises:
    """A file with no expiry line, an expiry that is not a whole number or is negative or fractional holds until it is
    removed; the first expiry line is the one read, whatever line it is on, and a line that only ends in the key is not
    one.

    Catches: a hold that lapses on a line it was not told by, and a garbled expiry that frees the host."""
    var dir = _dir()
    var owner = geteuid()
    for line in ["expires_unix=soon", "expires_unix=-5", "expires_unix=1.5", "expires_unix=", "expires_unix= 5", "x expires_unix=5"]:
        _write_hold(dir, String(HOLD_TEXT) + String(line) + "\n")
        assert_true(read_hold(dir, owner, 1_000_000).is_held(), String(line))
    _write_hold(dir, "a note\nexpires_unix=5\nexpires_unix=9\n")
    var first = read_hold(dir, owner, 6)
    assert_true(first.is_lapsed())
    assert_equal(first.at, UInt64(5))
    _write_hold(dir, "expires_unix=" + String(MAX_UNIX) + "\n")
    assert_true(read_hold(dir, owner, 6).is_held())


def test_a_hold_file_others_can_reach_is_refused_and_still_holds() raises:
    """A file with any permission for group or others is refused with the mode in four octal digits, and the host is held
    all the same; the owner's own bits, whatever they are, are not a reason.

    Catches: a file that is there taken for an absent one, and a mode rule that lets a group read through."""
    var dir = _dir()
    var owner = geteuid()
    for mode in [0o644, 0o640, 0o604, 0o660, 0o666, 0o601]:
        _write_hold(dir, String(HOLD_TEXT), mode)
        var found = read_hold(dir, owner, 100)
        assert_true(found.is_refused(), String(mode))
        assert_true(found.holds())
        assert_true(found.reason.startswith("group or others have permission on it (mode 0"), found.reason)
    _write_hold(dir, String(HOLD_TEXT), 0o644)
    var line = read_hold(dir, owner, 100)
    assert_equal(line.reason, "group or others have permission on it (mode 0644)")
    assert_equal(
        line.why().value(),
        "this host is held: its hold file is refused (group or others have permission on it (mode 0644)) and holds it"
        " until it is removed",
    )
    for mode in [0o600, 0o700, 0o400]:
        _write_hold(dir, String(HOLD_TEXT), mode)
        assert_true(read_hold(dir, owner, 100).is_held(), String(mode))


def test_a_hold_file_of_another_user_is_refused_and_still_holds() raises:
    """A hold file owned by another user than the agent's is refused naming both users, and still holds the host.

    Catches: a hold file anyone could plant being trusted as the agent's own."""
    var dir = _dir()
    _write_hold(dir, String(HOLD_TEXT))
    var mine = geteuid()
    var found = read_hold(dir, mine + 1, 100)
    assert_true(found.is_refused())
    assert_true(found.holds())
    assert_equal(
        found.reason,
        "it is owned by user " + String(Int(mine)) + ", not by the user running the agent (" + String(Int(mine + 1)) + ")",
    )


def test_a_hold_file_that_is_not_a_regular_file_is_refused_and_a_link_is_not_followed() raises:
    """A directory and a link under the hold file's name are refused as not a regular file (a link is not accepted), even
    a link to a good hold file, and still hold the host.

    Catches: a reader that follows a link to a file elsewhere."""
    var directory = _dir()
    mkdir(directory + "/" + String(HOLD_FILE))
    var found = read_hold(directory, geteuid(), 100)
    assert_true(found.is_refused())
    assert_equal(found.reason, "it is not a regular file (a link is not accepted)")
    assert_true(found.holds())

    var linked = _dir()
    var target = _dir() + "/real"
    with open(target, "w") as f:
        f.write(HOLD_TEXT)
    fchmodat(at_cwd(), target, 0o600)
    symlinkat(target, at_cwd(), linked + "/" + String(HOLD_FILE))
    var through = read_hold(linked, geteuid(), 100)
    assert_true(through.is_refused())
    assert_equal(through.reason, "it is not a regular file (a link is not accepted)")


def test_the_temporary_and_resume_files_are_not_the_hold() raises:
    """A `hold.tmp` or a `hold.resume` file beside no hold file is not a hold: the agent reads the hold file's name only.

    Catches: a step that is putting the host back, read as a host still held."""
    var dir = _dir()
    with open(dir + "/" + String(HOLD_TEMP_FILE), "w") as f:
        f.write(HOLD_TEXT)
    with open(dir + "/" + String(HOLD_RESUME_FILE), "w") as f:
        f.write(HOLD_TEXT)
    assert_true(read_hold(dir, geteuid(), 100).is_absent())


def main() raises:
    test_nothing_is_asked_before_the_first_hello_and_the_cordon_is_placed_at_it()
    test_the_lease_is_an_hour_renewed_every_third_and_retried_after_fifteen_seconds()
    test_an_unknown_host_is_retried_at_the_next_hello_on_the_same_connection()
    test_the_cordon_is_renewed_every_twenty_minutes_and_says_nothing_of_it()
    test_a_cordon_placed_again_after_a_lapse_is_said_again()
    test_a_failed_request_is_said_once_while_it_repeats_and_asked_again_after_fifteen_seconds()
    test_a_reply_naming_another_host_is_a_failure_and_drops_the_connection()
    test_a_connect_that_fails_is_said_and_tried_again_after_fifteen_seconds()
    test_a_host_that_is_not_held_is_never_cordoned()
    test_a_hold_written_later_is_cordoned_and_its_removal_is_said_once()
    test_a_refused_hold_file_still_cordons_and_the_line_says_why()
    test_a_hold_that_lapses_is_said_once_and_no_longer_cordoned()
    test_a_hold_already_lapsed_is_never_cordoned()
    test_the_daemons_connect_says_what_the_client_could_not_use()
    test_the_daemons_connect_uses_the_certificate_the_agent_registered_with()
    test_the_keeper_asks_a_real_server_for_the_hour_with_no_holder()
    test_a_real_server_that_has_not_heard_the_host_is_told_of_once()
    test_no_hold_file_is_no_hold()
    test_a_hold_file_of_the_form_holds_until_it_lapses_at_the_second()
    test_an_expiry_that_is_not_a_whole_number_or_is_not_there_holds_until_removed()
    test_a_hold_file_others_can_reach_is_refused_and_still_holds()
    test_a_hold_file_of_another_user_is_refused_and_still_holds()
    test_a_hold_file_that_is_not_a_regular_file_is_refused_and_a_link_is_not_followed()
    test_the_temporary_and_resume_files_are_not_the_hold()
    print("test_hold_cordon: PASS")
