# =============================================================================
# policy.mojo: where this client may go: which registries and namespaces a pin
# may name, which hosts may issue tokens, which addresses a connection may
# reach, which entries are pulled over plain http, and whose credentials a
# repository sends.
#
# The port of crates/js-oci/src/policy.rs, without the serde form of an
# `Allow` (that is for the pull side, step J18). An `Allow` and a `Policy`
# print their credentials as `<redacted>`.
# =============================================================================

from .credentials import Credentials
from .error import OciError, address_error, not_allowed_error, reference_error
from .ip import AddressClass, IpAddress, classify
from .location import Authority, Location, path_ok
from .text import clip, escape


def _is_loopback_literal(host: String) -> Bool:
    """Whether `host` reads as exactly `127.0.0.1` or `::1`."""
    var ip = IpAddress.parse(host)
    if not ip:
        return False
    var octets = ip.value().octets()
    if ip.value().is_v6():
        for i in range(15):
            if octets[i] != 0:
                return False
        return octets[15] == 1
    return octets[0] == 127 and octets[1] == 0 and octets[2] == 0 and octets[3] == 1


struct Allow(Copyable, Movable, Writable):
    """One registry, and the namespace of it, that a pin may name."""

    var _authority: Authority
    var _prefix: String
    var _private: Bool
    var _loopback: Bool
    var _plain_http: Bool
    var _port_named: Bool
    var _credentials: Optional[Credentials]

    def __init__(
        out self,
        var authority: Authority,
        var prefix: String,
        port_named: Bool,
    ):
        self._authority = authority^
        self._prefix = prefix^
        self._private = False
        self._loopback = False
        self._plain_http = False
        self._port_named = port_named
        self._credentials = None

    @staticmethod
    def parse(entry: String) raises OciError -> Allow:
        """The entry `HOST[:PORT]/NAMESPACE-PREFIX` (`ghcr.io/komira-ai/`).
        The prefix is whole path components: `komira-ai/` admits `komira-ai/x`,
        not `komira-ai-x/y`. A bare host is refused, since it would admit
        every account on the host.

        Raises:
            `OciError` of kind `REFERENCE` when the entry is not of that form.
        """
        var slash = entry.find("/").or_else(-1)
        if slash < 0:
            raise reference_error(entry)
        var host = String(entry[byte=0:slash])
        var prefix = String(entry[byte = slash + 1 : entry.byte_length()])
        while prefix.endswith("/"):
            var _cut = String(prefix[byte=0 : prefix.byte_length() - 1])
            prefix = _cut^
        var authority = Authority.parse(host)
        if not authority:
            raise reference_error(entry)
        if not path_ok(prefix):
            raise reference_error(entry)
        var port_named: Bool
        if host.startswith("["):
            port_named = not host.endswith("]")
        else:
            port_named = host.find(":").or_else(-1) >= 0
        return Allow(authority.take(), prefix^, port_named)

    def with_credentials(var self, var credentials: Credentials) -> Self:
        """This entry with `credentials` for its registry's token realm. They
        go as `Authorization: Basic` on the token request, and only there: only
        to the realm the registry's challenge names, after the realm passed the
        realm checks, and only when the realm's host and port are the
        registry's own; only over https; never to a manifest or blob request;
        for the repositories whose most specific entry is this one."""
        self._credentials = credentials^
        return self^

    def private(var self) -> Self:
        """This entry as one whose host may be reached at a private address
        (the RFC 1918 ranges, the shared range and IPv6 unique-local
        addresses, and only those)."""
        self._private = True
        return self^

    def loopback(var self) -> Self:
        """This entry as one whose host may be reached at a loopback address
        (`127.0.0.0/8`, `::1`): a registry on this machine."""
        self._loopback = True
        return self^

    def plain_http_loopback(var self) -> Self:
        """This entry as one pulled from over plain http: honoured only when
        the entry's host is the IP literal `127.0.0.1` or `[::1]` with an
        explicit port. It does not lift the address rules: the entry still
        needs `loopback` to connect to the loopback address."""
        self._plain_http = True
        return self^

    def is_plain_http(self) -> Bool:
        """Whether this entry is pulled over plain http: flagged, with an
        explicit port, and its host a loopback IP literal."""
        return self._plain_http and self._port_named and _is_loopback_literal(self._authority.host())

    def exempts(self, class_: AddressClass) -> Bool:
        """Whether this entry's host may be reached at an address of `class_`."""
        if class_ == AddressClass.PRIVATE or class_ == AddressClass.SHARED or class_ == AddressClass.UNIQUE_LOCAL:
            return self._private
        if class_ == AddressClass.LOOPBACK:
            return self._loopback
        return False

    def admits(self, location: Location) -> Bool:
        """Whether a pin may name `location` under this entry: the same
        registry, and a repository that is the entry's prefix or below it by
        whole path components (`team` admits `team` and `team/bundle`, not
        `team2`)."""
        var path = location.repository()
        var under = False
        if path.startswith(self._prefix):
            var rest = String(path[byte = self._prefix.byte_length() : path.byte_length()])
            under = rest.byte_length() == 0 or rest.startswith("/")
        return under and self._authority == location.registry()

    def prefix_length(self) -> Int:
        """The length of the entry's prefix: the more specific entry has more."""
        return self._prefix.byte_length()

    def authority(self) -> Authority:
        """The entry's registry."""
        return self._authority.copy()

    def credentials(self) -> Optional[Credentials]:
        """The credentials of the entry, if it has some."""
        return self._credentials.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "Allow { authority: ", self._authority, ", prefix: ", self._prefix,
            ", private: ", self._private, ", loopback: ", self._loopback,
            ", plain_http: ", self._plain_http, ", credentials: ",
        )
        if self._credentials:
            writer.write("Some(<redacted>)")
        else:
            writer.write("None")
        writer.write(" }")


