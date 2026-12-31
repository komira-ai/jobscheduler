# =============================================================================
# test_host_cert.mojo: the shape of a host certificate (js_server.host_cert).
#
# The port of crates/js-lease-server/src/host_cert_tests.rs onto host
# certificates a test CA issues in memory as the test runs
# (`js_server.testing.HostCa`, one leaf of each shape, so only its shape tells
# them apart). The cases:
#   * the host certificate of `farm-1` (one DNS name, `clientAuth` only, not a
#     CA's, and a URI SAN that is not read) names `farm-1`;
#   * a CA's certificate, one whose usage holds `serverAuth` too, one with no
#     extended key usage, one with two DNS names, one with none (a URI only)
#     and one whose DNS name is not a host id are each refused with their
#     fault, word for word as the Rust server words it;
#   * bytes that are no certificate are unreadable;
#   * when a certificate breaks several rules, the first in the Rust order is
#     the fault: a CA's certificate with `clientAuth` only and one DNS name is
#     `Authority`, and one with no usage and one DNS name is `KeyUsage`;
#   * the test CA's leaves and its own certificate come out as PEM that
#     decodes to the same certificate, with a key that is the certificate's,
#     and a name that is no shape is refused.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from crypto.cert import P256PrivateKey
from encoding.pem import PEM_LABEL_CERTIFICATE, pem_decode
from js_server.host_cert import CertFault, host_of
from js_server.testing import HostCa, shapes


def _der(name: String) raises -> List[UInt8]:
    """The DER of a new leaf of the shape `name`, from a new test CA."""
    var ca = HostCa.new()
    return ca.issue(name).der.copy()


def _fault(name: String) raises -> CertFault:
    """The fault of a leaf of the shape `name`; raises when it is admitted."""
    var der = _der(name)
    try:
        _ = host_of(Span(der))
    except e:
        return e
    raise Error(name + " was admitted")


def _fault_of(der: List[UInt8]) raises -> CertFault:
    """The fault of the bytes `der`; raises when they are admitted."""
    try:
        _ = host_of(Span(der))
    except e:
        return e
    raise Error("the bytes were admitted")


def test_a_host_certificate_names_its_host() raises:
    """One DNS name, `clientAuth` only, an end entity's: its host is the DNS
    name, whatever URI it also carries."""
    var der = _der("farm_1")
    assert_equal(host_of(Span(der)).as_str(), "farm-1")
    var other = _der("farm_2")
    assert_equal(host_of(Span(other)).as_str(), "farm-2")


def test_each_wrong_shape_is_refused_with_its_fault() raises:
    """Each certificate of the wrong shape is refused with its own fault."""
    assert_true(_fault("authority") == CertFault.Authority)
    assert_true(_fault("server_too") == CertFault.KeyUsage)
    assert_true(_fault("no_usage") == CertFault.KeyUsage)
    assert_true(_fault("two_names") == CertFault.HostCount)
    assert_true(_fault("no_name") == CertFault.HostCount)
    assert_true(_fault("bad_id") == CertFault.HostId)


def test_bytes_that_are_no_certificate_are_unreadable() raises:
    """Empty bytes, and a certificate cut short, cannot be read."""
    var empty = List[UInt8]()
    assert_true(_fault_of(empty) == CertFault.Unreadable)
    var der = _der("farm_1")
    var cut = List[UInt8]()
    for i in range(len(der) // 2):
        cut.append(der[i])
    assert_true(_fault_of(cut) == CertFault.Unreadable)


def test_each_fault_has_the_rust_text() raises:
    """The text of each fault is the Rust server's, word for word."""
    assert_equal(String(CertFault.Unreadable), "the certificate cannot be read")
    assert_equal(String(CertFault.Authority), "the certificate is a CA's, not an end entity's")
    assert_equal(
        String(CertFault.KeyUsage),
        "the certificate's extended key usage must be clientAuth and nothing else",
    )
    assert_equal(String(CertFault.HostCount), "the certificate must have exactly one DNS name")
    assert_equal(String(CertFault.HostId), "the DNS name of the certificate is not a valid host id")
    assert_true(CertFault.HostId != CertFault.HostCount)


def test_the_test_ca_issues_each_shape_as_pem_with_its_key() raises:
    """Each leaf the test CA issues, and the CA's own certificate, comes out
    as PEM that decodes to the same DER, with a key whose PEM reads back as
    the certificate's own key; a name that is no shape is refused."""
    var ca = HostCa.new()
    for shape in shapes():
        var leaf = ca.issue(shape)
        assert_true(pem_decode(leaf.cert_pem(), PEM_LABEL_CERTIFICATE) == leaf.der, shape)
        assert_true(P256PrivateKey.from_pem(leaf.key_pem()).matches_certificate(Span(leaf.der)), shape)
        assert_false(ca.ca.key.matches_certificate(Span(leaf.der)), shape)
    assert_true(pem_decode(ca.ca.cert_pem(), PEM_LABEL_CERTIFICATE) == ca.ca.der)
    assert_true(ca.ca.key.matches_certificate(Span(ca.ca.der)))
    var refused = False
    try:
        _ = ca.issue("no_such_shape")
    except e:
        assert_equal(String(e), "no host certificate shape is named no_such_shape")
        refused = True
    assert_true(refused, "a name that is no shape is refused")


def main() raises:
    test_a_host_certificate_names_its_host()
    test_each_wrong_shape_is_refused_with_its_fault()
    test_bytes_that_are_no_certificate_are_unreadable()
    test_each_fault_has_the_rust_text()
    test_the_test_ca_issues_each_shape_as_pem_with_its_key()
    print("test_host_cert: PASS")
