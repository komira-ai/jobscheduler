# =============================================================================
# acme.mojo: the ACME settings, which only the TLS verb reads: the contact address, the ACME directory, the DNS provider
# lego solves the DNS-01 challenge with, the nameservers it asks and how long it waits for the record.
#
# The port of crates/js-mdm-core/src/acme.rs.
#
# What differs from the Rust crate: `propagation_wait` is whole seconds as a `UInt64` (Rust: a `Duration` of whole
# seconds); `DnsProvider` is a struct with the three cases as members.
# =============================================================================

from ._text import contains_byte, find_byte, is_ascii_alnum, parse_u64, slice_of, split_white_space
from .config import bad, check, read_get, read_settings
from .config import ConfigError
from .https import HttpsUrl
from .ipv4 import SocketAddr


struct DnsProvider(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """A DNS provider lego solves the DNS-01 challenge with."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime GoDaddy = DnsProvider(_v=0)
    """GoDaddy."""
    comptime Route53 = DnsProvider(_v=1)
    """Amazon Route 53."""
    comptime Cloudflare = DnsProvider(_v=2)
    """Cloudflare."""

    @staticmethod
    def named(name: String) -> Optional[DnsProvider]:
        """The provider called `name` in the settings, if there is one."""
        if name == "godaddy":
            return Optional[DnsProvider](DnsProvider.GoDaddy)
        if name == "route53":
            return Optional[DnsProvider](DnsProvider.Route53)
        if name == "cloudflare":
            return Optional[DnsProvider](DnsProvider.Cloudflare)
        return None

    def vars(self) -> List[String]:
        """The variables lego reads for the provider, which `dns.env` must hold."""
        if self == DnsProvider.GoDaddy:
            return ["GODADDY_API_KEY", "GODADDY_API_SECRET"]
        if self == DnsProvider.Route53:
            return ["AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_REGION", "AWS_HOSTED_ZONE_ID"]
        return ["CLOUDFLARE_DNS_API_TOKEN"]

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


    def write_to(self, mut writer: Some[Writer]):
        if self._v == 0:
            writer.write("godaddy")
        elif self._v == 1:
            writer.write("route53")
        else:
            writer.write("cloudflare")


def _word(s: String, more: String) -> Bool:
    """Whether every byte of `s` is a letter, a digit, `.`, `_`, `-` or in `more`."""
    for b in s.as_bytes():
        if not (is_ascii_alnum(b) or contains_byte("._-", b) or contains_byte(more, b)):
            return False
    return True


def _email_ok(email: String) -> Bool:
    var at = find_byte(email, 64)
    if not _word(email, "@+") or email.startswith("-") or at < 0:
        return False
    var user = slice_of(email, 0, at)
    var domain = slice_of(email, at + 1, email.byte_length())
    return user.byte_length() > 0 and find_byte(domain, 64) < 0 and find_byte(domain, 46) >= 0


def _wait(text: String) -> Optional[UInt64]:
    """`MDM_ACME_PROPAGATION_WAIT`: whole seconds above 0, written `300s`."""
    if not text.endswith("s"):
        return None
    var secs = parse_u64(slice_of(text, 0, text.byte_length() - 1))
    # `parse_u64` takes a leading `+`; the setting takes digits only.
    if not secs or secs.value() == 0 or text.startswith("+"):
        return None
    return secs


def _server(text: String) raises ConfigError -> HttpsUrl:
    """The ACME directory: an `https://` URL of letters, digits and `. _ - : /`."""
    var why = "not an https:// URL of letters, digits and . _ - : /"
    if not _word(text, ":/"):
        raise bad("ACME_SERVER", text, why)
    try:
        return HttpsUrl.parse(text)
    except:
        raise bad("ACME_SERVER", text, why)


struct Acme(Copyable, Equatable, Movable):
    """The ACME settings."""

    var email: String
    """The ACME account's contact address."""
    var server: HttpsUrl
    """The ACME directory."""
    var provider: DnsProvider
    """The DNS provider."""
    var resolvers: List[SocketAddr]
    """The nameservers lego asks about the challenge name, not the host's resolver (a stub there caches the record's
    NXDOMAIN)."""
    var propagation_wait: UInt64
    """How long lego waits after setting the record before the CA checks it, in whole seconds."""

    def __init__(
        out self,
        email: String,
        server: HttpsUrl,
        provider: DnsProvider,
        var resolvers: List[SocketAddr],
        propagation_wait: UInt64,
    ):
        self.email = email
        self.server = server.copy()
        self.provider = provider
        self.resolvers = resolvers^
        self.propagation_wait = propagation_wait

    @staticmethod
    def parse(text: String) raises ConfigError -> Acme:
        """Check the ACME settings in `text`, a settings file of the same keys as `MdmConfig.parse`."""
        var s = read_settings(text)
        # The unit's ExecStart carries each as a word: no space, quote or `%` (a systemd specifier).
        var email = read_get(s, "ACME_EMAIL")
        check("ACME_EMAIL", email, _email_ok(email), "not an email address")
        var server = _server(read_get(s, "ACME_SERVER"))
        var provider_text = read_get(s, "ACME_DNS_PROVIDER")
        var provider = DnsProvider.named(provider_text)
        if not provider:
            raise bad("ACME_DNS_PROVIDER", provider_text, "not one of godaddy, route53, cloudflare")
        var resolver_text = read_get(s, "ACME_RESOLVERS")
        var resolvers = List[SocketAddr]()
        var words = split_white_space(resolver_text)
        for i in range(len(words)):
            # A scope id (`fe80::1%2`) prints a `%`, which systemd reads as a specifier.
            var addr = SocketAddr.parse(words[i])
            if not addr or addr.value().port() == 0 or String(addr.value()).find("%").or_else(-1) >= 0:
                raise bad("ACME_RESOLVERS", resolver_text, "not nameservers as IP:PORT words, like 192.0.2.53:53")
            resolvers.append(addr.value().copy())
        check("ACME_RESOLVERS", resolver_text, len(resolvers) > 0, "no nameserver")
        var wait_text = read_get(s, "ACME_PROPAGATION_WAIT")
        var wait = _wait(wait_text)
        if not wait:
            raise bad(
                "ACME_PROPAGATION_WAIT", wait_text, "not a number of seconds above 0 with an s, like 300s"
            )
        return Acme(email, server, provider.value(), resolvers^, wait.value())

    def resolvers_arg(self) -> String:
        """The nameservers as lego's `--dns.resolvers` takes several: comma-separated."""
        var out = String()
        for i in range(len(self.resolvers)):
            if i > 0:
                out += ","
            out += String(self.resolvers[i])
        return out^

    def propagation_wait_arg(self) -> String:
        """The wait as lego's `--dns.propagation.wait` takes it: whole seconds, `300s`."""
        return String(self.propagation_wait) + "s"

    def __eq__(self, other: Self) -> Bool:
        return (
            self.email == other.email
            and self.server == other.server
            and self.provider == other.provider
            and self.resolvers == other.resolvers
            and self.propagation_wait == other.propagation_wait
        )

