# =============================================================================
# test_policy.mojo: where this client may go: which registries and namespaces a
# pin may name, which hosts may issue tokens, which addresses a connection may
# reach, which entries are pulled over plain http, and whose credentials a
# repository sends.
#
# The ported tests of crates/js-oci/src/policy.rs
# (`a_private_entry_never_exempts_loopback_link_local_or_metadata`,
# `a_pin_must_name_a_listed_host_and_namespace`,
# `allow_entries_need_a_host_and_a_namespace`,
# `a_private_address_is_reachable_only_for_a_host_listed_as_private`,
# `a_loopback_entry_exempts_loopback_for_its_host_only`,
# `a_realm_host_is_a_token_endpoint_and_not_a_registry`,
# `a_realm_must_be_the_registry_or_a_listed_host`,
# `plain_http_is_honoured_only_for_the_loopback_literals`,
# `plain_http_follows_the_most_specific_entry_that_admits_the_pin`,
# `plain_http_follows_the_entry_that_admits_the_pin`) and of
# crates/js-oci/tests/credentials.rs (`credentials_follow_the_most_specific_entry`
# and `sibling_repositories_send_only_their_own_credentials`, which Rust runs
# through pulls; here the policy is asked for the credentials of each location,
# and the requests that carry them are in test_token_flow.mojo).
#
# The address classes are in test_address_class.mojo. NOT ported (pull side,
# step J18): the serde form of an `Allow` (crates/js-oci/src/policy/form.rs).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_oci import (
    Allow,
    Authority,
    Credentials,
    IpAddress,
    Location,
    OciError,
    OciErrorKind,
    Policy,
)


def _entry(text: String) raises -> Allow:
    return Allow.parse(text)


def _location(name: String) raises OciError -> Location:
    return Location.parse(name)


def _host(text: String) raises OciError -> Authority:
    var parsed = Authority.parse(text)
    if not parsed:
        raise OciError(OciErrorKind.REFERENCE, "not an authority: " + text)
    return parsed.value().copy()


def _ip(text: String) raises OciError -> IpAddress:
    var parsed = IpAddress.parse(text)
    if not parsed:
        raise OciError(OciErrorKind.REFERENCE, "not an address: " + text)
    return parsed.value().copy()


def _address_refusal(policy: Policy, host: String, addr: String) raises -> OciError:
    """What `policy.address_ok(host, addr)` raises; `NONE` when it allows it."""
    try:
        policy.address_ok(_host(host), _ip(addr))
    except e:
        return e^
    return OciError(OciErrorKind.NONE, String(""))


def _admit_refusal(policy: Policy, name: String) raises -> OciError:
    try:
        policy.admit(_location(name))
    except e:
        return e^
    return OciError(OciErrorKind.NONE, String(""))


def _one(var entry: Allow) -> List[Allow]:
    var out = List[Allow]()
    out.append(entry^)
    return out^


def test_a_private_entry_never_exempts_loopback_link_local_or_metadata() raises:
    var policy = Policy(_one(_entry("farm.example:5000/team").private()))
    var refused = List[String]()
    refused.append("127.0.0.1")
    refused.append("::1")
    refused.append("::ffff:127.0.0.1")
    refused.append("169.254.1.1")
    refused.append("169.254.169.254")
    refused.append("fe80::1")
    refused.append("fd00:ec2::254")
    refused.append("168.63.129.16")
    refused.append("100.100.100.200")
    refused.append("::ffff:100.100.100.200")
    refused.append("::ffff:169.254.169.254")
    refused.append("0.0.0.0")
    refused.append("::")
    refused.append("224.0.0.1")
    refused.append("ff02::1")
    for addr in refused:
        assert_equal(_address_refusal(policy, "farm.example:5000", addr).kind, OciErrorKind.ADDRESS, addr)
    var exempt = List[String]()
    exempt.append("10.1.2.3")
    exempt.append("172.16.0.1")
    exempt.append("192.168.1.1")
    exempt.append("100.64.0.1")
    exempt.append("fd12::1")
    for addr in exempt:
        assert_equal(_address_refusal(policy, "farm.example:5000", addr).kind, OciErrorKind.NONE, addr)


