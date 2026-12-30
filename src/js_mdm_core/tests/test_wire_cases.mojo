# =============================================================================
# test_wire_cases.mojo: cases the ported tests leave out: the comparison of socket addresses of the IPv6 family, and an
# ADE profile whose text field holds another kind of value.
#
# No Rust counterpart: the Rust crate compares `SocketAddr` by derive and reads the profile with serde, which names the
# wrong type; the package carries both rules, so each has a test of its own.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import AdeProfile, SocketAddr
from js_mdm_core.testing import golden

comptime DNS = "mdm.example.com"


def test_socket_addresses_compare_by_ip_scope_and_port() raises:
    var a = SocketAddr.parse("[2001:db8::53]:853").value()
    assert_true(a == SocketAddr.parse("[2001:DB8:0:0:0:0:0:53]:853").value())
    assert_false(a == SocketAddr.parse("[2001:db8::54]:853").value())
    assert_false(a == SocketAddr.parse("[2001:db8::53]:854").value())
    assert_false(a == SocketAddr.parse("[2001:db8::53%1]:853").value())
    assert_false(a == SocketAddr.parse("192.0.2.53:853").value())
    assert_true(a != SocketAddr.parse("[2001:db8::53]:854").value())
    assert_true(SocketAddr.parse("[fe80::1%2]:53").value() == SocketAddr.parse("[fe80::1%2]:53").value())
    assert_false(SocketAddr.parse("[fe80::1%2]:53").value() == SocketAddr.parse("[fe80::1%3]:53").value())


def test_a_profile_text_field_of_another_kind_is_refused() raises:
    var text = golden("example/ade_profile.json").replace('"profile_name": "Example MDM"', '"profile_name": 5')
    var refused = False
    try:
        _ = AdeProfile.parse(text, DNS)
    except e:
        refused = e.is_json()
    assert_true(refused)


def main() raises:
    test_socket_addresses_compare_by_ip_scope_and_port()
    test_a_profile_text_field_of_another_kind_is_refused()
    print("test_wire_cases: PASS")
