"""`js_callback`: a job's completion callback, in Mojo (docs/design/mojo-jobscheduler.md, section 2.2 and steps J28 and
J31; the port of the Rust crate `js-callback`, crates/js-callback).

Step J28, the submit-time part: the form of a callback URL (`check_url`, `CallbackUrl`, `UrlError`, `MAX_URL_LEN`) and the
rule of the addresses a callback may go to (`AddressRule`, `literal`, over the `IpAddr` of this package, which holds IPv4
and IPv6 addresses as komira's `net` cannot: it resolves IPv4 only).

Step J31, the send: the Standard Webhooks signature and the `webhook-id` (`sign`, `signature`, `mint_webhook_id`,
`WEBHOOK_ID_BYTES`); the `Resolve` that names a host's addresses, with `ResolveError` and `SystemResolver` (the server's
resolver); and one try, the `Sender` (no proxy, no redirect, no body read, a time limit on the request, a connection only
to an address the `AddressRule` admitted) on komira's `http_client`, with the `TcpSource` it dials through
(`KernelTcpSource`). The key and the answer words are defined in `js_types`, which the store shares, and re-exported here.

The modules: `ip` (`IpAddr`), `url`, `address` (`AddressRule`, `literal`), `sign`, `resolve` and `sender`. The public API
takes and returns owned values only; no pointers. It reads no environment, and no clock but the monotonic one
`SystemResolver` bounds a lookup by.
"""

from js_types import (
    CallbackAnswer,
    FailureClass,
    MAX_SIGNING_KEY_LEN,
    MIN_SIGNING_KEY_LEN,
    SigningKey,
    SigningKeyError,
)

from .address import AddressRule, literal
from .ip import IpAddr
from .resolve import Resolve, ResolveError, SystemResolver
from .sender import KernelTcpSource, Sender, TcpSource
from .sign import WEBHOOK_ID_BYTES, mint_webhook_id, sign, signature
from .url import CallbackUrl, MAX_URL_LEN, UrlError, check_url
