# =============================================================================
# tailscale_api.mojo: the Tailscale API calls the service makes: the OAuth
# access token, an auth key per launch, and the delete of a device.
#
# The port of `tailscale_api.rs` of `crates/js-lease-server/src/network`. The
# client follows no redirect, reads no proxy setting and holds no idle
# connection (`Exchange` builds a client per request), so the credentials go to
# the one host named. No error holds the body of an answer. The access token is
# kept until `TOKEN_REFRESH_MARGIN_NS` before it expires, by the injected
# clock; a copy of the client is the same client and shares the kept token.
#
# What differs from the Rust crate: the token answer is read by komira's
# `oauth` package, so it must say `"token_type":"Bearer"` and an `expires_in`
# of 1 to 86,400 seconds, and is at most 65,536 bytes.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from http_core.codec.types import HttpMethod
from js_elastic import Secret
from js_types import debug_quoted
from json import JsonValue, parse_json_value
from oauth import parse_token_response
from sync import SpinMutex

from .address import cut, parse_base, path_segment
from .error import ApiFailure, NetworkError
from .http import Answer, Exchange, classify
from .oauth import OAuthClient

# The address of Tailscale's API.
comptime API_BASE: StaticString = "https://api.tailscale.com"
# The most time one request may take, connect and TLS included, in milliseconds.
comptime API_TIMEOUT_MS: Int = 10_000
# How long before an access token's expiry it is fetched again, in nanoseconds.
comptime TOKEN_REFRESH_MARGIN_NS: UInt64 = 60_000_000_000
# How many times a device delete is tried when it fails in a way that may pass.
comptime FORGET_ATTEMPTS: Int = 3

# The path every call lives under.
comptime _API: StaticString = "/api/v2"


struct _State(Movable):
    """What the copies of one client share: the OAuth client and the kept
    access token."""

    var mutex: SpinMutex
    var client: OAuthClient
    var has_token: Bool
    var token: Secret
    var expires_ns: UInt64

    def __init__(out self, var client: OAuthClient):
        self.mutex = SpinMutex()
        self.client = client^
        self.has_token = False
        self.token = Secret(String())
        self.expires_ns = 0


@fieldwise_init
struct _Device(Copyable, Movable):
    """One device of the list, and whether it carries the tag asked for."""

    var id: String
    var hostname: String
    var tagged: Bool


def _devices(body: String, tag: String) raises -> List[_Device]:
    """The devices of the list `body`; raises when it is not a list of
    devices."""
    var found = List[_Device]()
    var list = parse_json_value(body).get("devices")
    if not list.is_array():
        raise Error("devices is not a list")
    for i in range(list.array_len()):
        var device = list.element_at(i)
        var id = device.get("id").as_string()
        var hostname = String()
        if device.has("hostname"):
            hostname = device.get("hostname").as_string()
        var tagged = False
        if device.has("tags"):
            var tags = device.get("tags")
            if not tags.is_array():
                raise Error("tags is not a list")
            for j in range(tags.array_len()):
                if tags.element_at(j).as_string() == tag:
                    tagged = True
        found.append(_Device(id^, hostname^, tagged))
    return found^