def test_an_address_error_names_the_host_the_address_and_its_class() raises:
    var policy = Policy(_one(_entry("farm.example:5000/team")))
    var refused = _address_refusal(policy, "farm.example:5000", "10.1.2.3")
    assert_equal(refused.kind, OciErrorKind.ADDRESS)
    assert_equal(String(refused), "farm.example resolves to 10.1.2.3, a private address")
    var hostile = Policy(_one(_entry("a.example/x")))
    assert_equal(
        String(_address_refusal(hostile, "a.example", "127.0.0.1")),
        "a.example resolves to 127.0.0.1, a loopback address",
    )
    assert_equal(_address_refusal(hostile, "a.example", "8.8.8.8").kind, OciErrorKind.NONE)


def test_a_pin_must_name_a_listed_host_and_namespace() raises:
    var entries = List[Allow]()
    entries.append(_entry("ghcr.io/komira-ai/"))
    entries.append(_entry("Registry.Example:5000/team/sub"))
    var policy = Policy(entries^)
    var ok = List[String]()
    ok.append("ghcr.io/komira-ai/bundle")
    ok.append("ghcr.io/komira-ai/a/b/c")
    ok.append("ghcr.io/komira-ai")
    ok.append("GHCR.io/komira-ai/bundle")
    ok.append("registry.example:5000/team/sub")
    ok.append("registry.example:5000/team/sub/x")
    for name in ok:
        assert_equal(_admit_refusal(policy, name).kind, OciErrorKind.NONE, name)
    var bad = List[String]()
    bad.append("ghcr.io/komira-ai-evil/bundle")
    bad.append("ghcr.io/other/bundle")
    bad.append("ghcr.io/komira/ai/bundle")
    bad.append("ghcr.io:8443/komira-ai/bundle")
    bad.append("registry.example/team/sub/x")
    bad.append("registry.example:5000/team/other")
    bad.append("registry.example:5000/team")
    bad.append("elsewhere.io/komira-ai/bundle")
    for name in bad:
        assert_equal(_admit_refusal(policy, name).kind, OciErrorKind.NOT_ALLOWED, name)
    assert_equal(
        String(_admit_refusal(policy, "ghcr.io/other/bundle")),
        "ghcr.io:443/other/bundle is not on the registry allow-list",
    )
    var none = Policy(List[Allow]())
    assert_equal(_admit_refusal(none, "ghcr.io/komira-ai/b").kind, OciErrorKind.NOT_ALLOWED)


def test_allow_entries_need_a_host_and_a_namespace() raises:
    var bad = List[String]()
    bad.append("ghcr.io")
    bad.append("ghcr.io/")
    bad.append("/komira-ai")
    bad.append("ghcr.io//x")
    bad.append("ghcr.io/Komira")
    bad.append("ghcr.io/a/../b")
    bad.append("bad host/x")
    bad.append("")
    for text in bad:
        var kind = OciErrorKind.NONE
        try:
            _ = Allow.parse(text)
        except e:
            kind = e.kind
            assert_equal(String(e), '"' + text + '" is not a well formed registry reference')
        assert_equal(kind, OciErrorKind.REFERENCE, "'" + text + "' was taken")


def test_an_entry_admits_whole_path_components() raises:
    var entry = _entry("ghcr.io/team")
    assert_true(entry.admits(_location("ghcr.io/team")))
    assert_true(entry.admits(_location("ghcr.io/team/bundle")))
    assert_false(entry.admits(_location("ghcr.io/team2")))
    assert_false(entry.admits(_location("ghcr.io/team2/bundle")))
    assert_false(entry.admits(_location("ghcr.io:8443/team/bundle")))
    assert_false(entry.admits(_location("quay.io/team/bundle")))


