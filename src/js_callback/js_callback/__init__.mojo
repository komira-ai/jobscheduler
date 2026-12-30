"""A job's completion callback, as the server sends it (step J31 of
`docs/design/mojo-jobscheduler.md`; the port of the Rust crate `js-callback`): one bare POST with an empty body, signed
in the Standard Webhooks form with the key the job's submitter gave, to the URL it gave, once the job reaches its final
state.

The package holds the form check of a callback URL (`check_url`, `CallbackUrl`, `UrlError`, `MAX_URL_LEN`); the signature
and the `webhook-id` (`sign`, `signature`, `mint_webhook_id`, `WEBHOOK_ID_BYTES`); where a call may go (`Address`, which
covers IPv4 and IPv6 as komira's `net` does not, `parse_host_literal`, and the `AddressRule`, which judges every address a
try would connect to, with the `Resolve` that names a host's addresses, `SystemResolver` in the server); and one try, the
`Sender` (no proxy, no redirect, no body read, a time limit on the request) on komira's `http_client`, with the `TcpSource` it dials
through (`KernelTcpSource`). The key and the answer words are defined in `js_types`, which the store shares, and
re-exported here. The public API takes and returns owned values only; no pointers. It reads no clock and no
environment.
"""

from js_types import (
    CallbackAnswer,
    FailureClass,
    MAX_SIGNING_KEY_LEN,
    MIN_SIGNING_KEY_LEN,
    SigningKey,
    SigningKeyError,
)

from .address import Address, parse_host_literal
from .resolve import Resolve, ResolveError, SystemResolver
from .rule import AddressRule
from .sender import KernelTcpSource, Sender, TcpSource
from .sign import WEBHOOK_ID_BYTES, mint_webhook_id, sign, signature
from .url import CallbackUrl, MAX_URL_LEN, UrlError, check_url
