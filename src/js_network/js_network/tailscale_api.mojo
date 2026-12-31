# =============================================================================
# tailscale_api.mojo: the Tailscale API calls the service makes: the OAuth
# access token, an auth key per launch, and the delete of a device.
#
# The port of crates/js-lease-server/src/network/tailscale_api.rs. The client
# follows no redirect, reads no proxy setting and holds no idle connection, so
# the credentials go to the one host named (`_http.mojo`). No error holds the
# body of an answer. What differs from the Rust crate:
#   - Time is `UInt64` nanoseconds on an injected `Clock` (komira's
#     `clock.Clock`), the token's expiry is on that clock, and the bound of a
#     call is `timeout_ns`.
#   - The access token is kept behind a lock in state a handle shares, so the
#     methods take `self`, as the Rust methods take `&self`.
#   - A transport failure says which stage failed in a fixed sentence; komira's
#     own words are not quoted, as they may name the host.
#   - The base URL is checked by hand: `https://` or `http://` and an authority
#     of a host and an optional port, nothing after it, no `user@`; an `http`
#     host must be loopback.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_alert import is_loopback_authority
from js_elastic import Secret
from js_types import debug_quoted
from json import parse_json_bytes, write_json_string
from sync import SpinMutex

from ._http import DELETE, GET, POST, Answer, call
from ._text import take_chars
from .mode import ApiFailure, NetworkError
from .oauth import OAuthClient

comptime API_BASE: StaticString = "https://api.tailscale.com"
"""The address of Tailscale's API."""

comptime API_TIMEOUT_NS: UInt64 = 10_000_000_000
"""The most time one request may take, connect and TLS included, in
nanoseconds."""

comptime ANSWER_LIMIT: Int = 8 * 1024 * 1024
"""The most bytes read from one answer. A longer answer is a transport
failure."""

comptime TOKEN_REFRESH_MARGIN_NS: UInt64 = 60_000_000_000
"""How long before an access token's expiry it is fetched again, in
nanoseconds."""

comptime FORGET_ATTEMPTS: Int = 3
"""How many times a device delete is tried when it fails in a way that may
pass."""

comptime QUOTED: Int = 200
"""The most characters of a transport failure's text that are kept."""

comptime _API = "/api/v2"
comptime _SECOND_NS: UInt64 = 1_000_000_000
comptime _HTTPS_PREFIX = 8
comptime _HTTP_PREFIX = 7


def path_segment(text: String) -> Bool:
    """Whether `text` can stand as one path segment: letters, digits, `.`, `_`
    and `-`, and not empty."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return False
    for i in range(len(bytes)):
        var b = bytes[i]
        var plain = (
            (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
            or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
            or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
            or b == UInt8(ord("."))
            or b == UInt8(ord("_"))
            or b == UInt8(ord("-"))
        )
        if not plain:
            return False
    return True


def loopback(host: String) -> Bool:
    """Whether `host` is `localhost` or an address literal on the loopback
    interface, with or without brackets."""
    if host == "localhost":
        return True
    var start = 0
    var end = host.byte_length()
    if host.startswith("["):
        start = 1
    if host.endswith("]"):
        end -= 1
    return is_loopback_authority(String(host[byte=start:end]))


def cut(text: String) -> String:
    """The first `QUOTED` characters of `text`."""
    return take_chars(text, QUOTED)


def _saturating_add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, or `UInt64.MAX` where the sum would wrap."""
    if b > UInt64.MAX - a:
        return UInt64.MAX
    return a + b


struct _Keep(Movable):
    """The access token and when it stops working, under a lock."""

    var mutex: SpinMutex
    var held: Bool
    var token: Secret
    var expires_ns: UInt64

    def __init__(out self):
        self.mutex = SpinMutex()
        self.held = False
        self.token = Secret("")
        self.expires_ns = 0


struct _Token(Movable):
    """The token endpoint's answer."""

    var access_token: String
    var expires_in: UInt64

    def __init__(out self, var access_token: String, expires_in: UInt64):
        self.access_token = access_token^
        self.expires_in = expires_in


