# =============================================================================
# js_server/host_cert.mojo -- the shape of a host certificate, and its host
# =============================================================================
#
# The port of crates/js-lease-server/src/host_cert.rs. A certificate a host's
# client presents (`--agent-client-ca`) is accepted only when it has the shape
# hostkeeper's CA issues to a host: an end-entity certificate with exactly one
# DNS SAN, which is a valid host id, and the extended key usage `clientAuth`
# and nothing else. URI SANs and the subject CN are not read. Whether it
# chains to the CA is the TLS handshake's check (komira's `ServerTls`); this
# module reads the one certificate it is given.
#
# The rules are checked in the Rust order: readable, not a CA's, `clientAuth`
# only, one DNS name, a host id; the first that fails is the fault.
# =============================================================================

from crypto.cert import (
    x509_basic_constraints,
    x509_extended_key_usage,
    x509_oid_kp_client_auth,
    x509_parse_certificate,
    x509_subject_alt_names,
)
from js_types.ids import HostId


@fieldwise_init
struct CertFault(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why a certificate is not a host certificate. Each writes the Rust
    server's text for it."""

    var _v: UInt8

    # The bytes are not a certificate, or an extension of it cannot be read.
    comptime Unreadable = CertFault(0)
    # The certificate is a CA's.
    comptime Authority = CertFault(1)
    # The extended key usage is absent or holds more than `clientAuth`.
    comptime KeyUsage = CertFault(2)
    # The certificate has no DNS SAN, or more than one.
    comptime HostCount = CertFault(3)
    # The DNS SAN is not a host id.
    comptime HostId = CertFault(4)

    def message(self) -> StaticString:
        """The fault's text, as the Rust server words it."""
        if self._v == 0:
            return "the certificate cannot be read"
        if self._v == 1:
            return "the certificate is a CA's, not an end entity's"
        if self._v == 2:
            return "the certificate's extended key usage must be clientAuth and nothing else"
        if self._v == 3:
            return "the certificate must have exactly one DNS name"
        return "the DNS name of the certificate is not a valid host id"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes `message`."""
        writer.write(self.message())


struct _Facts(Movable):
    """What the shape rules read of a certificate."""

    var authority: Bool
    var client_only: Bool
    var dns: List[String]

    def __init__(out self, authority: Bool, client_only: Bool, var dns: List[String]):
        self.authority = authority
        self.client_only = client_only
        self.dns = dns^


def _same_oid(a: List[UInt32], b: List[UInt32]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _read(der: Span[UInt8, _]) raises -> _Facts:
    """What `der` holds; raises when it is no certificate or an extension of
    it cannot be read."""
    var cert = x509_parse_certificate(der)
    var constraints = x509_basic_constraints(cert)
    var authority = Bool(constraints) and constraints.value().ca
    var usage = x509_extended_key_usage(cert)
    var client_only = False
    if usage:
        # Every purpose listed must be clientAuth (the extension holds at
        # least one): any other, serverAuth or an unknown one among them, is
        # more than clientAuth.
        client_only = True
        var client = x509_oid_kp_client_auth()
        for purpose in usage.value().purposes:
            if not _same_oid(purpose, client):
                client_only = False
    var names = x509_subject_alt_names(cert)
    var dns = List[String]()
    if names:
        dns = names.value().dns_names.copy()
    return _Facts(authority, client_only, dns^)


def _facts(der: Span[UInt8, _]) raises CertFault -> _Facts:
    try:
        return _read(der)
    except:
        raise CertFault.Unreadable


def host_of(der: Span[UInt8, _]) raises CertFault -> HostId:
    """The host the host certificate `der` (DER) names, or the first rule it
    breaks."""
    var facts = _facts(der)
    if facts.authority:
        raise CertFault.Authority
    if not facts.client_only:
        raise CertFault.KeyUsage
    if len(facts.dns) != 1:
        raise CertFault.HostCount
    try:
        return HostId.new(facts.dns[0])
    except:
        raise CertFault.HostId
