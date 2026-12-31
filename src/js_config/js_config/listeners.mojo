# =============================================================================
# listeners.mojo: what the listeners and the advertised address must be.
#
# The port of `check_listeners` and `plain_http` (`crates/js-lease-server/src/
# file_checks.rs`), of the three rules of one listen address (`config/
# listen.rs`: `clear_text`, `not_private`, `not_loopback`) and of
# `status_policy` (`config.rs`). The file is assumed to have a pool whose
# hosts register agents, as it always has in this release.
# =============================================================================

from js_config._listen_rules import (
    clear_text_reason,
    not_loopback_reason,
    not_private_reason,
)
from js_config.address import SocketAddr, is_private_address
from js_config.refusal import StartupError
from js_config.server_table import ServerKeys

comptime _KEY_PAIR = "server.tls_cert and server.tls_key"
"""How the configuration file names the two TLS settings in a refusal."""

comptime _PAGES = "; /v1/pools and /status are served only to private peers"
"""What a wildcard `server.listen` also says: the status pages are on it."""


def not_loopback(addr: SocketAddr) -> Optional[String]:
    """Why the readiness route may not be served on `addr`, or none when it
    may: it takes no token, so only a loopback address serves it."""
    return not_loopback_reason(addr)


def not_private(addr: SocketAddr) -> Optional[String]:
    """Why the metrics may not be served on `addr`, or none when they may:
    they take no token, so only a private address serves them."""
    return not_private_reason(addr)


def clear_text(addr: SocketAddr, tls: Bool, pair: String) -> Optional[String]:
    """Why `addr` may not be served without TLS, or none when it may: it is a
    loopback address, or `tls` says the server has a certificate and key.
    `pair` names the two settings that give them, as the refusal says it."""
    return clear_text_reason(addr, tls, pair)


def status_policy(
    flag: String, listen: SocketAddr, mut warnings: List[String]
) -> Bool:
    """Whether the status routes are served on `listen`; when not, says so in
    `warnings`, naming `flag`."""
    var private = is_private_address(listen)
    if not private:
        warnings.append(
            String(
                "server: warning: /v1/pools and /status are not served: ",
                flag,
                " ",
                listen,
                " is not a private address",
            )
        )
    return private


def _http_uri_host(url: String) -> Optional[String]:
    """The host of `url` when it is an `http://` address as the `http` crate's
    `Uri` reads it (the host keeps its brackets for an IPv6 literal); none
    when it does not read as one or its scheme is not `http`."""
    for c in url.as_bytes():
        if c <= UInt8(0x20) or c >= UInt8(0x7F):
            return Optional[String]()
    var sep = url.find("://").or_else(-1)
    if sep < 0:
        return Optional[String]()
    var scheme = String(url[byte=0:sep]).lower()
    if scheme != "http":
        return Optional[String]()
    var rest = String(url[byte = sep + 3 :])
    var end = rest.byte_length()
    for mark in ["/", "?", "#"]:
        var at = rest.find(mark).or_else(-1)
        if at >= 0 and at < end:
            end = at
    var authority = String(rest[byte=0:end])
    if authority.byte_length() == 0:
        return Optional[String]()
    var allowed = String("-._~!$&'()*+,;=:%@[]")
    for c in authority.as_bytes():
        var plain = (
            (c >= UInt8(ord("0")) and c <= UInt8(ord("9")))
            or (c >= UInt8(ord("a")) and c <= UInt8(ord("z")))
            or (c >= UInt8(ord("A")) and c <= UInt8(ord("Z")))
        )
        if not (plain or String(chr(Int(c))) in allowed):
            return Optional[String]()
    var host_port = authority.copy()
    var last_at = -1
    var bytes = authority.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord("@")):
            last_at = i
    if last_at >= 0:
        host_port = String(authority[byte = last_at + 1 :])
    var host = String()
    var port = String()
    if host_port.startswith("["):
        var close = host_port.find("]").or_else(-1)
        if close < 0:
            return Optional[String]()
        host = String(host_port[byte = 0 : close + 1])
        var after = String(host_port[byte = close + 1 :])
        if after.byte_length() > 0:
            if not after.startswith(":"):
                return Optional[String]()
            port = String(after[byte=1:])
    else:
        var colon = host_port.find(":").or_else(-1)
        if colon < 0:
            host = host_port.copy()
        else:
            host = String(host_port[byte=0:colon])
            port = String(host_port[byte = colon + 1 :])
    if host.byte_length() == 0:
        return Optional[String]()
    for c in port.as_bytes():
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            return Optional[String]()
    return Optional[String](host^)


def _loopback_ip(bare: String) -> Bool:
    """Whether `bare` is the text of a loopback IP address (127/8 or ::1)."""
    if "%" in bare:
        return False
    var text = String()
    if ":" in bare:
        text = String("[") + bare + "]:0"
    else:
        for c in bare.as_bytes():
            if (c < UInt8(ord("0")) or c > UInt8(ord("9"))) and c != UInt8(ord(".")):
                return False
        text = bare + ":0"
    try:
        return SocketAddr.parse(text).is_loopback()
    except:
        return False


def plain_http(url: String) -> Bool:
    """Whether `url` is `http://` to a host that is not loopback, which an
    agent refuses. A text that does not read as a URL, and one with no
    `http` scheme, is not."""
    var found = _http_uri_host(url)
    if not found:
        return False
    var host = found.take()
    var bare = host.copy()
    while bare.startswith("["):
        var rest = String(bare[byte=1:])
        bare = rest^
    while bare.endswith("]"):
        var head = String(bare[byte = 0 : bare.byte_length() - 1])
        bare = head^
    var loopback = host == "localhost" or _loopback_ip(bare)
    return not loopback


def check_listeners(server: ServerKeys) raises StartupError -> List[String]:
    """What the listeners and the advertised address must be, the file's pool
    being one whose hosts register agents: the warnings the server shows, or
    the first refusal, which discards the warnings collected so far."""
    if not Bool(server.agent_listen) or server.agent_listen.value() == server.listen:
        raise StartupError.at(
            String("server.agent_listen"),
            String("required with an elastic pool; must differ from server.listen"),
        )
    var agent = server.agent_listen.value().copy()
    if Bool(server.advertise_url) and plain_http(server.advertise_url.value()):
        raise StartupError.at(
            String("server.advertise_url"),
            String("http:// is refused by agents; use https (or loopback)"),
        )
    var keys = List[String]()
    var addrs = List[SocketAddr]()
    keys.append(String("server.listen"))
    addrs.append(server.listen.copy())
    keys.append(String("server.agent_listen"))
    addrs.append(agent^)
    if Bool(server.job_listen):
        keys.append(String("server.job_listen"))
        addrs.append(server.job_listen.value().copy())
    var warnings = List[String]()
    for i in range(len(keys)):
        var reason = clear_text(addrs[i], server.has_tls(), String(_KEY_PAIR))
        if reason:
            raise StartupError.at(keys[i], reason.value())
        if addrs[i].is_unspecified():
            # The status pages are on `server.listen` alone.
            var pages = String()
            if keys[i] == "server.listen":
                pages = String(_PAGES)
            warnings.append(
                String(
                    "server: warning: binds all interfaces (",
                    keys[i],
                    " ",
                    addrs[i],
                    ")",
                    pages,
                )
            )
    return warnings^