struct _Device(Copyable, Movable):
    """One device of the list."""

    var id: String
    var hostname: String
    var tags: List[String]

    def __init__(out self, var id: String, var hostname: String, var tags: List[String]):
        self.id = id^
        self.hostname = hostname^
        self.tags = tags^


def _token_answer(body: List[UInt8]) raises -> _Token:
    """The token and its lifetime in seconds from the token endpoint's answer;
    raises when the answer is not a JSON object with a non-empty string
    `access_token` and a whole-number `expires_in`."""
    var doc = parse_json_bytes(body)
    var token = doc.get("access_token").as_string()
    var expires = doc.get("expires_in")
    if not expires.is_number() or not expires.is_integral_number():
        raise Error("expires_in is not a whole number")
    if token.byte_length() == 0:
        raise Error("access_token is empty")
    return _Token(token^, expires.as_uint64())


def _key_answer(body: List[UInt8]) raises -> String:
    """The key of the key endpoint's answer; raises when the answer is not a
    JSON object with a non-empty string `key`."""
    var key = parse_json_bytes(body).get("key").as_string()
    if key.byte_length() == 0:
        raise Error("key is empty")
    return key^


def _devices(body: List[UInt8]) raises -> List[_Device]:
    """The devices of the list answer; raises when the answer is not an object
    whose `devices` is an array of objects with a string `id`, and a string
    `hostname` and an array of string `tags` when they are there."""
    var doc = parse_json_bytes(body).get("devices")
    if not doc.is_array():
        raise Error("devices is not an array")
    var out = List[_Device]()
    for i in range(doc.array_len()):
        var one = doc.element_at(i)
        var id = one.get("id").as_string()
        var hostname = String("")
        if one.has("hostname"):
            hostname = one.get("hostname").as_string()
        var tags = List[String]()
        if one.has("tags"):
            var listed = one.get("tags")
            if not listed.is_array():
                raise Error("tags is not an array")
            for k in range(listed.array_len()):
                tags.append(listed.element_at(k).as_string())
        out.append(_Device(id^, hostname^, tags^))
    return out^


def _put(mut out: List[UInt8], text: String):
    """Appends the bytes of `text` to `out`."""
    out.extend(text.as_bytes())


def _key_request(tag: String, description: String, valid_for_secs: UInt64) -> List[UInt8]:
    """The JSON body of the request for a single-use, ephemeral, pre-approved
    key tagged `tag`, written with its keys in sorted order."""
    var out = List[UInt8]()
    _put(out, '{"capabilities":{"devices":{"create":{"ephemeral":true,"preauthorized":true,"reusable":false,"tags":[')
    write_json_string(out, tag)
    _put(out, ']}}},"description":')
    write_json_string(out, description)
    _put(out, ',"expirySeconds":' + String(valid_for_secs) + "}")
    return out^


def _text_bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    _put(out, text)
    return out^


