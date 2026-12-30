# js_callback

A job's completion callback, in Mojo (`docs/design/mojo-jobscheduler.md`, step J31): the port of the Rust crate
`js-callback`. One bare POST with an empty body, signed in the Standard Webhooks form with the key the job's submitter
gave, to the URL it gave, once the job reaches its final state.

- `check_url`, `CallbackUrl`, `UrlError` and `MAX_URL_LEN`: the form check of a callback URL at submit (https, a host,
  an optional port, no userinfo, no fragment, at most 2048 bytes). A refusal and the text form of a `CallbackUrl` never
  repeat the URL's path or query.
- `sign`, `signature`, `mint_webhook_id` and `WEBHOOK_ID_BYTES`: the `webhook-signature` value (`v1,` and the base64 of
  HMAC-SHA256 of `id.timestamp.`) and the `webhook-id`.
- `Address` and `parse_host_literal`: an IPv4 or IPv6 address (komira's `net` holds IPv4 only) and the reading of a
  host as an address literal as `inet_aton` reads it (`2130706433` and `0x7f.1` are `127.0.0.1`).
- `AddressRule`: the addresses a callback may be sent to. A copy shares the cluster's own addresses, so one learned
  later is denied by every copy.
- `Resolve`, `ResolveError` and `SystemResolver`: how a name becomes addresses. The system resolver is komira's
  `getaddrinfo`, IPv4 only, and bounded by the system resolver's own time limits, not by the limit it is passed.
- `Sender`, `TcpSource` and `KernelTcpSource`: one try. It judges every address of the answer before it dials any, dials
  the first IPv4 address on the URL's port with the URL's host as the TLS name, follows no redirect and never reads the
  answer's body: 2xx is `Delivered`, 410 `Abandoned`, anything else `Failed`, and a refused address is
  `Failed(RefusedAddress)` with nothing dialled. An answer with no IPv4 address is `Failed`.
- `SigningKey`, `CallbackAnswer` and `FailureClass`, re-exported from `js_types`.

komira's client sends `User-Agent: komira-http/1.0` with every request and cannot send none; it carries nothing of the
job.

The examples below are built and run as tests with the package.

## A callback URL is checked, and never repeated

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_callback import UrlError, check_url

var url = check_url("https://hooks.example:8443/js-done/ref-7?x=1")
assert_equal(url.host(), "hooks.example")
assert_equal(Int(url.port()), 8443)
assert_equal(String(url), 'CallbackUrl { host: "hooks.example", .. }')

var refused = False
try:
    _ = check_url("http://hooks.example/")
except e:
    refused = e == UrlError.NotHttps
    assert_equal(String(e), "a callback URL is https")
assert_true(refused)
```

## A numeric host is the address it names, and the rule refuses inward ones

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_callback import Address, AddressRule, check_url

var url = check_url("https://0x7f.1/x")
var named = url.literal()
assert_true(Bool(named))
assert_equal(String(named.value()), "127.0.0.1")

var rule = AddressRule(List[Address]())
assert_false(rule.admits(named.value()))
assert_false(rule.admits(Address.v4(169, 254, 169, 254)))
assert_true(rule.admits(Address.v4(8, 8, 8, 8)))

# An address the server learns later is denied by every copy of the rule.
var held = rule.copy()
rule.add_cluster_address(Address.v4(8, 8, 8, 8))
assert_false(held.admits(Address.v4(8, 8, 8, 8)))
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
