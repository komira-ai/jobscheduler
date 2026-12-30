# =============================================================================
# js_server/testing.mojo -- host certificates for tests, issued in memory
# =============================================================================
#
# A test CA and the host certificates it signs, made when a test runs (komira's
# `crypto.cert`, over aws-lc), so that no certificate or key is kept in the
# repository. `HostCa.new` makes the CA (EC P-256, a CA's basic constraints
# with a path length of 0, key usage certificate and CRL signing); `issue`
# makes a leaf of one of the shapes below, each with a new EC P-256 key, valid
# from 2026-12-01 for a hundred years, with the key usage digitalSignature.
# Every leaf chains to the CA as a client certificate, so only its shape tells
# them apart:
#
# | Name         | Shape                                                    |
# |--------------|----------------------------------------------------------|
# | `farm_1`     | DNS `farm-1` and a URI, `clientAuth` only, not a CA's    |
# | `farm_2`     | DNS `farm-2`, `clientAuth` only, not a CA's              |
# | `authority`  | DNS `farm-1`, `clientAuth` only, a CA's                  |
# | `server_too` | DNS `farm-1`, `clientAuth` and `serverAuth`              |
# | `no_usage`   | DNS `farm-1`, no extended key usage                      |
# | `two_names`  | DNS `farm-1` and `farm-2`, `clientAuth` only             |
# | `no_name`    | a URI only, `clientAuth` only                            |
# | `bad_id`     | DNS `Not_A_Host`, `clientAuth` only                      |
#
# Nothing here is a secret: the keys sign nothing but a test's certificates,
# and they go when the test's values are dropped.
# =============================================================================

from crypto.cert import (
    CertificateTemplate,
    KeyUsage,
    P256PrivateKey,
    certificate_self_sign,
    certificate_sign,
)
from encoding.pem import PEM_LABEL_CERTIFICATE, pem_encode


def shapes() -> List[String]:
    """The names of the leaf shapes `HostCa.issue` makes, in the order of the
    module header's table."""
    return ["farm_1", "farm_2", "authority", "server_too", "no_usage", "two_names", "no_name", "bad_id"]

comptime _NOT_BEFORE: Int64 = 1_796_083_200  # 2026-12-01T00:00:00Z
comptime _NOT_AFTER: Int64 = 4_951_756_800  # 2126-12-01T00:00:00Z
comptime _URI: StaticString = "urn:example:role:agent"


struct HostLeaf(Movable):
    """A certificate `HostCa.issue` made, with its key."""

    var der: List[UInt8]
    """The certificate, as DER."""
    var key: P256PrivateKey
    """The certificate's key."""

    def __init__(out self, var der: List[UInt8], var key: P256PrivateKey):
        """The certificate `der`, whose key is `key`."""
        self.der = der^
        self.key = key^

    def cert_pem(self) raises -> String:
        """The certificate, as PEM `CERTIFICATE`."""
        return pem_encode(PEM_LABEL_CERTIFICATE, Span(self.der))

    def key_pem(self) raises -> String:
        """The key, as PEM `PRIVATE KEY` (PKCS#8)."""
        return self.key.pkcs8_pem()


struct HostCa(Movable):
    """A test CA of host certificates, made in memory."""

    var ca: HostLeaf
    """The CA's own certificate, self-signed, with its key."""
    var _serial: UInt64

    def __init__(out self, var ca: HostLeaf):
        """The CA whose own certificate and key are `ca`."""
        self.ca = ca^
        self._serial = 1

    @staticmethod
    def new() raises -> HostCa:
        """A new CA, with a new key."""
        var key = P256PrivateKey.generate()
        var template = CertificateTemplate(1, _NOT_BEFORE, _NOT_AFTER, "jobscheduler test host CA")
        template.is_ca = True
        template.path_len = Optional[Int](0)
        template.key_usage = KeyUsage(False, True, True)
        var der = certificate_self_sign(template, key)
        return HostCa(HostLeaf(der^, key^))

    def issue(mut self, shape: StringSlice) raises -> HostLeaf:
        """A new leaf of `shape` (one of `shapes()`), signed by this CA, with a
        new key. Raises for a name that is no shape."""
        self._serial += 1
        var template = _template(shape, self._serial)
        var key = P256PrivateKey.generate()
        var public = key.public_key_der()
        var der = certificate_sign(template, Span(public), self.ca.key, Span(self.ca.der))
        return HostLeaf(der^, key^)


def _template(shape: StringSlice, serial: UInt64) raises -> CertificateTemplate:
    """The fields of a leaf of `shape`: those every leaf has, then the ones
    its shape changes."""
    var cn = String("Not_A_Host") if shape == "bad_id" else String("farm-1")
    if shape == "farm_2":
        cn = "farm-2"
    var template = CertificateTemplate(serial, _NOT_BEFORE, _NOT_AFTER, cn.copy())
    template.key_usage = KeyUsage(True, False, False)
    template.client_auth = True
    template.dns_names = [cn.copy()]
    if shape == "farm_1":
        template.uri_names = [String(_URI)]
    elif shape == "farm_2" or shape == "bad_id":
        pass
    elif shape == "authority":
        template.is_ca = True
    elif shape == "server_too":
        template.server_auth = True
    elif shape == "no_usage":
        template.client_auth = False
    elif shape == "two_names":
        template.dns_names = ["farm-1", "farm-2"]
    elif shape == "no_name":
        template.dns_names = List[String]()
        template.uri_names = [String(_URI)]
    else:
        raise Error("no host certificate shape is named " + String(shape))
    return template^
