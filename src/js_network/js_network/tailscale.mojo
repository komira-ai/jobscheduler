# =============================================================================
# tailscale.mojo: the `tailscale` mode: the host joins a tailnet first, with an
# auth key minted for that launch.
#
# The port of `tailscale.rs` of `crates/js-lease-server/src/network`. A launch
# gets seven steps (fetch the build, unpack it, write the key file, start the
# daemon, wait for its socket, bring the host up, remove the key file) and one
# secret, the key, named by its slot. A copy of the mode is the same mode: it
# shares the API client's kept token.
# =============================================================================

from clock import Clock
from js_elastic import Artifact, BootStep, HostName, SlotName
from js_types import debug_quoted

from .address import cut
from .error import NetworkError
from .mode import Contribution, LaunchCtx, NetworkMode, SlotSecret
from .oauth import OAuthClient
from .tailscale_api import API_BASE, API_TIMEOUT_MS, FORGET_ATTEMPTS, TailscaleApi

# The slot the auth key fills.
comptime AUTH_KEY_SLOT: StaticString = "network.tailscale.authkey"
# Where the auth key is written on the host, and removed from after
# `tailscale up`.
comptime AUTH_KEY_PATH: StaticString = "/etc/jobscheduler/ts-authkey"
# The longest an auth key may be asked to stay valid, in seconds. A key is for
# one boot: minutes.
comptime MAX_KEY_VALID_FOR_SECS: Int = 3600
# The most characters Tailscale accepts in an auth key's description.
comptime KEY_DESCRIPTION_MAX: Int = 50
# Where `tailscaled` listens for `tailscale` by default; the wait polls for it.
comptime SOCKET_PATH: StaticString = "/var/run/tailscale/tailscaled.sock"
# How many one-second checks the wait makes for the socket before it fails the
# boot.
comptime SOCKET_WAIT_ATTEMPTS: Int = 30

# Where the Tailscale archive is downloaded to.
comptime _ARCHIVE_PATH: StaticString = "/usr/local/lib/tailscale.tgz"
# Where the binaries are unpacked to.
comptime _BIN_DIR: StaticString = "/usr/local/bin"
# Where `tailscaled` keeps its state.
comptime _STATE_PATH: StaticString = "/var/lib/tailscale/tailscaled.state"


@fieldwise_init
struct TailscaleSettings(Copyable, Movable, Writable):
    """What the mode needs besides an API client."""

    # The tag every launched host carries, such as `tag:js-agent`. The OAuth
    # client must be limited to it (the operator's part).
    var tag: String
    # The Tailscale static build to fetch: its URL and SHA-256.
    var binary: Artifact

    def write_to(self, mut writer: Some[Writer]):
        """Writes the tag and the artifact; neither holds a secret."""
        writer.write("TailscaleSettings { tag: ", debug_quoted(self.tag), ", binary: ", self.binary, " }")


def valid_tag(tag: String) -> Bool:
    """Whether `tag` is `tag:` and a name of letters, digits and `-`."""
    if not tag.startswith("tag:") or tag.byte_length() == 4:
        return False
    for b in tag.as_bytes()[4:]:
        var letter = (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A)
        var digit = b >= 0x30 and b <= 0x39
        if not (letter or digit or b == 0x2D):
            return False
    return True


def key_description(host: String) -> String:
    """The description of a launch's key: the host's name, cut to
    `KEY_DESCRIPTION_MAX` characters."""
    return cut(host, KEY_DESCRIPTION_MAX)


def _socket_wait_script() -> String:
    """The program of the socket wait: a constant, run as `sh -c <this> sh
    <socket>`, so the socket path is an argument (`$1`) and no value is ever
    spliced into the text. It checks once a second, at most
    `SOCKET_WAIT_ATTEMPTS` times, then logs and exits non-zero, which stops the
    boot under `set -eu`."""
    return String(
        'i=0; until [ -S "$1" ]; do i=$((i+1)); if [ "$i" -gt ',
        SOCKET_WAIT_ATTEMPTS,
        ' ]; then logger -t jobscheduler "tailscaled socket $1 not up after ',
        SOCKET_WAIT_ATTEMPTS,
        ' s"; exit 1; fi; sleep 1; done',
    )


def _run(*argv: String) -> BootStep:
    var args = List[String]()
    for arg in argv:
        args.append(arg.copy())
    return BootStep.Run(args^)