def _authority_ok(authority: String) -> Bool:
    """Whether `authority` is a host, or a bracketed address, and then `:` and
    a port of digits when it names one: nothing else (no `user@`)."""
    var bytes = authority.as_bytes()
    if len(bytes) == 0:
        return False
    var host_end = len(bytes)
    var start = 0
    if bytes[0] == UInt8(ord("[")):
        var close = authority.find("]").or_else(-1)
        if close < 2:
            return False
        host_end = close + 1
        start = host_end
    else:
        for i in range(len(bytes)):
            var b = bytes[i]
            var name = (
                (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
                or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
                or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
                or b == UInt8(ord("."))
                or b == UInt8(ord("-"))
                or b == UInt8(ord("_"))
            )
            if b == UInt8(ord(":")):
                host_end = i
                start = i
                break
            if not name:
                return False
        if host_end == 0:
            return False
        if host_end == len(bytes):
            start = len(bytes)
    if start == len(bytes):
        return True
    if bytes[start] != UInt8(ord(":")) or start + 1 == len(bytes) or len(bytes) - start > 6:
        return False
    for i in range(start + 1, len(bytes)):
        if bytes[i] < UInt8(ord("0")) or bytes[i] > UInt8(ord("9")):
            return False
    return True


def _bare_host(authority: String) -> String:
    """The host of `authority` without its port."""
    if authority.startswith("["):
        return String(authority[byte=0 : authority.find("]").or_else(-1) + 1])
    var colon = authority.find(":").or_else(-1)
    if colon < 0:
        return authority.copy()
    return String(authority[byte=0:colon])


struct TailscaleApi[C: Clock](Movable, Writable):
    """The client of one tailnet, bound to one base URL and one OAuth client.
    The access token is kept until `TOKEN_REFRESH_MARGIN_NS` before it expires,
    by the injected clock."""

    var _base: String
    var _tailnet: String
    var _https: Bool
    var _client: OAuthClient
    var _clock: Self.C
    var _timeout_ns: UInt64
    var _keep: ArcPointer[_Keep]

    def __init__(
        out self,
        base_url: String,
        tailnet: String,
        var client: OAuthClient,
        var clock: Self.C,
        timeout_ns: UInt64,
    ) raises NetworkError:
        """The client for `tailnet` (`-` is the credential's own), at
        `base_url`: `https://host`, or `http://` with a loopback host for a test
        server. Every request is answered or fails within `timeout_ns`.

        Raises `Misconfigured` when the base URL is not of that form (its words
        never repeat the URL, which may carry a password) or the tailnet cannot
        stand in a path."""
        var prefix = 0
        if base_url.startswith("https://"):
            prefix = _HTTPS_PREFIX
        elif base_url.startswith("http://"):
            prefix = _HTTP_PREFIX
        var authority = String(base_url[byte = prefix : base_url.byte_length()])
        var usable = prefix > 0 and _authority_ok(authority)
        if usable and prefix == _HTTP_PREFIX:
            usable = loopback(_bare_host(authority))
        if not usable:
            raise NetworkError.Misconfigured(
                "api_url must be https://host[:port], or http:// with a loopback host, with no path or credentials"
            )
        if not path_segment(tailnet):
            raise NetworkError.Misconfigured(
                "tailnet " + debug_quoted(tailnet) + " must be letters, digits, '.', '_' or '-'"
            )
        self._base = base_url.copy()
        self._tailnet = tailnet.copy()
        self._https = prefix == _HTTPS_PREFIX
        self._client = client^
        self._clock = clock^
        self._timeout_ns = timeout_ns
        self._keep = ArcPointer[_Keep](_Keep())

    def write_to(self, mut writer: Some[Writer]):
        """Writes the base URL and the tailnet, never the client or a token."""
        writer.write(
            "TailscaleApi { base: ", debug_quoted(self._base), ", tailnet: ", debug_quoted(self._tailnet), ", .. }"
        )

    def _send(
        self, verb: Int, path: String, bearer: String, content_type: String, body: List[UInt8]
    ) raises ApiFailure -> List[UInt8]:
        """The body of the success of one call to `path`, sent with the
        `Authorization` header `bearer` and the `Content-Type` `content_type`
        when they are not empty, or the failure the status or the transport
        shows. A 401 drops the kept token: it was revoked or is no longer
        good."""
        var names = List[String]()
        var values = List[String]()
        if bearer.byte_length() > 0:
            names.append("authorization")
            values.append(bearer)
        names.append("accept")
        values.append("application/json")
        if content_type.byte_length() > 0:
            names.append("content-type")
            values.append(content_type)
        var answer = call(
            verb, self._base + _API + path, self._https, self._timeout_ns, names, values, body, ANSWER_LIMIT
        )
        var status = answer.status
        if status >= 200 and status <= 299:
            var body = List[UInt8]()
            swap(body, answer.body)
            return body^
        if status == 401:
            ref keep = self._keep[]
            keep.mutex.lock()
            keep.held = False
            keep.mutex.unlock()
            raise ApiFailure.Rejected(status)
        if status >= 400 and status <= 499:
            raise ApiFailure.Rejected(status)
        if status >= 500 and status <= 599:
            raise ApiFailure.Unavailable(status)
        raise ApiFailure.Unexpected(status)

    def _bearer(self) raises ApiFailure -> String:
        """The `Authorization` header value for the access token, fetching one
        when none is kept or the kept one is within `TOKEN_REFRESH_MARGIN_NS` of
        its expiry."""
        var now = self._clock.now_ns()
        var header = String("")
        ref keep = self._keep[]
        # The lock is not held across the request: `_send` takes it to drop a token.
        keep.mutex.lock()
        if keep.held and _saturating_add(now, TOKEN_REFRESH_MARGIN_NS) < keep.expires_ns:
            header = "Bearer " + keep.token.expose()
        keep.mutex.unlock()
        if header.byte_length() > 0:
            return header^
        var grant = self._client.grant_body()
        var body = _text_bytes(grant.expose())
        var sent = self._send(POST, "/oauth/token", "", "application/x-www-form-urlencoded", body)
        var answer: _Token
        try:
            answer = _token_answer(sent)
        except _:
            raise ApiFailure.Malformed()
        header = "Bearer " + answer.access_token
        var token = answer.access_token.copy()
        var lifetime = UInt64.MAX
        if answer.expires_in <= UInt64.MAX // _SECOND_NS:
            lifetime = answer.expires_in * _SECOND_NS
        keep.mutex.lock()
        keep.held = True
        keep.token = Secret(token^)
        keep.expires_ns = _saturating_add(now, lifetime)
        keep.mutex.unlock()
        return header^

    def check(self) raises NetworkError:
        """Exchanges the OAuth client for an access token, or keeps the one it
        has. Creates nothing in the tailnet.

        Raises `Credentials` when the exchange fails."""
        try:
            _ = self._bearer()
        except failure:
            raise NetworkError.Credentials(failure^)

    def mint_key(self, tag: String, description: String, valid_for_secs: UInt64) raises NetworkError -> Secret:
        """Creates one auth key: single-use, ephemeral, pre-approved, tagged
        `tag`, valid for `valid_for_secs` seconds. The key is returned once and
        held as a `Secret`.

        Raises `Credentials` when there is no access token and `KeyMint` when
        the key cannot be created."""
        var bearer = String("")
        try:
            bearer = self._bearer()
        except failure:
            raise NetworkError.Credentials(failure^)
        var sent = List[UInt8]()
        try:
            sent = self._send(
                POST,
                "/tailnet/" + self._tailnet + "/keys",
                bearer,
                "application/json",
                _key_request(tag, description, valid_for_secs),
            )
        except failure:
            raise NetworkError.KeyMint(failure^)
        var key = String("")
        try:
            key = _key_answer(sent)
        except _:
            raise NetworkError.KeyMint(ApiFailure.Malformed())
        return Secret(key^)

    def delete_devices(self, hostname: String, tag: String) raises NetworkError:
        """Deletes every device of the tailnet whose hostname is `hostname` and
        whose tags include `tag`: a device that only shares the name is not
        ours and is left alone. A device that is already gone is not an error,
        so a repeat of a delete that happened succeeds.

        Raises `Credentials` when there is no access token and `DeviceDelete`
        when the list or a delete fails."""
        var bearer = String("")
        try:
            bearer = self._bearer()
        except failure:
            raise NetworkError.Credentials(failure^)
        var listed = List[UInt8]()
        try:
            listed = self._send(GET, "/tailnet/" + self._tailnet + "/devices", bearer, "", List[UInt8]())
        except failure:
            raise NetworkError.DeviceDelete(failure^)
        var devices = List[_Device]()
        try:
            devices = _devices(listed)
        except _:
            raise NetworkError.DeviceDelete(ApiFailure.Malformed())
        for ref device in devices:
            if device.hostname != hostname or tag not in device.tags:
                continue
            if not path_segment(device.id):
                raise NetworkError.DeviceDelete(ApiFailure.Malformed())
            try:
                _ = self._send(DELETE, "/device/" + device.id, bearer, "", List[UInt8]())
            except failure:
                if failure != ApiFailure.Rejected(404):
                    raise NetworkError.DeviceDelete(failure^)
