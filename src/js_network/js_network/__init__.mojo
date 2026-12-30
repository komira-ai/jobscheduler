"""`js_network`: the network modes of the scaler shell (docs/design/mojo-jobscheduler.md, step J30): how a machine the
service launches reaches the service.

The port of `src/network` of the Rust crate `js-lease-server`. A `NetworkMode` adds boot steps and a per-launch secret
to a launch (`prepare`, `describe`) and has two lifecycle hooks (`check`, `forget`). A provider never sees a mode.

- `DefaultMode` adds nothing: the host uses the network it already has.
- `OAuthClient` is the OAuth client file of a tailnet.
- `parse_base`, `is_loopback`, `path_segment`, `cut` and `has_http_host` are the rules for the texts of a request.
- `Exchange` is the one-request transport; `classify` says what failure a status is.
- `TailscaleApi` is the client of one tailnet (the access token, an auth key per launch, the delete of a device) and
  `TailscaleMode` is the mode that joins a host to it.
- `AnyMode` is the one type that stands for the mode a pool file chooses at run time.
"""

from .any_mode import AnyMode
from .address import Base, QUOTED, cut, has_http_host, is_loopback, parse_base, path_segment
from .default import DefaultMode
from .error import ApiFailure, NetworkError, duration_debug
from .http import ANSWER_LIMIT, Answer, Exchange, classify
from .mode import Contribution, LaunchCtx, NetworkMode, SlotSecret
from .oauth import OAUTH_FILE_LIMIT, OAuthClient
from .tailscale import (
    AUTH_KEY_PATH,
    AUTH_KEY_SLOT,
    KEY_DESCRIPTION_MAX,
    MAX_KEY_VALID_FOR_SECS,
    SOCKET_PATH,
    SOCKET_WAIT_ATTEMPTS,
    TailscaleMode,
    TailscaleSettings,
    key_description,
    valid_tag,
)
from .tailscale_api import API_BASE, API_TIMEOUT_MS, FORGET_ATTEMPTS, TOKEN_REFRESH_MARGIN_NS, TailscaleApi
