# =============================================================================
# test_job_tls.mojo: the TLS of the job port.
#
# The port of the job acceptor of crates/js-lease-server/src/tls.rs
# (`Tls::job_acceptor`): the server's certificate and key, with ALPN offering
# HTTP/2 and HTTP/1.1. The port served over TLS is run against the built
# program by src/js_server_wire.
# =============================================================================

from std.testing import assert_true

from js_server.port import job_tls
from js_server.testing import HostCa, shapes


def test_the_job_port_takes_a_certificate_and_its_own_key() raises:
    """A certificate with its own key makes the job port's TLS."""
    var ca = HostCa.new()
    var leaf = ca.issue(shapes()[0])
    _ = job_tls(leaf.cert_pem(), leaf.key_pem())


def test_a_certificate_with_another_key_is_refused() raises:
    """A certificate with the key of another certificate is refused by the
    TLS setup, so the start refuses it rather than serving a pair no client
    can finish a handshake with."""
    var ca = HostCa.new()
    var first = ca.issue(shapes()[0])
    var second = ca.issue(shapes()[0])
    var refused = False
    try:
        _ = job_tls(first.cert_pem(), second.key_pem())
    except:
        refused = True
    assert_true(refused)


def main() raises:
    test_the_job_port_takes_a_certificate_and_its_own_key()
    test_a_certificate_with_another_key_is_refused()
    print("test_job_tls: PASS")
