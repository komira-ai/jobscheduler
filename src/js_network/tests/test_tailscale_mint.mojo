# =============================================================================
# test_tailscale_mint.mojo: the auth key per launch: the request's shape and its
# auth, the token's reuse by the injected clock, the steps a launch gets, and
# the check (js_network.tailscale, js_network.tailscale_api).
#
# The port of crates/js-lease-server/tests/network/tailscale_mint.rs, all seven
# tests:
#   the_key_request_is_ephemeral_single_use_tagged_and_authorised,
#   the_contribution_names_the_key_by_slot_and_describe_is_the_same_steps,
#   the_token_is_reused_until_a_minute_before_it_expires,
#   a_refused_token_is_fetched_again_on_the_next_launch,
#   a_key_lifetime_is_one_second_to_the_maximum,
#   check_fetches_a_token_and_mints_no_key.
# The Rust test compares the key request's body as a JSON value; the Rust writer
# is serde_json without `preserve_order`, so the body's keys come out sorted, and
# the test here holds the exact text. Added: the constants (the key slot, the key
# file, the lifetime limit, the refresh margin), and the key description cut at
# the limit (the inline test of tailscale.rs, `a_key_description_is_cut_at_the_limit`).
# Time is a `ManualClock`; no case reads the clock or sleeps.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_network import (
    ApiFailure,
    AUTH_KEY_PATH,
    AUTH_KEY_SLOT,
    KEY_DESCRIPTION_MAX,
    MAX_KEY_VALID_FOR_NS,
    NetworkError,
    TOKEN_REFRESH_MARGIN_NS,
)
from js_network.tailscale import key_description
from js_network._kit import (
    OP_CHECK,
    SECOND_NS,
    TAG,
    TEN_MINUTES_NS,
    ModeLeg,
    binary,
    clock,
    ctx,
    host,
    mode_at,
)
from js_network._testing import AUTH_KEY, CLIENT_SECRET, KEY_ROUTE, TOKEN, TOKEN_ROUTE, Fake, Reply


def test_the_key_request_is_ephemeral_single_use_tagged_and_authorised() raises:
    """Asserts the key request: single-use, ephemeral, pre-approved, tagged,
    ten minutes, described by the host, sent with the access token as a bearer,
    as JSON, with its keys in sorted order; and that the token was asked for by
    the client-credentials grant with the client's id and secret as a form.
    Catches a reusable key, a key that is not pre-approved, a token sent in the
    wrong header and a secret in the wrong encoding."""
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    var leg = ModeLeg(mode_at(fake.url(), clock()), name)
    fake.during(leg)
    assert_false(leg.failed(), leg.said())

    var seen = fake.seen()
    assert_equal(len(seen), 2)
    var token = seen[0].copy()
    assert_equal(token.route(), String(TOKEN_ROUTE))
    assert_equal(token.header("content-type").value(), "application/x-www-form-urlencoded")
    assert_equal(
        token.body,
        "grant_type=client_credentials&client_id=client-id-1&client_secret=" + String(CLIENT_SECRET),
    )
    assert_false(Bool(token.header("authorization")))

    var mint = seen[1].copy()
    assert_equal(mint.route(), String(KEY_ROUTE))
    assert_equal(mint.header("authorization").value(), "Bearer " + String(TOKEN))
    assert_equal(mint.header("content-type").value(), "application/json")
    assert_equal(
        mint.body,
        '{"capabilities":{"devices":{"create":{"ephemeral":true,"preauthorized":true,"reusable":false,"tags":["'
        + String(TAG)
        + '"]}}},"description":"'
        + name.as_str()
        + '","expirySeconds":600}',
    )


