# js_callback

A job's completion callback, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.2 and steps J28 and J31): the port of
the Rust crate `js-callback` (`crates/js-callback`) with its tests. A callback is one bare POST with an empty body, signed
in the Standard Webhooks form with the key the job's submitter gave, to the URL it gave, once the job reaches its final
state. No configuration key or flag is added.

Step J28 is the submit-time part (`src/url.rs` and `src/address.rs`): whether a text is a callback URL, and which
addresses a callback may be sent to. Step J31 is the send (`src/sign.rs`, `src/resolve.rs`, `src/sender.rs`): the
signature, how a name becomes addresses, and one try.

| Module | What it holds |
|---|---|
| `js_callback.ip` | `IpAddr`: an IPv4 or IPv6 address, its parse from text (as Rust's `FromStr`), `is_loopback`, `to_canonical`, `display` (Rust's `Display` text; `write_to` writes IPv6 as eight groups) |
| `js_callback.url` | `check_url`, `CallbackUrl` (`as_str`, `host`, `port`, `literal`), `UrlError` (`code`), `MAX_URL_LEN` |
| `js_callback.address` | `AddressRule` (`admits`, `admit_loopback`, `add_cluster_address`, `default`) and `literal` |
| `js_callback.sign` | `sign`, `signature`, `mint_webhook_id`, `WEBHOOK_ID_BYTES` |
| `js_callback.resolve` | `Resolve`, `ResolveError`, `SystemResolver` |
| `js_callback.sender` | `Sender`, `TcpSource`, `KernelTcpSource` |

`SigningKey`, `CallbackAnswer` and `FailureClass` are defined in `js_types` and re-exported.

komira's `net.dns.IpAddr` holds IPv4 only, and the rule judges IPv6 ranges, so the package has its own `IpAddr`.

The resolver is komira's `getaddrinfo`, IPv4 only. Each lookup runs on a thread of its own, named `js-resolve`, and the
caller waits for its answer at most the limit it is passed: a lookup that has not answered by then is
`ResolveError.TimedOut()`, and its late answer is dropped. A lookup that never answers keeps its thread, as in Rust.

The sender judges every address of an answer before it dials any, dials the first IPv4 address on the URL's port
with the URL's host as the TLS name, follows no redirect and never reads the answer's body: 2xx is `Delivered`, 410
`Abandoned`, anything else `Failed`, and a refused address is `Failed(RefusedAddress)` with nothing dialled. An answer with
no IPv4 address is `Failed`. The request is the bare signed POST of the Rust sender: an empty body, `Host`, `Content-Length: 0` and the three
Standard Webhooks headers, and no `User-Agent` (the client's `default_user_agent` is `None`).

The examples below are built and run as tests with the package.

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

## A call is signed in the Standard Webhooks form

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_callback import SigningKey, WEBHOOK_ID_BYTES, mint_webhook_id, sign

var bytes = List[UInt8]()
for i in range(32):
    bytes.append(UInt8(i))
var key = SigningKey.new(bytes^)

var draw = Array[UInt8, WEBHOOK_ID_BYTES](fill=UInt8(0))
for i in range(WEBHOOK_ID_BYTES):
    draw[i] = UInt8(i)
var id = mint_webhook_id(draw)
assert_equal(id, "AAECAwQFBgcICQoLDA0ODw")
assert_equal(
    sign(key, id, UInt64(1_798_761_600)),
    "v1,LnmnFoYopwXHnsZ0Wh/Xiu8raPGSGuBjRcb43YsTs6M=",
)
```
