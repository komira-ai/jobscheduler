"""`js_callback`: the submit-time part of the completion callback of a job, in Mojo (docs/design/mojo-jobscheduler.md,
section 2.2 and step J28).

The port of `src/url.rs` and `src/address.rs` of the Rust crate `js-callback` (crates/js-callback): the form of a
callback URL (`check_url`, `CallbackUrl`, `UrlError`) and the rule of the addresses a callback may go to
(`AddressRule`, over the `IpAddr` of this package, which holds IPv4 and IPv6 addresses as komira's `net` cannot: it
resolves IPv4 only). The sender, the signing and the resolver of the Rust crate come with step J31.

The modules: `ip` (`IpAddr`), `url` (`UrlError`, `CallbackUrl`, `check_url`, `MAX_URL_LEN`) and `address`
(`AddressRule`, `literal`). The root re-exports the names the job service uses.
"""

from .address import AddressRule, literal
from .ip import IpAddr
from .url import CallbackUrl, MAX_URL_LEN, UrlError, check_url
