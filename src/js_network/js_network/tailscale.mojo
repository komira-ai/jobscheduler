# =============================================================================
# tailscale.mojo: the `tailscale` mode: the host joins a tailnet first, with an
# auth key minted for that launch.
#
# The port of crates/js-lease-server/src/network/tailscale.rs. What differs from
# the Rust crate: a lifetime is `UInt64` nanoseconds (`MAX_KEY_VALID_FOR_NS`),
# the mode is generic over the clock of its API client, and a mode over an API
# of a tag that is not `tag:` and a name is refused by `__init__`, which raises.
# =============================================================================

from clock import Clock
from js_elastic import Artifact, BootStep, HostName, SlotName
from js_types import debug_quoted

from ._text import take_chars
from .mode import Contribution, LaunchCtx, NetworkError, NetworkMode, SlotSecret
from .oauth import OAuthClient
from .tailscale_api import API_BASE, API_TIMEOUT_NS, FORGET_ATTEMPTS, TailscaleApi

comptime AUTH_KEY_SLOT: StaticString = "network.tailscale.authkey"
"""The slot the auth key fills."""

comptime AUTH_KEY_PATH: StaticString = "/etc/jobscheduler/ts-authkey"
"""Where the auth key is written on the host, and removed from after
`tailscale up`."""

comptime MAX_KEY_VALID_FOR_NS: UInt64 = 3_600_000_000_000
"""The longest an auth key may be asked to stay valid, in nanoseconds. A key is
for one boot: minutes."""

comptime KEY_DESCRIPTION_MAX: Int = 50
"""The most characters Tailscale accepts in an auth key's description."""

comptime SOCKET_PATH: StaticString = "/var/run/tailscale/tailscaled.sock"
"""Where `tailscaled` listens for `tailscale` by default; the wait polls for
it."""

comptime SOCKET_WAIT_ATTEMPTS: Int = 30
"""How many one-second checks the wait makes for the socket before it fails the
boot."""

comptime _ARCHIVE_PATH = "/usr/local/lib/tailscale.tgz"
comptime _BIN_DIR = "/usr/local/bin"
comptime _STATE_PATH = "/var/lib/tailscale/tailscaled.state"
comptime _SECOND_NS: UInt64 = 1_000_000_000


