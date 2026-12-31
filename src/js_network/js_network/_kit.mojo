# =============================================================================
# _kit.mojo: the objects the tests of this package drive, and the two legs
# (code that runs on the thread beside a `Fake`) that call a Tailscale mode and
# a Tailscale API.
# Private to the package: it is not exported by `__init__.mojo` and no
# production code imports it.
#
# The port of crates/js-lease-server/tests/network/support.rs: a host, a launch
# of it, an injected clock, the OAuth client of the tests, an API client for a
# URL, the Tailscale build, a mode over a URL and a plan with no network steps.
# What differs from Rust: the code under test runs on a thread beside the fake
# (`Fake.during`), so a call is a leg that is told its operation, runs it and
# keeps how it went (`error`, the steps, the slots and the secrets' text) for
# the test to read after `during` returns.
# =============================================================================

from clock import ManualClock
from js_elastic import AcquireId, Artifact, BootPlan, BootStep, HostName, SchedulerId, Secret

from .mode import LaunchCtx, NetworkError, NetworkMode
from .oauth import OAuthClient
from .tailscale import TailscaleMode, TailscaleSettings
from .tailscale_api import API_TIMEOUT_NS, TailscaleApi
from ._testing import CLIENT_SECRET, FakeLeg

# The key lifetime of a normal launch: ten minutes.
comptime TEN_MINUTES_NS: UInt64 = 600_000_000_000
# One second.
comptime SECOND_NS: UInt64 = 1_000_000_000
# The tag the tests launch with.
comptime TAG: StaticString = "tag:js-agent"
# What the clock of a test reads at the start: 1_000_000 milliseconds.
comptime START_NS: UInt64 = 1_000_000_000_000

# What a `ModeLeg` does.
comptime OP_PREPARE = 0
comptime OP_CHECK = 1
comptime OP_FORGET = 2
# What an `ApiLeg` does (and `OP_CHECK`).
comptime OP_MINT = 3
comptime OP_DELETE = 4


def host() raises -> HostName:
    """The host every test launches."""
    return HostName.derive(SchedulerId.new("sched"), AcquireId.new("acquire-1"))


def ctx(host: HostName, valid_for_ns: UInt64) -> LaunchCtx:
    """A launch of `host` for the pool `gpu`."""
    return LaunchCtx("gpu", host.copy(), valid_for_ns)


def clock() -> ManualClock:
    """The clock of a test: it reads `START_NS` and moves only when told."""
    return ManualClock(start_ns=START_NS)


def client() -> OAuthClient:
    """The OAuth client the tests use."""
    return OAuthClient("client-id-1", Secret(String(CLIENT_SECRET)))


def api_at(url: String, clock: ManualClock, timeout_ns: UInt64) raises NetworkError -> TailscaleApi[ManualClock]:
    """An API client of the tailnet `-` for `url`."""
    return TailscaleApi[ManualClock](url, "-", client(), clock.copy(), timeout_ns)


def unused_api() raises NetworkError -> TailscaleApi[ManualClock]:
    """An API client for a mode whose settings are the test's subject. It
    never calls."""
    return api_at("https://tailscale.example.org", clock(), API_TIMEOUT_NS)


def binary() -> Artifact:
    """The Tailscale build the tests fetch."""
    var sha = List[UInt8]()
    for _ in range(32):
        sha.append(0x5A)
    return Artifact("https://pkgs.example.org/tailscale_static_amd64.tgz", sha^)


def settings(tag: String) -> TailscaleSettings:
    """The settings of a mode of `tag` with `binary()`."""
    return TailscaleSettings(tag, binary())


def mode_at(url: String, clock: ManualClock) raises NetworkError -> TailscaleMode[ManualClock]:
    """A Tailscale mode over an API client for `url`, tagged `TAG`."""
    return TailscaleMode[ManualClock](api_at(url, clock, API_TIMEOUT_NS), settings(String(TAG)))


