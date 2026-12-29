# =============================================================================
# test_tailscale_mint.mojo: the auth key per launch: the request's shape and
# its auth, the token's reuse by the injected clock, and the steps the launch
# gets.
#
# The port of crates/js-lease-server/tests/network/tailscale_mint.rs (the six
# tests), over a `ManualClock` and a canned loopback server. `js_network.
# testing` runs a call of a mode on a second thread while this thread serves
# the canned server (`run_prepare`, `run_check`), and holds the fixtures: the
# server with the four Tailscale routes (`tailscale_server`), the host, the
# launch (`ctx`), the mode over a server and a clock (`mode_at`), and
# `count`, the number of requests a route has had. A time is whole
# nanoseconds.
# =============================================================================

from clock import ManualClock
from json import parse_json_value
from std.testing import assert_equal, assert_false, assert_true

from js_elastic import BootStep

from js_network import (
    ApiFailure,
    AUTH_KEY_PATH,
    AUTH_KEY_SLOT,
    MAX_KEY_VALID_FOR_SECS,
    NetworkError,
    TOKEN_REFRESH_MARGIN_NS,
)
from js_network.testing import (
    AUTH_KEY,
    CLIENT_SECRET,
    KEY_ROUTE,
    TAG,
    TEN_MINUTES_NS,
    TOKEN,
    TOKEN_ROUTE,
    count,
    ctx,
    host,
    mode_at,
    run_check,
    run_prepare,
    tailscale_server,
    tailscale_server_without,
)
from js_provider_lambdalabs import Reply

comptime SECOND_NS: UInt64 = 1_000_000_000


def _clock() -> ManualClock:
    return ManualClock(UInt64(1_000_000_000_000))


def test_the_key_request_is_ephemeral_single_use_tagged_and_authorised() raises:
    """The token is asked for by the client-credentials grant with the client's
    id and secret as a form and no authorization; the key request is single
    use, ephemeral, pre-approved, tagged, ten minutes, described by the host,
    sent with the token as a bearer, as JSON."""
    var name = host()
    var server = tailscale_server(name.as_str())
    var mode = mode_at(server, _clock())
    var out = run_prepare(server, mode, ctx(name, TEN_MINUTES_NS))
    assert_false(Bool(out.error))

    var seen = server.seen()
    assert_equal(len(seen), 2)
    assert_equal(seen[0].method + " " + seen[0].target, String(TOKEN_ROUTE))
    assert_equal(seen[0].header("content-type").value(), "application/x-www-form-urlencoded")
    assert_equal(seen[0].header("accept").value(), "application/json")
    assert_equal(
        seen[0].body_text(),
        "grant_type=client_credentials&client_id=client-id-1&client_secret=" + String(CLIENT_SECRET),
    )
    assert_false(Bool(seen[0].header("authorization")))

    assert_equal(seen[1].method + " " + seen[1].target, String(KEY_ROUTE))
    assert_equal(seen[1].header("authorization").value(), "Bearer " + String(TOKEN))
    assert_equal(seen[1].header("content-type").value(), "application/json")
    var sent = parse_json_value(seen[1].body_text())
    var create = sent.get("capabilities").get("devices").get("create")
    assert_false(create.get("reusable").as_bool())
    assert_true(create.get("ephemeral").as_bool())
    assert_true(create.get("preauthorized").as_bool())
    assert_equal(create.get("tags").array_len(), 1)
    assert_equal(create.get("tags").element_at(0).as_string(), String(TAG))
    assert_equal(create.num_members(), 4)
    assert_equal(sent.get("expirySeconds").as_int64(), Int64(600))
    assert_equal(sent.get("description").as_string(), name.as_str())
    assert_equal(sent.num_members(), 3)


