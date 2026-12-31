# =============================================================================
# publish.mojo: publishing an artifact to a registry, and the sign-in it
# needs.
#
# The port of crates/js-oci/src/push.rs and of the parts of client.rs a publish
# uses (the Bearer challenge, the token request, the repository's URLs). What
# differs from Rust: the transport is the `OciTransport` seam (blocking, no
# redirects, no timeouts), a refused address is judged for a registry or a
# token endpoint that is an IP literal, before the request is sent, and the
# token is asked for in the one scope a publish needs (`pull,push`).
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from http_core.codec.types import HTTP_METHOD_GET, HTTP_METHOD_POST, HTTP_METHOD_PUT
from json import JsonValue, parse_json_bytes
from oci import query_escape
from oci.oci_transport import OciRequest, OciResponse, OciTransport

from .credentials import Credentials
from .digest import Digest, Tag
from .error import (
    OciError,
    auth_error,
    realm_error,
    status_error,
    tag_held_error,
    too_large_error,
    upload_error,
)
from .ip import IpAddress, _split
from .location import Authority, HTTP_PORT, HTTPS_PORT, Location
from .manifest import Descriptor, Kind, Manifest
from .policy import Policy
from .source import BundleSource, ListSink, fetch_config
from .text import escape, scheme_byte, shown, url_shown
from .transport import transport_failure

comptime _OCTET_STREAM: String = "application/octet-stream"
comptime _TOKEN_LIMIT: Int = 64 << 10


