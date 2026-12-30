"""How a launched machine reaches the service (step J31 of
`docs/design/mojo-jobscheduler.md`; the port of crates/js-lease-server/src/network).

A `NetworkMode` contributes boot steps and a per-launch secret to a launch's plan
(`prepare` and `describe`), checks that it can issue what a launch needs (`check`)
and cleans up after a released host (`forget`). The package holds the contract
with its `LaunchCtx`, `Contribution`, `SlotSecret` and its errors (`NetworkError`,
`ApiFailure`); `DefaultMode`, which adds nothing; `OAuthClient`, the Tailscale
OAuth client read from an owner-only file; `TailscaleApi`, the access token kept by
an injected clock, an auth key per launch and the delete of a device; and
`TailscaleMode`, the boot steps that join a host to a tailnet, with its
`TailscaleSettings`.

Time is `UInt64` nanoseconds. The package reads no environment and no clock of its
own: `TailscaleApi` is given a komira `Clock`. The public API takes and returns
owned values only, no pointers. `js_network/_testing.mojo` and `js_network/_kit.mojo`
are the tests' kit; nothing here imports them.
"""

from .default import DefaultMode
from .mode import ApiFailure, Contribution, LaunchCtx, NetworkError, NetworkMode, SlotSecret
from .oauth import OAUTH_FILE_LIMIT, OAuthClient
from .tailscale import (
    AUTH_KEY_PATH,
    AUTH_KEY_SLOT,
    KEY_DESCRIPTION_MAX,
    MAX_KEY_VALID_FOR_NS,
    SOCKET_PATH,
    SOCKET_WAIT_ATTEMPTS,
    TailscaleMode,
    TailscaleSettings,
)
from .tailscale_api import (
    ANSWER_LIMIT,
    API_BASE,
    API_TIMEOUT_NS,
    FORGET_ATTEMPTS,
    TOKEN_REFRESH_MARGIN_NS,
    TailscaleApi,
)
