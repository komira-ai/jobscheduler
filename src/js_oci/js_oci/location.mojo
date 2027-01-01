# =============================================================================
# location.mojo: where an artifact lives: the registry that serves its
# repository, and the host and port of a URL.
#
# The port of crates/js-oci/src/location.rs. `Authority.of_url` reads the
# authority of a URL's text, where Rust reads a `hyper::Uri`.
# =============================================================================

from .error import OciError, reference_error
from .ip import IpAddress

comptime HTTPS_PORT: UInt16 = 443
"""The port a registry is reached at when its name gives none."""
comptime HTTP_PORT: UInt16 = 80
"""The port a plain-http URL without one is reached at."""

comptime _DOCKER_HUB: String = "docker.io"
comptime _DOCKER_HUB_INDEX: String = "index.docker.io"
comptime _DOCKER_HUB_API: String = "registry-1.docker.io"


def parse_port(text: String) -> Optional[UInt16]:
    """The port `text` spells: decimal digits, at most 65535."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return None
    var value = 0
    for i in range(len(bytes)):
        if bytes[i] < UInt8(ord("0")) or bytes[i] > UInt8(ord("9")):
            return None
        value = value * 10 + Int(bytes[i]) - ord("0")
        if value > 65535:
            return None
    return UInt16(value)


def _named(host: String) -> Bool:
    """Whether `host` is a host name or address: letters, digits, `-`, `.` and `:`."""
    var bytes = host.as_bytes()
    if len(bytes) == 0:
        return False
    for i in range(len(bytes)):
        var b = bytes[i]
        var ok = (
            (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
            or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
            or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
            or b == UInt8(ord("-"))
            or b == UInt8(ord("."))
            or b == UInt8(ord(":"))
        )
        if not ok:
            return False
    return True


struct Authority(Copyable, Equatable, Movable, Writable):
    """A host and port, compared as the connection sees them: the host in
    lower case and without the brackets of an IPv6 literal."""

    var _host: String
    var _port: UInt16

    def __init__(out self, var host: String, port: UInt16):
        self._host = host^
        self._port = port

    @staticmethod
    def parse(text: String) -> Optional[Authority]:
        """The authority `text` spells: `host`, `host:port`, `[v6]` or
        `[v6]:port`; the port is 443 when none is written."""
        var host = String()
        var port = HTTPS_PORT
        if text.startswith("["):
            var close = text.find("]").or_else(-1)
            if close < 0:
                return None
            host = String(text[byte = 1 : close])
            var parsed = IpAddress.parse(host)
            if not parsed or not parsed.value().is_v6():
                return None
            var after = String(text[byte = close + 1 : text.byte_length()])
            if after.byte_length() > 0:
                if not after.startswith(":"):
                    return None
                var p = parse_port(String(after[byte = 1 : after.byte_length()]))
                if not p:
                    return None
                port = p.value()
        else:
            var colon = text.find(":").or_else(-1)
            if colon >= 0:
                host = String(text[byte=0:colon])
                var p = parse_port(String(text[byte = colon + 1 : text.byte_length()]))
                if not p:
                    return None
                port = p.value()
            else:
                host = text.copy()
        if not _named(host):
            return None
        return Authority(host.lower(), port)

    @staticmethod
    def of_url(url: String, default_port: UInt16) -> Optional[Authority]:
        """The authority of the URL `url` (`scheme://[userinfo@]host[:port]/...`),
        `default_port` filled in when it names no port; none when it has no
        authority."""
        var at = url.find("://").or_else(-1)
        if at <= 0:
            return None
        var bytes = url.as_bytes()
        var start = at + 3
        var end = start
        while end < len(bytes):
            var b = bytes[end]
            if b == UInt8(ord("/")) or b == UInt8(ord("?")) or b == UInt8(ord("#")):
                break
            end += 1
        var host_at = start
        for i in range(start, end):
            if bytes[i] == UInt8(ord("@")):
                host_at = i + 1
        var text = String(url[byte=host_at:end])
        var host = String()
        var port = default_port
        if text.startswith("["):
            var close = text.find("]").or_else(-1)
            if close < 0:
                return None
            host = String(text[byte = 1 : close])
            var after = String(text[byte = close + 1 : text.byte_length()])
            if after.byte_length() > 0:
                if not after.startswith(":"):
                    return None
                var p = parse_port(String(after[byte = 1 : after.byte_length()]))
                if not p:
                    return None
                port = p.value()
        else:
            var colon = text.rfind(":").or_else(-1)
            if colon >= 0:
                host = String(text[byte=0:colon])
                var p = parse_port(String(text[byte = colon + 1 : text.byte_length()]))
                if not p:
                    return None
                port = p.value()
            else:
                host = text^
        if host.byte_length() == 0:
            return None
        return Authority(host.lower(), port)

    def host(self) -> String:
        """The host, lower case, an IPv6 literal without brackets."""
        return self._host.copy()

    def port(self) -> UInt16:
        """The port."""
        return self._port

    def header_or(self, default: UInt16) -> String:
        """The `host[:port]` of a URL whose scheme reaches `default` when no
        port is named."""
        var host = self._host.copy()
        if self._host.find(":").or_else(-1) >= 0:
            host = "[" + self._host + "]"
        if self._port == default:
            return host^
        return host + ":" + String(Int(self._port))

    def __eq__(self, other: Self) -> Bool:
        return self._host == other._host and self._port == other._port

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self._host.find(":").or_else(-1) >= 0:
            writer.write("[", self._host, "]:", Int(self._port))
        else:
            writer.write(self._host, ":", Int(self._port))


def component_ok(component: String) -> Bool:
    """Whether `component` is a repository path component: lower-case letters
    and digits, with `.`, `_` and `-` between them (the distribution spec's
    grammar, which also keeps `..` and an empty component out of a URL)."""
    var bytes = component.as_bytes()
    if len(bytes) == 0:
        return False
    for i in range(len(bytes)):
        var b = bytes[i]
        var edge = (b >= UInt8(ord("a")) and b <= UInt8(ord("z"))) or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        var inner = b == UInt8(ord(".")) or b == UInt8(ord("_")) or b == UInt8(ord("-"))
        if not (edge or inner):
            return False
        if (i == 0 or i == len(bytes) - 1) and not edge:
            return False
    return True


def path_ok(path: String) -> Bool:
    """Whether `path` is `/`-separated repository path components."""
    var bytes = path.as_bytes()
    var start = 0
    for i in range(len(bytes) + 1):
        if i == len(bytes) or bytes[i] == UInt8(ord("/")):
            if not component_ok(String(path[byte=start:i])):
                return False
            start = i + 1
    return True


struct Location(Copyable, Equatable, Movable):
    """The registry address and repository path of an artifact."""

    var _registry: Authority
    var _endpoint: Authority
    var _repository: String

    def __init__(out self, var registry: Authority, var endpoint: Authority, var repository: String):
        self._registry = registry^
        self._endpoint = endpoint^
        self._repository = repository^

    @staticmethod
    def parse(name: String) raises OciError -> Location:
        """The location `name` spells: `<registry>/<path>`. A first path
        component with a dot or a port, or `localhost`, is the registry;
        without one the registry is Docker Hub, where a path of one component
        is under `library/`.

        Raises:
            `OciError` of kind `REFERENCE` when the registry or the path is
            not well formed.
        """
        var first = name.copy()
        var rest = String()
        var slash = name.find("/").or_else(-1)
        if slash >= 0:
            first = String(name[byte=0:slash])
            rest = String(name[byte = slash + 1 : name.byte_length()])
        var names_registry = rest.byte_length() > 0 and (
            first.find(".").or_else(-1) >= 0 or first.find(":").or_else(-1) >= 0 or first == "localhost"
        )
        var registry_text = String(_DOCKER_HUB)
        var path = name.copy()
        if names_registry:
            registry_text = first.copy()
            path = rest.copy()
        var registry = Authority.parse(registry_text)
        if not registry:
            raise reference_error(name)
        if not path_ok(path):
            raise reference_error(name)
        var authority = registry.take()
        var hub = authority.host() == _DOCKER_HUB or authority.host() == _DOCKER_HUB_INDEX
        var repository = path.copy()
        if hub and path.find("/").or_else(-1) < 0:
            repository = "library/" + path
        var endpoint = authority.copy()
        if hub:
            endpoint = Authority(String(_DOCKER_HUB_API), authority.port())
        return Location(authority^, endpoint^, repository^)

    def registry(self) -> Authority:
        """The registry as the reference names it (`docker.io`, `ghcr.io`, `host:5000`)."""
        return self._registry.copy()

    def endpoint(self) -> Authority:
        """The host and port requests go to: the registry, except Docker Hub's."""
        return self._endpoint.copy()

    def repository(self) -> String:
        """The repository path on the registry (`library/busybox`)."""
        return self._repository.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self._registry == other._registry
            and self._endpoint == other._endpoint
            and self._repository == other._repository
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