struct TailscaleMode[C: Clock & Copyable](NetworkMode, Writable):
    """The mode that joins hosts to a tailnet."""

    var _api: TailscaleApi[Self.C]
    var _settings: TailscaleSettings

    def __init__(out self, var api: TailscaleApi[Self.C], var settings: TailscaleSettings):
        self._api = api^
        self._settings = settings^

    @staticmethod
    def new(
        var api: TailscaleApi[Self.C], var settings: TailscaleSettings
    ) raises NetworkError -> Self:
        """The mode over `api` with `settings`. Raises
        `NetworkError.misconfigured` when the tag is not `tag:` and a name."""
        if not valid_tag(settings.tag):
            raise NetworkError.misconfigured(
                String(
                    "tailscale tag ",
                    debug_quoted(settings.tag),
                    " must be \"tag:\" and letters, digits or '-'",
                )
            )
        return Self(api^, settings^)

    @staticmethod
    def for_client(
        var client: OAuthClient,
        var tag: String,
        binary: Artifact,
        api_url: Optional[String],
        var clock: Self.C,
    ) raises NetworkError -> Self:
        """The mode for a pool's `network` table: Tailscale's API at `api_url`
        when the table names one (a proxy, or a test), else at `API_BASE`; the
        credential's own tailnet; every call bounded by `API_TIMEOUT_MS`.
        Makes no request. Raises `NetworkError.misconfigured` when the tag is
        not `tag:` and a name, or `api_url` is not an address the client can
        use."""
        var base = String(API_BASE)
        if api_url:
            base = api_url.value()
        var api = TailscaleApi[Self.C].new(base, "-", client^, clock^, API_TIMEOUT_MS)
        return Self.new(api^, TailscaleSettings(tag^, binary.copy()))

    def _steps(self, host: HostName) -> List[BootStep]:
        """The steps of one launch, with the auth key named by its slot."""
        var steps = List[BootStep]()
        steps.append(
            BootStep.Fetch(
                self._settings.binary.url.copy(),
                self._settings.binary.sha256.copy(),
                String(_ARCHIVE_PATH),
            )
        )
        steps.append(
            _run(
                "tar",
                "-xzf",
                String(_ARCHIVE_PATH),
                "--strip-components=1",
                "-C",
                String(_BIN_DIR),
            )
        )
        steps.append(BootStep.SecretFile(String(AUTH_KEY_PATH), SlotName(String(AUTH_KEY_SLOT))))
        steps.append(
            _run(
                "systemd-run",
                "--unit=tailscaled",
                String(_BIN_DIR, "/tailscaled"),
                String("--state=", _STATE_PATH),
            )
        )
        steps.append(_run("sh", "-c", _socket_wait_script(), "sh", String(SOCKET_PATH)))
        steps.append(
            _run(
                String(_BIN_DIR, "/tailscale"),
                "up",
                String("--auth-key=file:", AUTH_KEY_PATH),
                String("--hostname=", host.as_str()),
                "--accept-dns=true",
            )
        )
        steps.append(_run("rm", "-f", "--", String(AUTH_KEY_PATH)))
        return steps^

    def prepare(self, launch: LaunchCtx) raises NetworkError -> Contribution:
        """Mints one auth key for the launch and returns the steps that use
        it. Raises `NetworkError.key_lifetime` when the launch's lifetime is
        under a second or over `MAX_KEY_VALID_FOR_SECS`; otherwise the errors
        of `TailscaleApi.mint_key`."""
        var secs = launch.valid_for_ns // 1_000_000_000
        if secs == 0 or launch.valid_for_ns > UInt64(MAX_KEY_VALID_FOR_SECS) * 1_000_000_000:
            raise NetworkError.key_lifetime(launch.valid_for_ns, UInt64(MAX_KEY_VALID_FOR_SECS))
        var key = self._api.mint_key(
            self._settings.tag, key_description(launch.host.as_str()), secs
        )
        var secrets = List[SlotSecret]()
        secrets.append(SlotSecret(SlotName(String(AUTH_KEY_SLOT)), key^))
        return Contribution(self._steps(launch.host), secrets^)

    def describe(self, launch: LaunchCtx) -> List[BootStep]:
        """The steps of a launch, with the key not minted."""
        return self._steps(launch.host)

    def check(self) raises NetworkError:
        """Exchanges the OAuth client for a token. Mints no key."""
        self._api.check()

    def forget(self, host: HostName) raises NetworkError:
        """Deletes the host's device, trying again up to `FORGET_ATTEMPTS`
        times while the failure may pass."""
        var attempt = 1
        while True:
            try:
                self._api.delete_devices(host.as_str(), self._settings.tag)
                return
            except e:
                if attempt >= FORGET_ATTEMPTS or not e.transient():
                    raise e^
            attempt += 1

    def write_to(self, mut writer: Some[Writer]):
        """Writes the API client and the tag."""
        writer.write("TailscaleMode { api: ", self._api, ", tag: ", debug_quoted(self._settings.tag), ", .. }")