struct TailscaleApi[C: Clock & Copyable](Copyable, Movable, Writable):
    """The client of one tailnet, bound to one base URL and one OAuth client.
    The access token is kept until `TOKEN_REFRESH_MARGIN_NS` before it
    expires, by the clock. Written with its base URL and tailnet only."""

    var _exchange: Exchange
    var _base: String
    var _tailnet: String
    var _clock: Self.C
    var _state: ArcPointer[_State]

    def __init__(
        out self,
        var exchange: Exchange,
        var base: String,
        var tailnet: String,
        var client: OAuthClient,
        var clock: Self.C,
    ):
        self._exchange = exchange^
        self._base = base^
        self._tailnet = tailnet^
        self._clock = clock^
        self._state = ArcPointer[_State](_State(client^))

    @staticmethod
    def new(
        base_url: String, tailnet: String, var client: OAuthClient, var clock: Self.C, timeout_ms: Int
    ) raises NetworkError -> Self:
        """The client for `tailnet` (`-` is the credential's own), at
        `base_url`: `https://host`, or `http://` with a loopback host for a
        test server. Every request is answered or fails within `timeout_ms`
        milliseconds. Raises `NetworkError.misconfigured` when the base URL is
        not of that form or the tailnet cannot stand in a path."""
        var base = parse_base(base_url)
        if not path_segment(tailnet):
            raise NetworkError.misconfigured(
                String(
                    "tailnet ",
                    debug_quoted(tailnet),
                    " must be letters, digits, '.', '_' or '-'",
                )
            )
        return Self(Exchange(base.https, base.base.copy(), timeout_ms), base.base.copy(), tailnet, client^, clock^)

    def _send(
        self,
        method: HttpMethod,
        path: String,
        bearer: Optional[String],
        content_type: Optional[String],
        body: Optional[String],
    ) raises ApiFailure -> String:
        """The body of a success, or the failure the status or the transport
        shows. A 401 drops the kept token: it was revoked or is no longer
        good."""
        var answer = Optional[Answer]()
        try:
            answer = Optional(self._exchange.send(method, String(_API, path), bearer, content_type, body))
        except e:
            raise ApiFailure.transport(cut(String(e)))
        ref got = answer.value()
        var failure = classify(got.status)
        if failure:
            if got.status == 401:
                ref state = self._state[]
                state.mutex.lock()
                state.has_token = False
                state.mutex.unlock()
            raise failure.take()
        return got.body.copy()

    def _fetch(self, now_ns: UInt64, grant: Secret) raises ApiFailure -> String:
        """Exchanges the OAuth client for an access token and keeps it;
        returns the `Authorization` header value."""
        var body = self._send(
            HttpMethod.post(),
            String("/oauth/token"),
            None,
            Optional[String]("application/x-www-form-urlencoded"),
            Optional[String](grant.expose()),
        )
        var access = String()
        var lives_ns = UInt64(0)
        try:
            var parsed = parse_token_response(body)
            access = parsed.access_token.copy()
            lives_ns = UInt64(parsed.expires_in) * 1_000_000_000
        except:
            raise ApiFailure.malformed()
        ref state = self._state[]
        state.mutex.lock()
        state.token = Secret(access.copy())
        state.expires_ns = now_ns + lives_ns
        state.has_token = True
        state.mutex.unlock()
        return String("Bearer ", access)

    def _bearer(self) raises NetworkError -> String:
        """The `Authorization` header value for the access token, fetching one
        when none is kept or the kept one is within the refresh margin of its
        expiry. The lock is not held across the request."""
        var now = self._clock.now_ns()
        ref state = self._state[]
        var kept = Optional[String]()
        state.mutex.lock()
        if state.has_token and now + TOKEN_REFRESH_MARGIN_NS < state.expires_ns:
            kept = Optional[String](String("Bearer ", state.token.expose()))
        state.mutex.unlock()
        if kept:
            return kept.take()
        var grant = state.client.grant_body()
        try:
            return self._fetch(now, grant)
        except failure:
            raise NetworkError.credentials(failure^)

    def check(self) raises NetworkError:
        """Exchanges the OAuth client for an access token, or keeps the one it
        has. Creates nothing in the tailnet. Raises
        `NetworkError.credentials` when the exchange fails."""
        _ = self._bearer()

    def mint_key(
        self, tag: String, description: String, valid_for_secs: UInt64
    ) raises NetworkError -> Secret:
        """Creates one auth key: single-use, ephemeral, pre-approved, tagged
        `tag`, valid for `valid_for_secs` seconds. The key is returned once,
        held as a `Secret`. Raises `NetworkError.credentials` when there is no
        access token and `NetworkError.key_mint` when the key cannot be
        created."""
        var bearer = self._bearer()
        var request = String(
            '{"capabilities":{"devices":{"create":{"reusable":false,"ephemeral":true,"preauthorized":true,"tags":[',
            JsonValue.from_string(tag.copy()).serialize(),
            ']}}},"expirySeconds":',
            valid_for_secs,
            ',"description":',
            JsonValue.from_string(description.copy()).serialize(),
            "}",
        )
        var answer = String()
        try:
            answer = self._send(
                HttpMethod.post(),
                String("/tailnet/", self._tailnet, "/keys"),
                Optional[String](bearer),
                Optional[String]("application/json"),
                Optional[String](request^),
            )
        except failure:
            raise NetworkError.key_mint(failure^)
        var key = String()
        try:
            key = parse_json_value(answer).get("key").as_string()
        except:
            raise NetworkError.key_mint(ApiFailure.malformed())
        if key.byte_length() == 0:
            raise NetworkError.key_mint(ApiFailure.malformed())
        return Secret(key^)

    def delete_devices(self, hostname: String, tag: String) raises NetworkError:
        """Deletes every device of the tailnet whose hostname is `hostname`
        and whose tags include `tag`: a device that only shares the name is
        not ours and is left alone. A device that is already gone is not an
        error, so a repeat of a delete that happened succeeds. Raises
        `NetworkError.credentials` when there is no access token and
        `NetworkError.device_delete` when the list or a delete fails."""
        var bearer = self._bearer()
        var listed = String()
        try:
            listed = self._send(
                HttpMethod.get(),
                String("/tailnet/", self._tailnet, "/devices"),
                Optional[String](bearer),
                None,
                None,
            )
        except failure:
            raise NetworkError.device_delete(failure^)
        var devices = List[_Device]()
        try:
            devices = _devices(listed, tag)
        except:
            raise NetworkError.device_delete(ApiFailure.malformed())
        for device in devices:
            if device.hostname != hostname or not device.tagged:
                continue
            if not path_segment(device.id):
                raise NetworkError.device_delete(ApiFailure.malformed())
            var gone = False
            try:
                _ = self._send(
                    HttpMethod.delete(),
                    String("/device/", device.id),
                    Optional[String](bearer),
                    None,
                    None,
                )
            except failure:
                gone = failure.kind == ApiFailure.REJECTED and failure.status == 404
                if not gone:
                    raise NetworkError.device_delete(failure^)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the base URL and the tailnet, and no more."""
        writer.write(
            "TailscaleApi { base: ",
            debug_quoted(self._base),
            ", tailnet: ",
            debug_quoted(self._tailnet),
            ", .. }",
        )