def plan(host: HostName) -> BootPlan:
    """A plan with no network steps: the agent, the scheduler, the pool and
    the host."""
    var agent_sha = List[UInt8]()
    for _ in range(32):
        agent_sha.append(0xAB)
    var prep = List[BootStep]()
    var argv = List[String]()
    argv.append("apt-get")
    argv.append("install")
    argv.append("-y")
    argv.append("curl")
    prep.append(BootStep.Run(argv^))
    return BootPlan(
        Artifact("https://sched.example.org:7301/v1/bootstrap/agent/x86_64", agent_sha^),
        "https://sched.example.org:7301",
        "gpu",
        host.copy(),
        prep^,
        List[BootStep](),
    )


struct ModeLeg(FakeLeg):
    """Calls one operation of a Tailscale mode and keeps how it went."""

    var mode: TailscaleMode[ManualClock]
    var host: HostName
    var valid_for_ns: UInt64
    var op: Int
    var error: Optional[NetworkError]
    var steps: List[BootStep]
    var slots: List[String]
    var secrets: List[String]
    var contribution_text: String
    var runs: Int

    def __init__(out self, var mode: TailscaleMode[ManualClock], host: HostName):
        self.mode = mode^
        self.host = host.copy()
        self.valid_for_ns = TEN_MINUTES_NS
        self.op = OP_PREPARE
        self.error = Optional[NetworkError]()
        self.steps = List[BootStep]()
        self.slots = List[String]()
        self.secrets = List[String]()
        self.contribution_text = String("")
        self.runs = 0

    def run(mut self) raises:
        self.runs += 1
        self.error = Optional[NetworkError]()
        self.steps = List[BootStep]()
        self.slots = List[String]()
        self.secrets = List[String]()
        self.contribution_text = String("")
        try:
            if self.op == OP_PREPARE:
                var contribution = self.mode.prepare(ctx(self.host, self.valid_for_ns))
                self.steps = contribution.steps.copy()
                for i in range(len(contribution.secrets)):
                    ref pair = contribution.secrets[i]
                    self.slots.append(pair.slot.value.copy())
                    self.secrets.append(pair.secret.expose())
                self.contribution_text = String(contribution)
            elif self.op == OP_CHECK:
                self.mode.check()
            else:
                self.mode.forget(self.host)
        except e:
            self.error = Optional(e.copy())

    def failed(self) -> Bool:
        """Whether the last run raised."""
        return Bool(self.error)

    def said(self) -> String:
        """The text of the last run's error; empty when it raised none."""
        if self.error:
            return String(self.error.value())
        return String("")


struct ApiLeg(FakeLeg):
    """Calls one operation of a Tailscale API and keeps how it went."""

    var api: TailscaleApi[ManualClock]
    var op: Int
    var tag: String
    var description: String
    var valid_for_secs: UInt64
    var hostname: String
    var error: Optional[NetworkError]
    var key: String

    def __init__(out self, var api: TailscaleApi[ManualClock]):
        self.api = api^
        self.op = OP_CHECK
        self.tag = String(TAG)
        self.description = String("desc")
        self.valid_for_secs = 600
        self.hostname = String("")
        self.error = Optional[NetworkError]()
        self.key = String("")

    def run(mut self) raises:
        self.error = Optional[NetworkError]()
        self.key = String("")
        try:
            if self.op == OP_CHECK:
                self.api.check()
            elif self.op == OP_MINT:
                var key = self.api.mint_key(self.tag, self.description, self.valid_for_secs)
                self.key = key.expose()
            else:
                self.api.delete_devices(self.hostname, self.tag)
        except e:
            self.error = Optional(e.copy())

    def failed(self) -> Bool:
        """Whether the last run raised."""
        return Bool(self.error)

    def said(self) -> String:
        """The text of the last run's error; empty when it raised none."""
        if self.error:
            return String(self.error.value())
        return String("")
