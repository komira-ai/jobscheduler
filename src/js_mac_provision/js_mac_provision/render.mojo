# =============================================================================
# render.mojo: the text of the anchor: a pure function of the uid range, the endpoints and the anchor name. The same
# input gives the same bytes, endpoints sorted and repeated ones once.
#
# The port of `crates/js-mac-provision/src/render.rs`. Every rule is `quick`, so the first rule that matches ends
# the evaluation and nothing later in the main ruleset can reopen what a rule here closed. Every rule carries
# `user`, so none touches a process outside the range.
# =============================================================================

from .policy import AnchorName, Endpoint, UidRange

# The address range that holds the cloud metadata address, refused whole.
comptime LINK_LOCAL: String = "169.254.0.0/16"


def _sorted_unique(endpoints: List[Endpoint]) -> List[Endpoint]:
    """The endpoints ordered by address then port, each once."""
    var out = List[Endpoint]()
    for i in range(len(endpoints)):
        var position = 0
        var present = False
        while position < len(out) and out[position].less_than(endpoints[i]):
            position += 1
        if position < len(out) and out[position] == endpoints[i]:
            present = True
        if not present:
            out.insert(position, endpoints[i].copy())
    return out^


def render(uids: UidRange, endpoints: List[Endpoint], anchor: AnchorName) -> String:
    """The anchor's rules for `uids`, which may connect over TCP to `endpoints` and over IPv4 loopback, and to
    nothing else.

    In order:
    1. link-local (169.254.0.0/16, the metadata address) refused, so no later edit of the endpoint list can open it;
    2. IPv4 loopback to IPv4 loopback passed (pf cannot tell which user owns the other end of a loopback
       connection, see the Rust crate's README);
    3. one pass per endpoint, sorted, with `keep state` so the answers come back;
    4. IPv6 refused;
    5. everything else over TCP and UDP refused.

    The blocked connections are `block return`, but on macOS a blocked TCP connect is not refused: it is dropped
    silently and the pool user's `connect` waits until its own timeout. pf builds the reset of a `block return`
    only after `pf_check_proto_cksum` accepts the packet (xnu `bsd/net/pf.c`, in `pf_test_rule`), and an outbound
    SYN on an interface set up with TCP checksum assist reaches pf with its checksum not yet completed
    (`pf_inet_hook` in `bsd/net/pf_ioctl.c` completes it only for interfaces without that assist). The connection
    is still blocked; what shows that is the blocking rule's packet counter (`pfctl -a <anchor> -s rules -vv`),
    not the error the client gets. No rule text changes this.

    pf matches `user` on TCP and UDP only; ICMP and other protocols are not limited by this anchor."""
    var user = uids.pf_user()
    var text = String()
    text += "# js-mac-provision: egress of pool uids " + String(uids) + " (anchor " + String(anchor) + "). Generated; do not edit.\n"
    text += "block return out quick inet proto { tcp, udp } from any to " + LINK_LOCAL + " user " + user + "\n"
    text += "pass out quick on lo0 inet proto { tcp, udp } from 127.0.0.0/8 to 127.0.0.0/8 user " + user + " keep state\n"
    var sorted = _sorted_unique(endpoints)
    for i in range(len(sorted)):
        text += (
            "pass out quick inet proto tcp from any to "
            + String(sorted[i].addr())
            + " port "
            + String(sorted[i].port())
            + " user "
            + user
            + " keep state\n"
        )
    text += "block return out quick inet6 proto { tcp, udp } from any to any user " + user + "\n"
    text += "block return out quick proto { tcp, udp } from any to any user " + user + "\n"
    return text^