struct TailscaleSettings(Copyable, Movable, Writable):
    """What the mode needs besides an API client."""

    var tag: String
    """The tag every launched host carries, such as `tag:js-agent`. The OAuth
    client must be limited to it (the operator's part)."""
    var binary: Artifact
    """The Tailscale static build to fetch: its URL and SHA-256."""

    def __init__(out self, tag: String, var binary: Artifact):
        """Settings of `tag` and `binary`."""
        self.tag = tag.copy()
        self.binary = binary^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the tag and the build."""
        writer.write("TailscaleSettings { tag: ", debug_quoted(self.tag), ", binary: ", self.binary, " }")


def valid_tag(tag: String) -> Bool:
    """Whether `tag` is `tag:` and a name of letters, digits and `-`."""
    if not tag.startswith("tag:") or tag.byte_length() == 4:
        return False
    var bytes = tag.as_bytes()
    for i in range(4, len(bytes)):
        var b = bytes[i]
        var plain = (
            (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
            or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
            or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
            or b == UInt8(ord("-"))
        )
        if not plain:
            return False
    return True


def socket_wait_script() -> String:
    """The program of the socket wait: a constant, run as `sh -c <this> sh
    <socket>`, so the socket path is an argument (`$1`) and no value is ever
    spliced into the text. It checks once a second, at most
    `SOCKET_WAIT_ATTEMPTS` times, then logs and exits non-zero, which stops the
    boot under `set -eu`."""
    var attempts = String(SOCKET_WAIT_ATTEMPTS)
    return (
        'i=0; until [ -S "$1" ]; do i=$((i+1)); if [ "$i" -gt '
        + attempts
        + ' ]; then logger -t jobscheduler "tailscaled socket $1 not up after '
        + attempts
        + ' s"; exit 1; fi; sleep 1; done'
    )


def key_description(host: String) -> String:
    """The description of a launch's key: the host's name, cut to
    `KEY_DESCRIPTION_MAX` characters."""
    return take_chars(host, KEY_DESCRIPTION_MAX)


def _run(line: String) -> BootStep:
    """A `Run` step of the words of `line`, which are separated by one space
    and hold none."""
    var argv = List[String]()
    for word in line.split(" "):
        argv.append(String(word))
    return BootStep.Run(argv^)


struct TailscaleMode[C: Clock](Movable, NetworkMode, Writable):
    """The mode that joins hosts to a tailnet."""

    var _api: TailscaleApi[Self.C]
    var _settings: TailscaleSettings

    def __init__(out self, var api: TailscaleApi[Self.C], var settings: TailscaleSettings) raises NetworkError:
        """The mode over `api` with `settings`.

        Raises `Misconfigured` when the tag is not `tag:` and a name."""
        if not valid_tag(settings.tag):
            raise NetworkError.Misconfigured(
                "tailscale tag " + debug_quoted(settings.tag) + " must be \"tag:\" and letters, digits or '-'"
            )
        self._api = api^
        self._settings = settings^

    @staticmethod
    def for_client(
        var client: OAuthClient,
        var tag: String,
        var binary: Artifact,
        api_url: Optional[String],
        var clock: Self.C,
    ) raises NetworkError -> TailscaleMode[Self.C]:
        """The mode for a pool's `network` table: Tailscale's API at `api_url`
        when the table names one (a proxy, or a test), else at `API_BASE`; the
        credential's own tailnet; every call bounded by `API_TIMEOUT_NS`. Makes
        no request.

        Raises `Misconfigured` when the tag is not `tag:` and a name, or
        `api_url` is not an address the client can use."""
        var base = String(API_BASE)
        if api_url:
            base = api_url.value().copy()
        var api = TailscaleApi[Self.C](base, "-", client^, clock^, API_TIMEOUT_NS)
        return TailscaleMode[Self.C](api^, TailscaleSettings(tag, binary^))

    def write_to(self, mut writer: Some[Writer]):
        """Writes the API (its base and tailnet) and the tag, never a secret."""
        writer.write("TailscaleMode { api: ", self._api, ", tag: ", debug_quoted(self._settings.tag), ", .. }")

    def _steps(self, host: HostName) -> List[BootStep]:
        """The steps of one launch, with the auth key named by its slot."""
        var steps = List[BootStep]()
        steps.append(
            BootStep.Fetch(
                self._settings.binary.url.copy(), self._settings.binary.sha256.copy(), String(_ARCHIVE_PATH)
            )
        )
        steps.append(_run("tar -xzf " + String(_ARCHIVE_PATH) + " --strip-components=1 -C " + String(_BIN_DIR)))
        steps.append(BootStep.SecretFile(String(AUTH_KEY_PATH), SlotName(String(AUTH_KEY_SLOT))))
        steps.append(
            _run(
                "systemd-run --unit=tailscaled "
                + String(_BIN_DIR)
                + "/tailscaled --state="
                + String(_STATE_PATH)
            )
        )
        var wait = List[String]()
        wait.append("sh")
        wait.append("-c")
        wait.append(socket_wait_script())
        wait.append("sh")
        wait.append(String(SOCKET_PATH))
        steps.append(BootStep.Run(wait^))
        steps.append(
            _run(
                String(_BIN_DIR)
                + "/tailscale up --auth-key=file:"
                + String(AUTH_KEY_PATH)
                + " --hostname="
                + host.as_str()
                + " --accept-dns=true"
            )
        )
        steps.append(_run("rm -f -- " + String(AUTH_KEY_PATH)))
        return steps^

    def prepare(self, launch: LaunchCtx) raises NetworkError -> Contribution:
        """Mints one auth key for the launch and returns the steps that use it.

        Raises `KeyLifetime` when the launch's lifetime is under a second or
        over `MAX_KEY_VALID_FOR_NS`, before any call; otherwise the errors of
        `TailscaleApi.mint_key`."""
        var secs = launch.valid_for_ns // _SECOND_NS
        if secs == 0 or launch.valid_for_ns > MAX_KEY_VALID_FOR_NS:
            raise NetworkError.KeyLifetime(launch.valid_for_ns, MAX_KEY_VALID_FOR_NS // _SECOND_NS)
        var key = self._api.mint_key(self._settings.tag, key_description(launch.host.as_str()), secs)
        var secrets = List[SlotSecret]()
        secrets.append(SlotSecret(SlotName(String(AUTH_KEY_SLOT)), key^))
        return Contribution(self._steps(launch.host), secrets^)

    def describe(self, launch: LaunchCtx) -> List[BootStep]:
        """The steps of `prepare`, which name the key by its slot. Calls
        nothing."""
        return self._steps(launch.host)

    def check(self) raises NetworkError:
        """Exchanges the OAuth client for a token. Mints no key."""
        self._api.check()

    def forget(self, host: HostName) raises NetworkError:
        """Deletes the host's device, trying again up to `FORGET_ATTEMPTS`
        times in all while the failure may pass."""
        var attempts = 0
        while True:
            try:
                self._api.delete_devices(host.as_str(), self._settings.tag)
                return
            except e:
                attempts += 1
                if attempts >= FORGET_ATTEMPTS or not e.transient():
                    raise e^
