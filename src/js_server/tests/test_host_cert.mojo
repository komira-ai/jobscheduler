# =============================================================================
# test_host_cert.mojo: the shape of a host certificate (js_server.host_cert).
#
# The port of crates/js-lease-server/src/host_cert_tests.rs onto the
# certificates of tests/fixtures/host_certs, which one test CA signs (every
# one of them verifies as a client certificate against `host_ca.pem`, so only
# its shape tells them apart). The cases:
#   * the host certificate of `farm-1` (one DNS name, `clientAuth` only, not a
#     CA's, and a URI SAN that is not read) names `farm-1`;
#   * a CA's certificate, one whose usage holds `serverAuth` too, one with no
#     extended key usage, one with two DNS names, one with none (a URI only)
#     and one whose DNS name is not a host id are each refused with their
#     fault, word for word as the Rust server words it;
#   * bytes that are no certificate are unreadable;
#   * when a certificate breaks several rules, the first in the Rust order is
#     the fault: a CA's certificate with `clientAuth` only and one DNS name is
#     `Authority`, and one with no usage and one DNS name is `KeyUsage`.
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_true

from js_server.host_cert import CertFault, host_of


comptime _DIR: StaticString = "tests/fixtures/host_certs/"


def _der(name: String) raises -> List[UInt8]:
    """The DER of the fixture certificate `name`."""
    return Path(String(_DIR) + name + "_cert.der").read_bytes()


def _fault(name: String) raises -> CertFault:
    """The fault of the fixture `name`; raises when it is admitted."""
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


def main() raises:
    test_a_host_certificate_names_its_host()
    test_each_wrong_shape_is_refused_with_its_fault()
    test_bytes_that_are_no_certificate_are_unreadable()
    test_each_fault_has_the_rust_text()
    print("test_host_cert: PASS")