def test_the_contribution_names_the_key_by_slot_and_describe_is_the_same_steps() raises:
    """A launch gets the key as a secret in its slot; the steps name the slot
    and the file: the archive is fetched with its hash, the key file is
    written before `tailscale up` reads it, and the file is removed last.
    `describe` gives the same steps and calls nothing."""
    var name = host()
    var server = tailscale_server(name.as_str())
    var mode = mode_at(server, _clock())
    var launch = ctx(name, TEN_MINUTES_NS)

    var described = mode.describe(launch)
    assert_equal(len(server.seen()), 0)

    var out = run_prepare(server, mode, launch)
    assert_false(Bool(out.error))
    ref contribution = out.contribution.value()
    assert_equal(len(contribution.steps), len(described))
    for i in range(len(described)):
        assert_true(contribution.steps[i] == described[i], String(i))
    assert_equal(len(contribution.secrets), 1)
    assert_equal(contribution.secrets[0].slot.value, String(AUTH_KEY_SLOT))
    assert_equal(contribution.secrets[0].secret.expose(), String(AUTH_KEY))

    ref steps = contribution.steps
    assert_true(steps[0].is_fetch())
    var want = List[UInt8]()
    for _ in range(32):
        want.append(UInt8(0x5A))
    assert_true(steps[0].sha256 == want)
    var file = -1
    var up = -1
    for i in range(len(steps)):
        if steps[i].is_secret_file() and steps[i].path == String(AUTH_KEY_PATH) and steps[i].slot.value == String(AUTH_KEY_SLOT):
            file = i
        if steps[i].is_run() and len(steps[i].args) > 1 and steps[i].args[1] == "up":
            up = i
    assert_true(file >= 0, "the key file step")
    assert_true(up >= 0, "the tailscale up step")
    assert_true(file < up)
    var argv = steps[up].args.copy()
    var auth = String("--auth-key=file:") + String(AUTH_KEY_PATH)
    var named = String("--hostname=") + name.as_str()
    var has_auth = False
    var has_name = False
    var has_dns = False
    for arg in argv:
        has_auth = has_auth or arg == auth
        has_name = has_name or arg == named
        has_dns = has_dns or arg == "--accept-dns=true"
    assert_true(has_auth and has_name and has_dns, String(steps[up]))
    var last = List[String]()
    last.append("rm")
    last.append("-f")
    last.append("--")
    last.append(String(AUTH_KEY_PATH))
    assert_true(steps[len(steps) - 1] == BootStep.Run(last^))
    var shown = String("")
    for step in steps:
        shown += String(step) + "\n"
    assert_true(shown.find(String(AUTH_KEY)) < 0, "no step holds the key's text")


def test_the_steps_are_the_seven_of_the_join_in_order() raises:
    """A launch gets seven steps in order: fetch the build, unpack it, write the
    key file, start the daemon, wait for its socket, bring the host up, remove
    the key file, each with its documented arguments."""
    var name = host()
    var server = tailscale_server(name.as_str())
    var steps = mode_at(server, _clock()).describe(ctx(name, TEN_MINUTES_NS))
    assert_equal(len(steps), 7)
    assert_true(steps[0].is_fetch())
    assert_equal(steps[0].url, "https://pkgs.example.org/tailscale_static_amd64.tgz")
    assert_equal(steps[0].dest, "/usr/local/lib/tailscale.tgz")
    assert_true(steps[1].is_run())
    var tar: List[String] = [
        "tar",
        "-xzf",
        "/usr/local/lib/tailscale.tgz",
        "--strip-components=1",
        "-C",
        "/usr/local/bin",
    ]
    assert_true(steps[1].args == tar)
    assert_true(steps[2].is_secret_file())
    assert_equal(steps[2].path, String(AUTH_KEY_PATH))
    var daemon: List[String] = [
        "systemd-run",
        "--unit=tailscaled",
        "/usr/local/bin/tailscaled",
        "--state=/var/lib/tailscale/tailscaled.state",
    ]
    assert_true(steps[3].args == daemon)
    var script = String('i=0; until [ -S "$1" ]; do i=$((i+1)); if [ "$i" -gt 30 ]; then ')
    script += 'logger -t jobscheduler "tailscaled socket $1 not up after 30 s"; exit 1; fi; sleep 1; done'
    var wait: List[String] = [
        "sh",
        "-c",
        script,
        "sh",
        "/var/run/tailscale/tailscaled.sock",
    ]
    assert_true(steps[4].args == wait)
    var up: List[String] = [
        "/usr/local/bin/tailscale",
        "up",
        "--auth-key=file:/etc/jobscheduler/ts-authkey",
        "--hostname=" + name.as_str(),
        "--accept-dns=true",
    ]
    assert_true(steps[5].args == up)
    var rm: List[String] = ["rm", "-f", "--", "/etc/jobscheduler/ts-authkey"]
    assert_true(steps[6].args == rm)