struct Published(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a publish did."""

    var _v: Int

    def __init__(out self, *, _v: Int):
        self._v = _v

    comptime PUSHED = Published(_v=0)
    """The blobs and the manifest were sent and the tag now names the manifest."""
    comptime ALREADY_THERE = Published(_v=1)
    """The tag already names this manifest; nothing was sent but the lookup."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


# ---- text helpers ----


def _is_space(b: UInt8) -> Bool:
    return b == UInt8(32) or (b >= UInt8(9) and b <= UInt8(13))


def _ltrim(text: String) -> String:
    var bytes = text.as_bytes()
    var at = 0
    while at < len(bytes) and _is_space(bytes[at]):
        at += 1
    return String(text[byte = at : len(bytes)])


def _trim(text: String) -> String:
    var bytes = text.as_bytes()
    var end = len(bytes)
    while end > 0 and _is_space(bytes[end - 1]):
        end -= 1
    return _ltrim(String(text[byte=0:end]))


def _ltrim_commas(text: String) -> String:
    var bytes = text.as_bytes()
    var at = 0
    while at < len(bytes) and bytes[at] == UInt8(ord(",")):
        at += 1
    return String(text[byte = at : len(bytes)])


struct _Challenge(Copyable, Movable):
    """The parameters of a `WWW-Authenticate: Bearer` challenge."""

    var realm: String
    var service: Optional[String]
    var scope: Optional[String]

    def __init__(out self, var realm: String, var service: Optional[String], var scope: Optional[String]):
        self.realm = realm^
        self.service = service^
        self.scope = scope^


def _parse_challenge(header: String) raises OciError -> _Challenge:
    """Reads the Bearer challenge `header`: the scheme in any case, then the
    `key=value` and `key="quoted, value"` pairs, the keys in any case."""
    var space = header.find(" ").or_else(-1)
    var scheme = header.copy()
    var rest = String()
    if space >= 0:
        scheme = String(header[byte=0:space])
        rest = String(header[byte = space + 1 : header.byte_length()])
    if scheme.lower() != "bearer":
        raise auth_error(
            "the registry asks for " + shown(scheme) + " authentication; only Bearer tokens are supported"
        )
    var realm = Optional[String]()
    var service = Optional[String]()
    var scope = Optional[String]()
    rest = _ltrim(rest)
    while True:
        var eq = rest.find("=").or_else(-1)
        if eq < 0:
            break
        var key = _trim(_ltrim_commas(_trim(String(rest[byte=0:eq])))).lower()
        var after = String(rest[byte = eq + 1 : rest.byte_length()])
        var value = String()
        var tail = String()
        if after.startswith('"'):
            var quoted = String(after[byte = 1 : after.byte_length()])
            var close = quoted.find('"').or_else(-1)
            if close >= 0:
                value = String(quoted[byte=0:close])
                tail = String(quoted[byte = close + 1 : quoted.byte_length()])
            else:
                value = quoted^
        else:
            var comma = after.find(",").or_else(-1)
            if comma >= 0:
                value = String(after[byte=0:comma])
                tail = String(after[byte = comma + 1 : after.byte_length()])
            else:
                value = after^
        value = _trim(value)
        if key == "realm":
            realm = value^
        elif key == "service":
            service = value^
        elif key == "scope":
            scope = value^
        rest = _ltrim(_ltrim_commas(_ltrim(tail)))
    if not realm:
        raise auth_error("the challenge has no realm")
    return _Challenge(realm.take(), service^, scope^)


def _has_scheme(reference: String) -> Bool:
    var colon = reference.find(":").or_else(-1)
    if colon <= 0:
        return False
    var bytes = reference.as_bytes()
    var first = bytes[0]
    var alpha = (first >= UInt8(ord("a")) and first <= UInt8(ord("z"))) or (
        first >= UInt8(ord("A")) and first <= UInt8(ord("Z"))
    )
    if not alpha:
        return False
    for i in range(1, colon):
        if not scheme_byte(bytes[i]):
            return False
    return True


def _remove_dot_segments(path: String) -> String:
    """`path` (which begins with `/`) without its `.` and `..` segments (RFC
    3986 section 5.2.4); a path that ends in a dot segment ends in a slash."""
    var all = _split(path, UInt8(ord("/")))
    var out = List[String]()
    var last = len(all) - 1
    for at in range(1, len(all)):
        var part = all[at].copy()
        if part == ".":
            pass
        elif part == "..":
            if len(out) > 0:
                _ = out.pop()
        else:
            out.append(part.copy())
        if at == last and (part == "." or part == ".."):
            out.append(String())
    var joined = String()
    for i in range(len(out)):
        if i > 0:
            joined += "/"
        joined += out[i]
    return "/" + joined


struct _Parts(Copyable, Movable):
    """The scheme, authority text, path and query of an absolute URL."""

    var scheme: String
    var authority: String
    var path: String
    var query: Optional[String]

    def __init__(out self, var scheme: String, var authority: String, var path: String, var query: Optional[String]):
        self.scheme = scheme^
        self.authority = authority^
        self.path = path^
        self.query = query^


def _parts(url: String) -> Optional[_Parts]:
    """The parts of `url` (`scheme://authority/path?query`, a fragment
    dropped); none for a text that is not an absolute URL."""
    var at = url.find("://").or_else(-1)
    if at <= 0:
        return None
    var scheme = String(url[byte=0:at])
    var rest = String(url[byte = at + 3 : url.byte_length()])
    var hash = rest.find("#").or_else(-1)
    if hash >= 0:
        var _cut = String(rest[byte=0:hash])
        rest = _cut^
    var bytes = rest.as_bytes()
    var end = 0
    while end < len(bytes) and bytes[end] != UInt8(ord("/")) and bytes[end] != UInt8(ord("?")):
        end += 1
    var authority = String(rest[byte=0:end])
    var tail = String(rest[byte = end : len(bytes)])
    var query = Optional[String]()
    var path = tail.copy()
    var q = tail.find("?").or_else(-1)
    if q >= 0:
        path = String(tail[byte=0:q])
        query = String(tail[byte = q + 1 : tail.byte_length()])
    if path.byte_length() == 0:
        path = "/"
    return _Parts(scheme^, authority^, path^, query^)


def _resolve(base: String, location: String) -> String:
    """`location` as a reference from the absolute URL `base` (RFC 3986): an
    absolute URL, a network path, an absolute path, a relative path, or a bare
    query. The fragment is dropped, dot segments are removed. Whether the
    result points where it may is for the caller's checks."""
    var loc = location.copy()
    var hash = loc.find("#").or_else(-1)
    if hash >= 0:
        var _cut = String(loc[byte=0:hash])
        loc = _cut^
    if _has_scheme(loc):
        return loc^
    var parts = _parts(base)
    if not parts:
        return loc^
    var from_base = parts.take()
    if loc.startswith("//"):
        return from_base.scheme + ":" + loc
    var path = loc.copy()
    var query = Optional[String]()
    var q = loc.find("?").or_else(-1)
    if q >= 0:
        path = String(loc[byte=0:q])
        query = String(loc[byte = q + 1 : loc.byte_length()])
    var merged: String
    if path.byte_length() == 0:
        merged = from_base.path.copy()
    elif path.startswith("/"):
        merged = _remove_dot_segments(path)
    else:
        var slash = from_base.path.rfind("/").or_else(-1)
        var dir = String("/")
        if slash >= 0:
            dir = String(from_base.path[byte = 0 : slash + 1])
        merged = _remove_dot_segments(dir + path)
    if not query and path.byte_length() == 0:
        query = from_base.query.copy()
    var out = from_base.scheme + "://" + from_base.authority + merged
    if query:
        out += "?" + query.value()
    return out^


def _uri_chars_ok(text: String) -> Bool:
    """Whether `text` has only the characters a URI may: no space, control,
    non-ASCII byte, nor one of `"<>\\^`{|}`."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var b = bytes[i]
        if b <= UInt8(32) or b >= UInt8(127):
            return False
        if (
            b == UInt8(ord('"'))
            or b == UInt8(ord("<"))
            or b == UInt8(ord(">"))
            or b == UInt8(ord("\\"))
            or b == UInt8(ord("^"))
            or b == UInt8(ord("`"))
            or b == UInt8(ord("{"))
            or b == UInt8(ord("|"))
            or b == UInt8(ord("}"))
        ):
            return False
    return True


def _header_of(response: OciResponse, name: String) -> Optional[String]:
    """The value of the response header `name` (any case), if it has one."""
    for i in range(len(response.header_names)):
        if response.header_names[i].lower() == name:
            return response.header_values[i].copy()
    return None


struct Repository[T: OciTransport](Movable):
    """A repository of a registry, reached over `transport` as the policy
    allows: where an artifact is published to."""

    var transport: Self.T
    """What the requests go over; a test reads the registry it fakes."""
    var plain: Bool
    """Whether the repository is reached over plain http (a loopback entry
    that says so)."""
    var _policy: Policy
    var _location: Location
    var _credentials: Optional[Credentials]
    var _token: Optional[String]

    def __init__(out self, var policy: Policy, var location: Location, var transport: Self.T) raises OciError:
        """The repository `location`, which `policy` must admit.

        Raises:
            `OciError` of kind `NOT_ALLOWED` when no entry of the policy
            admits `location`. (The toolchain's compiler crashes on this
            constructor where its error propagates into a function that
            raises untyped `Error`: call it in a function declared
            `raises OciError`, or in a `try` whose body raises nothing else.)
        """
        self.plain = policy.plain_http(location)
        self._credentials = policy.credentials(location)
        self._token = None
        self.transport = transport^
        self._location = location.copy()
        self._policy = policy.copy()
        try:
            self._policy.admit(location)
        except e:
            raise e^

    def _default_port(self) -> UInt16:
        if self.plain:
            return HTTP_PORT
        return HTTPS_PORT

    def _scheme(self) -> String:
        if self.plain:
            return "http"
        return "https"

    def _url(self, kind: String, reference: String) -> String:
        return (
            self._scheme() + "://" + self._location.endpoint().header_or(self._default_port())
            + "/v2/" + self._location.repository() + "/" + kind + "/" + reference
        )

    def _guard(self, registry: String) raises OciError:
        """Refuses a request to an IP literal whose address class the policy
        does not exempt for that host."""
        var authority = Authority.parse(registry)
        if not authority:
            return
        var ip = IpAddress.parse(authority.value().host())
        if not ip:
            return
        self._policy.address_ok(authority.value(), ip.value())

    def _send(
        mut self,
        method: UInt8,
        url: String,
        accept: String,
        content_type: String,
        body: List[UInt8],
        bearer: Bool,
        authorization: String,
    ) raises OciError -> OciResponse:
        """One request to `url`, the transport's failure worded as a refusal."""
        var parts = _parts(url)
        if not parts:
            raise transport_failure(url, "not an absolute URL")
        var p = parts.take()
        var authority = Authority.of_url(url, self._default_port())
        if not authority:
            raise transport_failure(url, "no host")
        var registry = authority.value().header_or(self._default_port())
        self._guard(registry)
        var path = p.path.copy()
        if p.query:
            path += "?" + p.query.value()
        var request = OciRequest(method, registry^, path^)
        if accept.byte_length() > 0:
            request.with_header("accept", accept.copy())
        if content_type.byte_length() > 0:
            request.with_header("content-type", content_type.copy())
        if bearer and self._token:
            request.with_header("authorization", "Bearer " + self._token.value())
        elif authorization.byte_length() > 0:
            request.with_header("authorization", authorization.copy())
        if len(body) > 0:
            request.with_body(body.copy())
        try:
            # The transport runs on its caller's reactor: each request gets a blocking runtime of its own, as
            # it had when the transport started one per request.
            var rt = BlockingRuntime[NoopSink].new(NoopSink(_placeholder=UInt8(0)))
            ref reactor = rt.reactor()
            return self.transport.send[BlockingRuntime[NoopSink]](request^, reactor)
        except e:
            raise transport_failure(url, String(e))

    def _call(
        mut self, method: UInt8, url: String, accept: String, content_type: String, body: List[UInt8]
    ) raises OciError -> OciResponse:
        """Sends the request to `url`, answering a Bearer challenge once, and
        returns the response whatever its status but 401."""
        var challenged = False
        while True:
            var response = self._send(method, url, accept, content_type, body, True, String())
            if response.status != 401:
                return response^
            var what = url_shown(url)
            if challenged:
                raise auth_error(what + ": the registry refused the token it issued")
            challenged = True
            var challenge = _header_of(response, "www-authenticate")
            if not challenge:
                raise auth_error(what + ": 401 with no WWW-Authenticate")
            self._token = self._fetch_token(challenge.value())

    def _token_url(self, params: _Challenge, mut realm_out: Authority) raises OciError -> String:
        """The URL to ask for a token: the realm must be an https URL (http
        with exactly the registry's authority for a plain entry) on the
        registry's host or a listed one."""
        var base = params.realm.copy()
        var hash = base.find("#").or_else(-1)
        if hash >= 0:
            var _cut = String(base[byte=0:hash])
            base = _cut^
        if not _uri_chars_ok(base):
            raise realm_error(params.realm)
        var parts = _parts(base)
        if not parts:
            raise realm_error(params.realm)
        var uri = parts.take()
        var scheme = self._scheme()
        var found = Authority.of_url(base, self._default_port())
        if not found or uri.scheme.lower() != scheme:
            raise realm_error(params.realm)
        var realm = found.take()
        var endpoint = self._location.endpoint()
        if self.plain:
            if realm != endpoint:
                raise realm_error(params.realm)
        elif not self._policy.realm_ok(realm, endpoint):
            raise realm_error(params.realm)
        var query = String()
        if uri.query:
            query += uri.query.value() + "&"
        if params.service:
            query += "service=" + query_escape(params.service.value()) + "&"
        query += "scope=" + query_escape("repository:" + self._location.repository() + ":pull,push")
        var url = scheme + "://" + realm.header_or(self._default_port()) + uri.path + "?" + query
        realm_out = realm^
        return url^

    def _fetch_token(mut self, challenge: String) raises OciError -> String:
        """The token a Bearer `challenge` asks for: asked anonymously, or with
        the entry's credentials when the realm is the registry's own host."""
        var params = _parse_challenge(challenge)
        var realm = Authority(String(), 0)
        var url = self._token_url(params, realm)
        var what = url_shown(url)
        var authorization = String()
        if self._credentials and not self.plain and realm == self._location.endpoint():
            authorization = self._credentials.value().header()
        var response = self._send(HTTP_METHOD_GET, url, "", "", List[UInt8](), False, authorization)
        if response.status < 200 or response.status > 299:
            raise status_error(url, response.status)
        var body = response.take_body()
        if len(body) > _TOKEN_LIMIT:
            raise too_large_error(what, UInt64(_TOKEN_LIMIT))
        return _token_of(body, what)

    def _tagged(mut self, tag: Tag, kind: Kind) raises OciError -> Optional[Digest]:
        """The digest of the manifest the registry holds under `tag`, or none
        when it answers 404."""
        var url = self._url("manifests", tag.as_str())
        var response = self._call(HTTP_METHOD_GET, url, kind.accept(), "", List[UInt8]())
        if response.status == 404:
            return None
        if response.status < 200 or response.status > 299:
            raise status_error(url, response.status)
        var body = response.take_body()
        if UInt64(len(body)) > kind.limits.manifest:
            raise too_large_error(url_shown(url), kind.limits.manifest)
        return Digest.of(body)

    def _own(self, from_url: String, location: String) raises OciError -> String:
        """The upload URL `location` names, resolved against `from_url`, when
        it is on this repository's scheme, host and port."""
        var url = _resolve(from_url, location)
        var ours = False
        if _uri_chars_ok(url):
            var parts = _parts(url)
            if parts and parts.value().scheme.lower() == self._scheme():
                var authority = Authority.of_url(url, self._default_port())
                ours = authority and authority.value() == self._location.endpoint()
        if not ours:
            raise upload_error(
                from_url,
                "the upload goes on at " + url_shown(url) + ", not on the registry's own host",
            )
        return url^

    def _upload(mut self, blob: Descriptor, bytes: List[UInt8]) raises OciError:
        """Sends `bytes`, the blob `blob` describes, as one monolithic upload."""
        var start = self._url("blobs", "uploads/")
        var began = self._call(HTTP_METHOD_POST, start, "", "", List[UInt8]())
        if began.status < 200 or began.status > 299:
            raise status_error(start, began.status)
        var at = _header_of(began, "location")
        if not at:
            raise upload_error(start, "the upload's answer has no Location")
        var resolved = self._own(start, at.value())
        var separator = "?"
        if resolved.find("?").or_else(-1) >= 0:
            separator = "&"
        var url = resolved + separator + "digest=" + query_escape(blob.digest().as_str())
        var done = self._call(HTTP_METHOD_PUT, url, "", _OCTET_STREAM, bytes)
        if done.status < 200 or done.status > 299:
            raise status_error(url, done.status)

    def _put_manifest(mut self, tag: Tag, manifest: Manifest) raises OciError:
        """PUTs `manifest`'s bytes under `tag`."""
        var url = self._url("manifests", tag.as_str())
        var response = self._call(HTTP_METHOD_PUT, url, "", manifest.media_type(), manifest.bytes())
        if response.status < 200 or response.status > 299:
            raise status_error(url, response.status)
        var stored = _header_of(response, "docker-content-digest")
        if stored and stored.value() != manifest.digest().as_str():
            raise upload_error(
                url,
                "the registry stored the manifest as " + shown(stored.value()) + ", not "
                + manifest.digest().as_str(),
            )

    def publish[
        S: BundleSource
    ](mut self, source: S, digest: Digest, kind: Kind, tag: Tag) raises OciError -> Published:
        """Publishes the artifact `digest` pins in `source` under `tag`: the
        config, the layers, then the manifest. A tag that already names the
        manifest sends nothing more than the lookup; a tag that names another
        manifest is never moved.

        Raises:
            `OciError` for what the source says of the artifact, `TAG_HELD`
            when `tag` names another manifest, `UPLOAD` for an answer a
            publish cannot go on from, and the errors of each request
            (`STATUS`, `AUTH`, `REALM`, `TRANSPORT`, `ADDRESS`).
        """
        var manifest = source.fetch_manifest(digest, kind)
        var held = self._tagged(tag, kind)
        if held:
            if held.value() == manifest.digest():
                return Published.ALREADY_THERE
            raise tag_held_error(tag.as_str(), held.value().as_str(), manifest.digest().as_str())
        var config = fetch_config(source, manifest, kind)
        self._upload(manifest.config(), config)
        var layers = manifest.layers()
        for i in range(len(layers)):
            var sink = ListSink()
            source.fetch_blob(layers[i], sink)
            self._upload(layers[i], sink.bytes)
        self._put_manifest(tag, manifest)
        return Published.PUSHED


def _token_of(body: List[UInt8], what: String) raises OciError -> String:
    """The token the realm's answer `body` holds: `token`, else
    `access_token`; an empty one is none."""
    var token = Optional[String]()
    var access = Optional[String]()
    try:
        var root = parse_json_bytes(body)
        if not root.is_object():
            raise Error("invalid type: expected a token object")
        token = _optional_text(root, "token")
        access = _optional_text(root, "access_token")
    except e:
        raise auth_error(what + ": the token answer is not JSON: " + escape(String(e)))
    var chosen = String()
    if token:
        chosen = token.take()
    elif access:
        chosen = access.take()
    if chosen.byte_length() == 0:
        raise auth_error(what + ": the answer holds no token")
    return chosen^


def _optional_text(root: JsonValue, key: String) raises -> Optional[String]:
    if not root.has(key):
        return None
    var v = root.get(key)
    if v.is_null():
        return None
    if not v.is_string():
        raise Error("invalid type for `" + key + "`, expected a string")
    return v.as_string()