struct Policy(Copyable, Movable, Writable):
    """What a client may reach: the registries and namespaces of its
    allow-list, and the addresses it may connect to. An empty policy reaches
    nothing."""

    var _allow: List[Allow]
    var _realms: List[Authority]

    def __init__(out self, var allow: List[Allow]):
        """A policy that admits the entries of `allow`."""
        self._allow = allow^
        self._realms = List[Authority]()

    def allow_realm(var self, host: String) raises OciError -> Self:
        """This policy with `host` (`host` or `host:port`) also accepted as a
        token endpoint. A pin cannot name it: it is a host to fetch tokens
        from, not a registry.

        Raises:
            `OciError` of kind `REFERENCE` when `host` is not a host name or
            address with an optional port.
        """
        var authority = Authority.parse(host)
        if not authority:
            raise reference_error(clip(host))
        self._realms.append(authority.take())
        return self^

    def plain_http(self, location: Location) -> Bool:
        """Whether `location` is pulled over plain http: the most specific
        entry (the longest prefix) that admits it says so, and its host is a
        loopback IP literal with a port. Entries of equal prefix must all say
        so."""
        var longest = -1
        for a in self._allow:
            if a.admits(location) and a.prefix_length() > longest:
                longest = a.prefix_length()
        if longest < 0:
            return False
        for a in self._allow:
            if a.admits(location) and a.prefix_length() == longest and not a.is_plain_http():
                return False
        return True

    def credentials(self, location: Location) -> Optional[Credentials]:
        """The credentials for `location`'s token realm: those of the most
        specific entry (the longest prefix) that admits it, when every entry of
        that prefix that admits it carries the same ones."""
        var longest = -1
        for a in self._allow:
            if a.admits(location) and a.prefix_length() > longest:
                longest = a.prefix_length()
        if longest < 0:
            return None
        var first = Optional[Credentials]()
        var seen = False
        for a in self._allow:
            if a.admits(location) and a.prefix_length() == longest:
                var mine = a.credentials()
                if not seen:
                    first = mine^
                    seen = True
                elif not _same(mine, first):
                    return None
        return first^

    def admit(self, location: Location) raises OciError:
        """Whether a pin may name `location`.

        Raises:
            `OciError` of kind `NOT_ALLOWED` when no entry admits it.
        """
        for a in self._allow:
            if a.admits(location):
                return
        raise not_allowed_error(String(location.registry()), location.repository())

    def realm_ok(self, realm: Authority, endpoint: Authority) -> Bool:
        """Whether a token endpoint may be asked at `realm`: the registry's
        own host, the host of another entry, or a host added with
        `allow_realm`."""
        if realm == endpoint:
            return True
        for a in self._allow:
            if a.authority() == realm:
                return True
        for r in self._realms:
            if r == realm:
                return True
        return False

    def address_ok(self, host: Authority, addr: IpAddress) raises OciError:
        """Whether a connection to `host` may go to `addr`: any public
        address, and a refused one only when an entry for `host` exempts its
        class.

        Raises:
            `OciError` of kind `ADDRESS` naming the host, the address and its
            class.
        """
        var class_ = classify(addr)
        if not class_:
            return
        for a in self._allow:
            if a.authority() == host and a.exempts(class_.value()):
                return
        raise address_error(escape(host.host()), String(addr), class_.value().name())

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Policy { allow: [")
        for i in range(len(self._allow)):
            if i > 0:
                writer.write(", ")
            writer.write(self._allow[i])
        writer.write("], realms: [")
        for i in range(len(self._realms)):
            if i > 0:
                writer.write(", ")
            writer.write(self._realms[i])
        writer.write("] }")


def _same(a: Optional[Credentials], b: Optional[Credentials]) -> Bool:
    """Whether two optional credentials are both none or equal."""
    if a:
        if b:
            return a.value() == b.value()
        return False
    if b:
        return False
    return True