def test_the_token_is_reused_until_a_minute_before_it_expires() raises:
    """The access token is reused while the clock is more than the refresh
    margin before its expiry, and fetched again at the margin, to the
    second."""
    var name = host()
    var server = tailscale_server(name.as_str())
    var clock = _clock()
    var mode = mode_at(server, clock)
    var launch = ctx(name, TEN_MINUTES_NS)

    assert_false(Bool(run_prepare(server, mode, launch).error))
    assert_false(Bool(run_prepare(server, mode, launch).error))
    assert_equal(count(server, String(TOKEN_ROUTE)), 1)

    # The token lives 3600 s; one second short of the margin it is still good.
    clock.advance_ns(UInt64(3600) * SECOND_NS - TOKEN_REFRESH_MARGIN_NS - SECOND_NS)
    assert_false(Bool(run_prepare(server, mode, launch).error))
    assert_equal(count(server, String(TOKEN_ROUTE)), 1)

    clock.advance_ns(SECOND_NS)
    assert_false(Bool(run_prepare(server, mode, launch).error))
    assert_equal(count(server, String(TOKEN_ROUTE)), 2)
    assert_equal(count(server, String(KEY_ROUTE)), 4)
    assert_equal(TOKEN_REFRESH_MARGIN_NS, UInt64(60) * SECOND_NS)


def test_a_refused_token_is_fetched_again_on_the_next_launch() raises:
    """A token the API refuses (revoked, say) is dropped, so the next launch
    fetches another and succeeds."""
    var name = host()
    var server = tailscale_server_without(name.as_str(), [String(KEY_ROUTE)])
    server.on(String(KEY_ROUTE), Reply.json(401, "{}"))
    server.on(String(KEY_ROUTE), Reply.json(200, '{"key":"' + String(AUTH_KEY) + '"}'))
    var mode = mode_at(server, _clock())
    var launch = ctx(name, TEN_MINUTES_NS)

    var first = run_prepare(server, mode, launch)
    assert_true(Bool(first.error))
    assert_true(first.error.value() == NetworkError.key_mint(ApiFailure.rejected(401)))
    assert_equal(count(server, String(TOKEN_ROUTE)), 1)

    var second = run_prepare(server, mode, launch)
    assert_false(Bool(second.error))
    assert_equal(count(server, String(TOKEN_ROUTE)), 2)


def _expiry_sent(secs_ns: UInt64) raises -> Int64:
    var name = host()
    var server = tailscale_server(name.as_str())
    var mode = mode_at(server, _clock())
    var out = run_prepare(server, mode, ctx(name, secs_ns))
    assert_false(Bool(out.error))
    var seen = server.seen()
    var sent = parse_json_value(seen[len(seen) - 1].body_text())
    return sent.get("expirySeconds").as_int64()


def test_a_key_lifetime_is_one_second_to_the_maximum() raises:
    """A lifetime of one second to the maximum is accepted and goes out as
    `expirySeconds` in whole seconds; zero, under a second and over the
    maximum are refused before any call is made."""
    assert_equal(MAX_KEY_VALID_FOR_SECS, 3600)
    assert_equal(_expiry_sent(SECOND_NS), Int64(1))
    assert_equal(_expiry_sent(UInt64(1_999_999_999)), Int64(1))
    assert_equal(_expiry_sent(UInt64(MAX_KEY_VALID_FOR_SECS) * SECOND_NS), Int64(3600))
    var refused: List[UInt64] = [UInt64(0), UInt64(999_000_000), UInt64(3601) * SECOND_NS]
    for asked in refused:
        var name = host()
        var server = tailscale_server(name.as_str())
        var mode = mode_at(server, _clock())
        var out = run_prepare(server, mode, ctx(name, asked))
        assert_true(Bool(out.error), String(asked))
        assert_true(out.error.value() == NetworkError.key_lifetime(asked, UInt64(MAX_KEY_VALID_FOR_SECS)))
        assert_equal(len(server.seen()), 0, String(asked))


def test_check_fetches_a_token_and_mints_no_key() raises:
    """`check` exchanges the OAuth client for a token and creates nothing: one
    token request over two checks, no key request."""
    var name = host()
    var server = tailscale_server(name.as_str())
    var mode = mode_at(server, _clock())
    assert_false(Bool(run_check(server, mode).error))
    assert_false(Bool(run_check(server, mode).error))
    assert_equal(count(server, String(TOKEN_ROUTE)), 1)
    assert_equal(count(server, String(KEY_ROUTE)), 0)
    assert_equal(len(server.seen()), 1)


def main() raises:
    test_the_key_request_is_ephemeral_single_use_tagged_and_authorised()
    test_the_contribution_names_the_key_by_slot_and_describe_is_the_same_steps()
    test_the_steps_are_the_seven_of_the_join_in_order()
    test_the_token_is_reused_until_a_minute_before_it_expires()
    test_a_refused_token_is_fetched_again_on_the_next_launch()
    test_a_key_lifetime_is_one_second_to_the_maximum()
    test_check_fetches_a_token_and_mints_no_key()
    print("test_tailscale_mint: PASS")
