"""The per-host upload credential of live logs, in Mojo (step J31 of `docs/design/mojo-jobscheduler.md`): the port of the
Rust crate `js-logmint`, with the mint-side pieces of `js-logstore` it needs.

One temporary credential per host (agent), minted by the object store's STS `AssumeRole` call with an inline session
policy, or, for a store with no STS, derived as a prefix grant. What a credential can do, of either kind: put and delete
any object under its host's prefix, for any job of that host, until it expires. What it cannot do: read or list any
object, or touch any object outside the host's prefix, another host's jobs included.

The modules: `names` (`Bucket`, `LogPrefix`, `RoleArn`, `host_segment`, `host_prefix`), `policy` (the session policy
text), `credential` (`Credential`, `MintRequest`, the `Minter` trait), `error` (the typed refusals), `endpoint`
(`StsEndpoint`), `sts` (`StsMinter`, `StsTransport`, `StsRequest`, `StsAnswer`), `http_transport` (`HttpStsTransport`,
the transport on komira's `http_client`), `grant` and `presigned` (`PrefixGrant`, `PresignedPrefixMinter`), and `fake`
(`FakeMinter`, `ScriptedTransport`: test support, imported as `js_logmint.fake`). Time is an input: a minter owns a komira
`clock.Clock` that reads nanoseconds since the Unix epoch, and tests inject `clock.ManualClock`.

The package never retries (the caller owns retry and backoff), reads no environment variable and no file, and starts no
thread. The public API takes and returns owned values only; no pointers.
"""

from .credential import Credential, MintRequest, Minter
from .endpoint import MAX_ENDPOINT_LEN, StsEndpoint
from .error import (
    EndpointError,
    GrantError,
    LayoutError,
    MintError,
    NameError,
    Refusal,
    TransportError,
    Unavailable,
)
from .grant import (
    GRANT_KEY_ID_PREFIX,
    GRANT_TOKEN_VERSION,
    MAX_SIGNING_KEY_ID_LEN,
    PrefixGrant,
    grant_key_id,
)
from .http_transport import HttpStsTransport, MAX_RESPONSE_BYTES
from .names import (
    Bucket,
    HOST_SEGMENT_DIGITS,
    HOST_SEGMENT_PREFIX,
    LogPrefix,
    MAX_ROLE_ARN_LEN,
    RoleArn,
    host_prefix,
    host_segment,
)
from .policy import POLICY_VERSION, policy, policy_document
from .presigned import PresignedPrefixMinter
from .sts import (
    EXPIRY_MARGIN_SECS,
    STS_API_VERSION,
    StsAnswer,
    StsMinter,
    StsRequest,
    StsTransport,
)