def test_the_contribution_names_the_key_by_slot_and_describe_is_the_same_steps() raises:
    """Asserts that a launch gets the key as a secret in its slot, and that the
    steps name the slot and the file: the archive is fetched with its hash, then
    the key file is written, `tailscale up` reads it, and the file is removed
    last. `describe` gives the same steps and calls nothing, and no step holds
    the key's text. Catches a key spliced into a step and a describe that
    differs from prepare."""
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    var mode = mode_at(fake.url(), clock())
    var described = mode.describe(ctx(name, TEN_MINUTES_NS))
    assert_equal(len(fake.seen()), 0)

    var leg = ModeLeg(mode^, name)
    fake.during(leg)
    assert_false(leg.failed(), leg.said())
    assert_equal(len(leg.steps), len(described))
    for i in range(len(described)):
        assert_true(leg.steps[i] == described[i], String(i))
    assert_equal(len(leg.slots), 1)
    assert_equal(leg.slots[0], String(AUTH_KEY_SLOT))
    assert_equal(leg.secrets[0], String(AUTH_KEY))

    var steps = leg.steps.copy()
    assert_true(steps[0].is_fetch())
    assert_equal(steps[0].url, "https://pkgs.example.org/tailscale_static_amd64.tgz")
    assert_true(steps[0].sha256 == binary().sha256)
    assert_equal(steps[0].dest, "/usr/local/lib/tailscale.tgz")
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
    assert_true("--auth-key=file:" + String(AUTH_KEY_PATH) in argv)
    assert_true("--hostname=" + name.as_str() in argv)
    assert_true("--accept-dns=true" in argv)
    var last = steps[len(steps) - 1].copy()
    assert_true(last.is_run())
    assert_equal(len(last.args), 4)
    assert_equal(last.args[0], "rm")
    assert_equal(last.args[1], "-f")
    assert_equal(last.args[2], "--")
    assert_equal(last.args[3], String(AUTH_KEY_PATH))
    var shown = String("")
    for ref step in steps:
        shown += String(step) + "\n"
    assert_false(String(AUTH_KEY) in shown, shown)


def test_the_token_is_reused_until_a_minute_before_it_expires() raises:
    """Asserts that the access token is reused while the clock is more than the
    refresh margin before its expiry, and fetched again at the margin, to the
    second: the token lives 3600 s, so it is good one second short of the margin
    and replaced at it. Catches a token kept past its expiry, one fetched for
    every launch, and a margin off by a second."""
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    var manual = clock()
    var leg = ModeLeg(mode_at(fake.url(), manual), name)

    fake.during(leg)
    fake.during(leg)
    assert_equal(fake.count(String(TOKEN_ROUTE)), 1)

    # The token lives 3600 s; one second short of the margin it is still good.
    manual.advance_ns(UInt64(3600) * SECOND_NS - TOKEN_REFRESH_MARGIN_NS - SECOND_NS)
    fake.during(leg)
    assert_equal(fake.count(String(TOKEN_ROUTE)), 1)

    manual.advance_ns(SECOND_NS)
    fake.during(leg)
    assert_equal(fake.count(String(TOKEN_ROUTE)), 2)
    assert_equal(fake.count(String(KEY_ROUTE)), 4)
    assert_false(leg.failed(), leg.said())


def test_a_refused_token_is_fetched_again_on_the_next_launch() raises:
    """Asserts that a token the API refuses (revoked, say) is dropped, so the next
    launch fetches another and succeeds. Catches a client that keeps using a
    revoked token until it expires."""
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    fake.set(String(KEY_ROUTE), Reply.json(401, "{}"))
    fake.on(String(KEY_ROUTE), Reply.json(200, '{"key":"' + String(AUTH_KEY) + '"}'))
    var leg = ModeLeg(mode_at(fake.url(), clock()), name)

    fake.during(leg)
    assert_true(leg.error.value() == NetworkError.KeyMint(ApiFailure.Rejected(401)))
    assert_equal(fake.count(String(TOKEN_ROUTE)), 1)

    fake.during(leg)
    assert_false(leg.failed(), leg.said())
    assert_equal(fake.count(String(TOKEN_ROUTE)), 2)


