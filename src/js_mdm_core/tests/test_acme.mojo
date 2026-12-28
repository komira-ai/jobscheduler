# =============================================================================
# test_acme.mojo: the ACME settings the TLS verb reads.
#
# Ports the tests of crates/js-mdm-core/tests/acme.rs, in its order:
# the_example_parses_into_its_fields_and_lego_arguments,
# providers_are_named_and_know_their_variables,
# a_bad_acme_setting_is_refused_naming_its_key (23 bad rows and the 4 good ones) and
# a_missing_acme_key_or_an_unknown_key_is_refused. The file is `config.example`, which
# BUCK stages as `golden/config.example`.
#
# Tests with no Rust counterpart: a_wait_is_whole_seconds_and_resolvers_are_split_at_white_space.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import Acme, DnsProvider
from js_mdm_core.testing import acme, example, with_, without


def _refusal(text: String) raises -> String:
    """The message `Acme.parse` refuses `text` with; fails the test when it is accepted."""
    try:
        _ = Acme.parse(text)
    except e:
        return String(e)
    raise Error("accepted a bad setting")


def _has(list: List[String], word: String) -> Bool:
    for i in range(len(list)):
        if list[i] == word:
            return True
    return False


def test_the_example_parses_into_its_fields_and_lego_arguments() raises:
    var a = acme()
    assert_equal(a.email, "admin@example.com")
    assert_equal(String(a.server), "https://acme-v02.api.letsencrypt.org/directory")
    assert_true(a.provider == DnsProvider.Cloudflare)
    assert_equal(len(a.resolvers), 2)
    assert_equal(String(a.resolvers[0]), "192.0.2.53:53")
    assert_equal(String(a.resolvers[1]), "198.51.100.53:53")
    assert_equal(a.propagation_wait, UInt64(300))
    assert_equal(a.resolvers_arg(), "192.0.2.53:53,198.51.100.53:53")
    assert_equal(a.propagation_wait_arg(), "300s")


def test_providers_are_named_and_know_their_variables() raises:
    var names: List[String] = ["godaddy", "route53", "cloudflare"]
    var providers: List[DnsProvider] = [DnsProvider.GoDaddy, DnsProvider.Route53, DnsProvider.Cloudflare]
    var vars: List[String] = ["GODADDY_API_KEY", "AWS_HOSTED_ZONE_ID", "CLOUDFLARE_DNS_API_TOKEN"]
    for i in range(len(names)):
        assert_true(DnsProvider.named(names[i]).value() == providers[i])
        assert_equal(String(providers[i]), names[i])
        assert_true(_has(providers[i].vars(), vars[i]), names[i])
        var parsed = Acme.parse(with_("MDM_ACME_DNS_PROVIDER", names[i]))
        assert_true(parsed.provider == providers[i])
    assert_false(Bool(DnsProvider.named("Godaddy")))
    assert_equal(len(DnsProvider.GoDaddy.vars()), 2)
    assert_equal(len(DnsProvider.Route53.vars()), 4)


def test_a_bad_acme_setting_is_refused_naming_its_key() raises:
    var keys: List[String] = [
        "MDM_ACME_EMAIL",
        "MDM_ACME_EMAIL",
        "MDM_ACME_EMAIL",
        "MDM_ACME_EMAIL",
        "MDM_ACME_EMAIL",
        "MDM_ACME_EMAIL",
        "MDM_ACME_EMAIL",
        "MDM_ACME_SERVER",
        "MDM_ACME_SERVER",
        "MDM_ACME_SERVER",
        "MDM_ACME_DNS_PROVIDER",
        "MDM_ACME_RESOLVERS",
        "MDM_ACME_RESOLVERS",
        "MDM_ACME_RESOLVERS",
        "MDM_ACME_RESOLVERS",
        "MDM_ACME_RESOLVERS",
        "MDM_ACME_RESOLVERS",
        "MDM_ACME_PROPAGATION_WAIT",
        "MDM_ACME_PROPAGATION_WAIT",
        "MDM_ACME_PROPAGATION_WAIT",
        "MDM_ACME_PROPAGATION_WAIT",
        "MDM_ACME_PROPAGATION_WAIT",
        "MDM_ACME_PROPAGATION_WAIT",
    ]
    var values: List[String] = [
        "admin",
        "-x@example.com",
        "@example.com",
        "a@b@example.com",
        "a@localhost",
        "a b@example.com",
        "a%n@example.com",
        "http://acme.example.com/dir",
        "https://acme.example.com/dir?x=1",
        "https://user@acme.example.com/dir",
        "Godaddy",
        "resolver.example.com",
        "192.0.2.53:53 192.0.2.54",
        "192.0.2.53:0",
        "[fe80::1%2]:53",
        "192.0.2.53:53 [fe80::1%2]:53",
        '"  "',
        "300",
        "s",
        "0s",
        "+5s",
        "1x0s",
        "99999999999999999999s",
    ]
    assert_equal(len(keys), 23)
    assert_equal(len(values), 23)
    for i in range(len(keys)):
        var got = _refusal(with_(keys[i], values[i]))
        assert_true(got.startswith(keys[i] + "="), keys[i] + "=" + values[i] + ": " + got)
    var ok_keys: List[String] = ["MDM_ACME_EMAIL", "MDM_ACME_SERVER", "MDM_ACME_RESOLVERS", "MDM_ACME_PROPAGATION_WAIT"]
    var ok_values: List[String] = [
        "first.last+tag@mail.example.com",
        "https://acme.example.com:14000/dir",
        "[2001:db8::53]:53",
        "1s",
    ]
    for i in range(len(ok_keys)):
        _ = Acme.parse(with_(ok_keys[i], ok_values[i]))


def test_a_missing_acme_key_or_an_unknown_key_is_refused() raises:
    var keys: List[String] = [
        "MDM_ACME_EMAIL",
        "MDM_ACME_SERVER",
        "MDM_ACME_DNS_PROVIDER",
        "MDM_ACME_RESOLVERS",
        "MDM_ACME_PROPAGATION_WAIT",
    ]
    for i in range(len(keys)):
        assert_equal(_refusal(without(keys[i])), keys[i] + " is not set (settings file)")
    var unknown = example() + "MDM_ACME_EMAILS=x\n"
    var is_settings = False
    try:
        _ = Acme.parse(unknown)
    except e:
        is_settings = e.is_settings()
    assert_true(is_settings)


def test_a_wait_is_whole_seconds_and_resolvers_are_split_at_white_space() raises:
    var a = Acme.parse(with_("MDM_ACME_PROPAGATION_WAIT", "1s"))
    assert_equal(a.propagation_wait, UInt64(1))
    assert_equal(a.propagation_wait_arg(), "1s")
    var long = Acme.parse(with_("MDM_ACME_PROPAGATION_WAIT", "86400s"))
    assert_equal(long.propagation_wait_arg(), "86400s")
    var many = Acme.parse(with_("MDM_ACME_RESOLVERS", '"192.0.2.53:53\u00a0[2001:db8::53]:53   198.51.100.53:5353"'))
    assert_equal(many.resolvers_arg(), "192.0.2.53:53,[2001:db8::53]:53,198.51.100.53:5353")
    assert_equal(len(many.resolvers), 3)


def main() raises:
    test_the_example_parses_into_its_fields_and_lego_arguments()
    test_providers_are_named_and_know_their_variables()
    test_a_bad_acme_setting_is_refused_naming_its_key()
    test_a_missing_acme_key_or_an_unknown_key_is_refused()
    test_a_wait_is_whole_seconds_and_resolvers_are_split_at_white_space()
    print("test_acme: PASS")