def test_a_private_address_is_reachable_only_for_a_host_listed_as_private() raises:
    var entries = List[Allow]()
    entries.append(_entry("farm.example:5000/team").private())
    entries.append(_entry("ghcr.io/komira-ai"))
    var policy = Policy(entries^)
    assert_equal(_address_refusal(policy, "farm.example:5000", "10.1.2.3").kind, OciErrorKind.NONE)
    assert_equal(_address_refusal(policy, "farm.example:5000", "8.8.8.8").kind, OciErrorKind.NONE)
    assert_equal(_address_refusal(policy, "ghcr.io", "8.8.8.8").kind, OciErrorKind.NONE)
    var refused = List[String]()
    refused.append("farm.example:5001")
    refused.append("ghcr.io")
    refused.append("other.example:5000")
    for host in refused:
        assert_equal(_address_refusal(policy, host, "10.1.2.3").kind, OciErrorKind.ADDRESS, host)


def test_a_loopback_entry_exempts_loopback_for_its_host_only() raises:
    var entries = List[Allow]()
    entries.append(_entry("local.example:5000/team").loopback())
    entries.append(_entry("farm.example/team").private())
    var policy = Policy(entries^)
    var ok = List[String]()
    ok.append("127.0.0.1")
    ok.append("127.9.9.9")
    ok.append("::1")
    ok.append("::ffff:127.0.0.1")
    for addr in ok:
        assert_equal(_address_refusal(policy, "local.example:5000", addr).kind, OciErrorKind.NONE, addr)
    var refused = List[String]()
    refused.append("10.1.2.3")
    refused.append("169.254.169.254")
    refused.append("169.254.1.1")
    refused.append("168.63.129.16")
    refused.append("fd00:ec2::254")
    refused.append("0.0.0.0")
    refused.append("224.0.0.1")
    for addr in refused:
        assert_equal(_address_refusal(policy, "local.example:5000", addr).kind, OciErrorKind.ADDRESS, addr)
    var elsewhere = List[Tuple[String, String]]()
    elsewhere.append(("local.example:5001", "127.0.0.1"))
    elsewhere.append(("other.example", "127.0.0.1"))
    elsewhere.append(("farm.example", "127.0.0.1"))
    elsewhere.append(("farm.example", "::1"))
    for pair in elsewhere:
        assert_equal(_address_refusal(policy, pair[0], pair[1]).kind, OciErrorKind.ADDRESS, pair[0] + " " + pair[1])


def test_a_realm_host_is_a_token_endpoint_and_not_a_registry() raises:
    var policy = Policy(_one(_entry("docker.io/library"))).allow_realm("auth.docker.io")
    var endpoint = _host("registry-1.docker.io")
    assert_true(policy.realm_ok(_host("auth.docker.io"), endpoint))
    assert_false(policy.realm_ok(_host("auth.docker.io:8443"), endpoint))
    assert_false(policy.realm_ok(_host("evil.example"), endpoint))
    assert_equal(_admit_refusal(policy, "auth.docker.io/library/x").kind, OciErrorKind.NOT_ALLOWED)
    var kind = OciErrorKind.NONE
    try:
        _ = Policy(List[Allow]()).allow_realm("bad host")
    except e:
        kind = e.kind
    assert_equal(kind, OciErrorKind.REFERENCE)


def test_a_realm_must_be_the_registry_or_a_listed_host() raises:
    var entries = List[Allow]()
    entries.append(_entry("a.example/x"))
    entries.append(_entry("b.example/y"))
    var policy = Policy(entries^)
    var endpoint = _host("a.example")
    assert_true(policy.realm_ok(_host("a.example"), endpoint))
    assert_true(policy.realm_ok(_host("b.example"), endpoint))
    assert_true(policy.realm_ok(_host("hub-api.example"), _host("hub-api.example")))
    assert_false(policy.realm_ok(_host("c.example"), endpoint))
    assert_false(policy.realm_ok(_host("b.example:8443"), endpoint))