def test_a_key_lifetime_is_one_second_to_the_maximum() raises:
    """Asserts the key lifetime limits to the second: 1 s to the maximum is
    accepted and goes out as `expirySeconds`; zero, under a second and over the
    maximum are refused with the duration asked in the text before any call is
    made. Catches a limit off by a second and a refusal made after the token was
    fetched."""
    var name = host()
    var accepted = List[UInt64]()
    accepted.append(SECOND_NS)
    accepted.append(MAX_KEY_VALID_FOR_NS)
    var secs = List[String]()
    secs.append("1")
    secs.append("3600")
    for i in range(len(accepted)):
        var fake = Fake.tailscale(name.as_str())
        var leg = ModeLeg(mode_at(fake.url(), clock()), name)
        leg.valid_for_ns = accepted[i]
        fake.during(leg)
        assert_false(leg.failed(), leg.said())
        var all = fake.seen()
        var sent = all[len(all) - 1].body
        assert_true(sent.endswith('"expirySeconds":' + secs[i] + "}"), sent)

    var refused = List[UInt64]()
    refused.append(0)
    refused.append(999_000_000)
    refused.append(MAX_KEY_VALID_FOR_NS + SECOND_NS)
    var shown = List[String]()
    shown.append("0ns")
    shown.append("999ms")
    shown.append("3601s")
    for i in range(len(refused)):
        var fake = Fake.tailscale(name.as_str())
        var leg = ModeLeg(mode_at(fake.url(), clock()), name)
        leg.valid_for_ns = refused[i]
        fake.during(leg)
        assert_true(leg.error.value() == NetworkError.KeyLifetime(refused[i], 3600))
        assert_equal(leg.said(), "network: a key may be valid for 1 to 3600 seconds, not " + shown[i])
        assert_equal(len(fake.seen()), 0, shown[i])


def test_check_fetches_a_token_and_mints_no_key() raises:
    """Asserts that `check` exchanges the OAuth client for a token and creates
    nothing: one token request, no key request, and a second check reuses the
    token. Catches a check that mints a key and one that asks again."""
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    var leg = ModeLeg(mode_at(fake.url(), clock()), name)
    leg.op = OP_CHECK
    fake.during(leg)
    fake.during(leg)
    assert_false(leg.failed(), leg.said())
    assert_equal(fake.count(String(TOKEN_ROUTE)), 1)
    assert_equal(fake.count(String(KEY_ROUTE)), 0)
    assert_equal(len(fake.seen()), 1)


def test_the_constants_of_the_mode() raises:
    """Asserts the slot and the file the key goes through and the limits: a key
    lives at most an hour, a token is refreshed a minute early, a description is
    at most 50 characters. Catches a changed slot name, which the golden script
    and the plan's secret slots share."""
    assert_equal(String(AUTH_KEY_SLOT), "network.tailscale.authkey")
    assert_equal(String(AUTH_KEY_PATH), "/etc/jobscheduler/ts-authkey")
    assert_equal(MAX_KEY_VALID_FOR_NS, UInt64(3_600_000_000_000))
    assert_equal(TOKEN_REFRESH_MARGIN_NS, UInt64(60_000_000_000))
    assert_equal(KEY_DESCRIPTION_MAX, 50)


def test_a_key_description_is_cut_at_the_limit() raises:
    """Asserts that a description of exactly the limit is kept whole and one
    character more is cut to the limit, counting characters and not bytes.
    Catches a description that grows past what Tailscale accepts and one cut in
    the middle of a character."""
    var at = String("h") * KEY_DESCRIPTION_MAX
    assert_equal(key_description(at), at)
    var over = String("h") * (KEY_DESCRIPTION_MAX + 1)
    assert_equal(key_description(over), at)
    var wide = String("é") * (KEY_DESCRIPTION_MAX + 3)
    assert_equal(key_description(wide), String("é") * KEY_DESCRIPTION_MAX)


def main() raises:
    test_the_key_request_is_ephemeral_single_use_tagged_and_authorised()
    test_the_contribution_names_the_key_by_slot_and_describe_is_the_same_steps()
    test_the_token_is_reused_until_a_minute_before_it_expires()
    test_a_refused_token_is_fetched_again_on_the_next_launch()
    test_a_key_lifetime_is_one_second_to_the_maximum()
    test_check_fetches_a_token_and_mints_no_key()
    test_the_constants_of_the_mode()
    test_a_key_description_is_cut_at_the_limit()
    print("test_tailscale_mint: PASS")
