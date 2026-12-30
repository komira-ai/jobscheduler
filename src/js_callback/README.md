# js_callback

The submit-time part of the completion callback of a job, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.2 and step
J28). It ports `src/url.rs` and `src/address.rs` of the Rust crate `js-callback` (`crates/js-callback`) with their tests:
whether a text is a callback URL, and which addresses a callback may be sent to. The sender, the signing and the
resolver of the Rust crate are not ported here (step J31). No configuration key or flag is added.

| Module | What it holds |
|---|---|
| `js_callback.ip` | `IpAddr`: an IPv4 or IPv6 address, its parse from text (as Rust's `FromStr`), `is_loopback`, `to_canonical` |
| `js_callback.url` | `check_url`, `CallbackUrl` (`as_str`, `host`, `port`, `literal`), `UrlError` (`code`), `MAX_URL_LEN` |
| `js_callback.address` | `AddressRule` (`admits`, `admit_loopback`, `add_cluster_address`, `default`) and `literal` |

komira's `net.dns.IpAddr` holds IPv4 only, and the rule judges IPv6 ranges, so the package has its own `IpAddr`.

## The form of a URL

A callback URL is at most 2048 bytes of printable ASCII with no space, the scheme `https` in any case, a host, an
optional port of 1 to 65535 (443 when none), no userinfo and no fragment. The checks run in that order and the first
fault is named; a refusal never repeats the URL, and a `CallbackUrl` writes its host alone.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_callback import UrlError, check_url

var url = check_url("HTTPS://Hooks.Example:8443/js-done/ref-7?token=t")
assert_equal(url.host(), "Hooks.Example")
assert_equal(url.port(), 8443)
assert_equal(String(url), 'CallbackUrl { host: "Hooks.Example", .. }')
assert_equal(check_url("https://hooks.example/x").port(), 443)

var fault = UrlError.userinfo()
try:
    _ = check_url("https://user:pw@hooks.example/")
except e:
    fault = e
assert_equal(fault.code(), "userinfo")
assert_equal(String(fault), "a callback URL has no userinfo")
```

A host that is a number is an address: `literal` reads it as the C library does, so `2130706433` and `0x7f.1` are
`127.0.0.1`.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_callback import AddressRule, IpAddr, check_url

var url = check_url("https://0x7f.1:8443/x")
assert_equal(url.literal().value(), IpAddr.v4(127, 0, 0, 1))
assert_false(AddressRule.default().admits(url.literal().value()))
assert_false(Bool(check_url("https://hooks.example/").literal()))
```

## The address rule

Global unicast and the private ranges are admitted; loopback, link-local, carrier-grade NAT, the documentation and
special-purpose ranges, the providers' metadata addresses and the cluster's own addresses are denied. An IPv6 address
that embeds an IPv4 one (IPv4-mapped, NAT64, 6to4, Teredo) is judged by the IPv4 address. A copy of a rule shares the
cluster's addresses, so one learned later is denied everywhere.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_callback import AddressRule, IpAddr

var rule = AddressRule.default()
var held = rule.copy()
assert_true(rule.admits(IpAddr.v4(8, 8, 8, 8)))
assert_false(rule.admits(IpAddr.v4(169, 254, 169, 254)))
rule.add_cluster_address(IpAddr.v4(10, 1, 2, 3))
assert_false(held.admits(IpAddr.v4(10, 1, 2, 3)))
assert_true(held.admits(IpAddr.v4(10, 1, 2, 4)))
```