def _plain_policy(entry: String, flagged: Bool) raises -> Policy:
    var allow = _entry(entry)
    if flagged:
        return Policy(_one(allow^.plain_http_loopback()))
    return Policy(_one(allow^))


def test_plain_http_is_honoured_only_for_the_loopback_literals() raises:
    var plain = List[String]()
    plain.append("127.0.0.1:5000/team")
    plain.append("[::1]:5000/team")
    plain.append("127.0.0.1:443/team")
    for entry in plain:
        var pin = _location(entry.replace("/team", "/team/x"))
        assert_true(_plain_policy(entry, True).plain_http(pin), entry)
        assert_false(_plain_policy(entry, False).plain_http(pin), entry)
    var https = List[String]()
    https.append("127.0.0.1/team")
    https.append("[::1]/team")
    https.append("localhost:5000/team")
    https.append("registry.test:5000/team")
    https.append("127.0.0.2:5000/team")
    https.append("127.1.2.3:5000/team")
    https.append("[::ffff:127.0.0.1]:5000/team")
    https.append("[::2]:5000/team")
    https.append("10.0.0.1:5000/team")
    https.append("8.8.8.8:5000/team")
    https.append("ghcr.io/team")
    for entry in https:
        var pin = _location(entry.replace("/team", "/team/x"))
        assert_false(_plain_policy(entry, True).plain_http(pin), entry)


def _flagged(prefix: String) raises -> Allow:
    return _entry("127.0.0.1:5000/" + prefix).plain_http_loopback()


def _open(prefix: String) raises -> Allow:
    return _entry("127.0.0.1:5000/" + prefix)


def _pin(path: String) raises -> Location:
    return _location("127.0.0.1:5000/" + path)


def test_plain_http_follows_the_most_specific_entry_that_admits_the_pin() raises:
    # Whatever the order of the two entries, the longer prefix says how it is pulled.
    var forward = List[Allow]()
    forward.append(_flagged("team"))
    forward.append(_open("team/sub"))
    var forward_policy = Policy(forward^)
    assert_true(forward_policy.plain_http(_pin("team/x")))
    assert_false(forward_policy.plain_http(_pin("team/sub/x")))
    var backward = List[Allow]()
    backward.append(_open("team/sub"))
    backward.append(_flagged("team"))
    var backward_policy = Policy(backward^)
    assert_true(backward_policy.plain_http(_pin("team/x")))
    assert_false(backward_policy.plain_http(_pin("team/sub/x")))
    var swapped = List[Allow]()
    swapped.append(_open("team"))
    swapped.append(_flagged("team/sub"))
    var policy = Policy(swapped^)
    assert_false(policy.plain_http(_pin("team/x")))
    assert_true(policy.plain_http(_pin("team/sub/x")))
    var tied = List[Allow]()
    tied.append(_flagged("team"))
    tied.append(_open("team"))
    var tie = Policy(tied^)
    assert_false(tie.plain_http(_pin("team/x")))


def test_plain_http_follows_the_entry_that_admits_the_pin() raises:
    var entries = List[Allow]()
    entries.append(_entry("127.0.0.1:5000/plain").plain_http_loopback())
    entries.append(_entry("127.0.0.1:5000/secure"))
    var policy = Policy(entries^)
    assert_true(policy.plain_http(_location("127.0.0.1:5000/plain/x")))
    assert_false(policy.plain_http(_location("127.0.0.1:5000/secure/x")))
    assert_false(policy.plain_http(_location("127.0.0.1:5001/plain/x")))


comptime _USER = "puller"
comptime _PASSWORD = "s3cret-pass-1"
comptime _BASIC = "Basic cHVsbGVyOnMzY3JldC1wYXNzLTE="


