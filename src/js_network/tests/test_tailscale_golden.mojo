# =============================================================================
# test_tailscale_golden.mojo: the tailscale mode's steps rendered into the boot
# script, masked, against the Rust crate's file, and the socket wait inside it.
#
# The port of the tailscale cases of crates/js-lease-server/tests/network/golden.rs:
#   the_tailscale_script_matches_its_golden_file (the whole masked script of a
#     plan under the tailscale mode, against
#     crates/js-lease-server/tests/network/golden/tailscale_masked.sh, which is
#     the Rust crate's own file: `test_data`),
#   the_socket_wait_follows_the_daemon_and_precedes_up_and_is_bounded,
#   tailscale_up_accepts_dns.
# The Rust test also asserts that the fake saw no request while the script was
# rendered; here the mode is built over a port nothing listens on and only
# `describe` is called, which takes no clock and makes no call, so there is no
# server to ask. Added: the socket wait program's text and its constants, which
# the golden file holds only as rendered.
# Not ported, with the reason: `the_default_mode_script_matches_its_golden_file`,
# `the_agent_unit_restarts_always_and_has_no_restart_prevent_status`,
# `the_agent_unit_names_its_roots_and_requires_the_scratch_mount` and
# `the_boot_payload_unit_names_the_engine_runtime_and_its_opt_in` test the
# renderer's own text of the agent and its unit, not the network layer, so they
# belong to js_bootstrap's tests; the other files of that Rust directory
# (lambda_host, metadata_block, packaged_unit, render, render_limits, userns)
# are the renderer's too; `one_layer.rs` holds a provider test over the payload
# builder of js_bootstrap and scans the Rust crates' source files for names, which
# has no Mojo counterpart.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bootstrap import render_masked

from js_network import SOCKET_PATH, SOCKET_WAIT_ATTEMPTS
from js_network._kit import TEN_MINUTES_NS, clock, ctx, host, mode_at, plan
from js_network._testing import closed_port_url
from js_network.tailscale import socket_wait_script


def _golden() raises -> String:
    with open("golden/tailscale_masked.sh", "r") as f:
        return f.read()


def _masked_tailscale_script() raises -> String:
    var name = host()
    var mode = mode_at(closed_port_url(), clock())
    var boot = plan(name)
    boot.network = mode.describe(ctx(name, TEN_MINUTES_NS))
    return render_masked(boot).replace(name.as_str(), "<HOST>")


def test_the_tailscale_script_matches_its_golden_file() raises:
    """Asserts the whole masked script of a plan under the tailscale mode: the
    archive fetched and checked, the key file written and removed, and the key
    file in the cleanup list. A change to the script is a change to the file.
    Catches a step, an argument or an order that changed."""
    assert_true(_masked_tailscale_script() == _golden(), "the tailscale script changed")


def test_the_socket_wait_follows_the_daemon_and_precedes_up_and_is_bounded() raises:
    """Asserts that the wait for the daemon's socket comes after the daemon is
    started and before `tailscale up`, that it is a loop of at most 30
    one-second checks, that it ends in a `logger` line and a non-zero exit, and
    that the socket is an argument of the program, not part of it. Catches a
    wait moved, widened to no bound, or without its log line."""
    var lines = _masked_tailscale_script().split("\n")
    var daemon = -1
    var wait = -1
    var up = -1
    for i in range(len(lines)):
        if String(lines[i]).startswith("systemd-run --unit=tailscaled "):
            assert_equal(daemon, -1)
            daemon = i
        if String(lines[i]).startswith("sh -c 'i=0; until [ -S "):
            assert_equal(wait, -1)
            wait = i
        if String(lines[i]).startswith("/usr/local/bin/tailscale up "):
            assert_equal(up, -1)
            up = i
    assert_true(daemon >= 0 and wait >= 0 and up >= 0)
    assert_true(daemon < wait and wait < up, String(daemon) + " " + String(wait) + " " + String(up))
    var line = String(lines[wait])
    assert_true('[ "$i" -gt 30 ]' in line, line)
    assert_true("sleep 1" in line, line)
    assert_true("logger -t jobscheduler" in line, line)
    assert_true("exit 1" in line, line)
    assert_true(line.endswith(" sh /var/run/tailscale/tailscaled.sock"), line)


def test_tailscale_up_accepts_dns() raises:
    """Asserts that `tailscale up` accepts the tailnet's DNS, so the host resolves
    the MagicDNS name of the server's advertised URL, and never turns it off.
    Catches a flag turned to `false`."""
    var found = False
    for line in _masked_tailscale_script().split("\n"):
        if String(line).startswith("/usr/local/bin/tailscale up "):
            found = True
            assert_true(String(line).endswith(" --accept-dns=true"), String(line))
            assert_true("--accept-dns=false" not in String(line), String(line))
    assert_true(found)


def test_the_socket_wait_program_is_a_constant_with_the_socket_as_its_argument() raises:
    """Asserts the whole text of the wait program and its constants: it checks
    once a second at most 30 times for the socket named by `$1`, then logs and
    exits non-zero, which stops the boot. Catches a value spliced into the
    program text."""
    assert_equal(
        socket_wait_script(),
        'i=0; until [ -S "$1" ]; do i=$((i+1)); if [ "$i" -gt 30 ]; then logger -t jobscheduler'
        ' "tailscaled socket $1 not up after 30 s"; exit 1; fi; sleep 1; done',
    )
    assert_equal(SOCKET_WAIT_ATTEMPTS, 30)
    assert_equal(String(SOCKET_PATH), "/var/run/tailscale/tailscaled.sock")


def main() raises:
    test_the_tailscale_script_matches_its_golden_file()
    test_the_socket_wait_follows_the_daemon_and_precedes_up_and_is_bounded()
    test_tailscale_up_accepts_dns()
    test_the_socket_wait_program_is_a_constant_with_the_socket_as_its_argument()
    print("test_tailscale_golden: PASS")