def _credentials_header(policy: Policy, name: String) raises -> String:
    """The `Authorization` the policy sends the token realm of `name`, or ``."""
    var found = policy.credentials(_location(name))
    if not found:
        return String("")
    return found.value().header()


def _ours(prefix: String) raises -> Allow:
    return _entry("registry.test:5000/" + prefix).with_credentials(Credentials(_USER, _PASSWORD))


def _without(prefix: String) raises -> Allow:
    return _entry("registry.test:5000/" + prefix)


def _other(prefix: String) raises -> Allow:
    return _entry("registry.test:5000/" + prefix).with_credentials(Credentials("other", "pw-2"))


def _two(var first: Allow, var second: Allow) -> Policy:
    var entries = List[Allow]()
    entries.append(first^)
    entries.append(second^)
    return Policy(entries^)


def test_credentials_follow_the_most_specific_entry() raises:
    var repo = "registry.test:5000/team/bundle"
    # The broad entry has them, the narrow one does not: the narrow one wins.
    assert_equal(_credentials_header(_two(_ours("team"), _without("team/bundle")), repo), "")
    assert_equal(_credentials_header(_two(_without("team"), _ours("team/bundle")), repo), _BASIC)
    # Entries of one prefix: all must carry the same credentials, or none are sent.
    assert_equal(_credentials_header(_two(_ours("team/bundle"), _ours("team/bundle")), repo), _BASIC)
    assert_equal(_credentials_header(_two(_ours("team/bundle"), _without("team/bundle")), repo), "")
    assert_equal(_credentials_header(_two(_without("team/bundle"), _ours("team/bundle")), repo), "")
    assert_equal(_credentials_header(_two(_ours("team/bundle"), _other("team/bundle")), repo), "")
    assert_equal(_credentials_header(_two(_other("team/bundle"), _ours("team/bundle")), repo), "")
    # An entry that does not admit the repository gives nothing.
    assert_equal(_credentials_header(_two(_ours("elsewhere"), _ours("other")), repo), "")


def test_sibling_repositories_send_only_their_own_credentials() raises:
    var entries = List[Allow]()
    entries.append(_without("team"))
    entries.append(_entry("registry.test:5000/team/a").with_credentials(Credentials("alpha", "pw-a")))
    entries.append(_entry("registry.test:5000/team/b").with_credentials(Credentials("beta", "pw-b")))
    var policy = Policy(entries^)
    assert_equal(_credentials_header(policy, "registry.test:5000/team/a/app"), "Basic YWxwaGE6cHctYQ==")
    assert_equal(_credentials_header(policy, "registry.test:5000/team/b/app"), "Basic YmV0YTpwdy1i")
    # `team/ab` is a neighbour of `team/a` by text, not by path component.
    assert_equal(_credentials_header(policy, "registry.test:5000/team/ab/app"), "")


def main() raises:
    test_a_private_entry_never_exempts_loopback_link_local_or_metadata()
    test_an_address_error_names_the_host_the_address_and_its_class()
    test_a_pin_must_name_a_listed_host_and_namespace()
    test_allow_entries_need_a_host_and_a_namespace()
    test_an_entry_admits_whole_path_components()
    test_a_private_address_is_reachable_only_for_a_host_listed_as_private()
    test_a_loopback_entry_exempts_loopback_for_its_host_only()
    test_a_realm_host_is_a_token_endpoint_and_not_a_registry()
    test_a_realm_must_be_the_registry_or_a_listed_host()
    test_plain_http_is_honoured_only_for_the_loopback_literals()
    test_plain_http_follows_the_most_specific_entry_that_admits_the_pin()
    test_plain_http_follows_the_entry_that_admits_the_pin()
    test_credentials_follow_the_most_specific_entry()
    test_sibling_repositories_send_only_their_own_credentials()
    print("test_policy: PASS")
