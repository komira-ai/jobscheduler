"""`js_mac_provision`: limits the egress of a Mac pool's users with a pf anchor, in Mojo (docs/design/mojo-jobscheduler.md,
step J35).

The port of the Rust crate `js-mac-provision` (crates/js-mac-provision). Under `Net::On` a Seatbelt profile cannot
name the hosts a process may reach (its `remote ip` filter takes only `*` and `localhost`), so the network of a pool
user is limited outside the sandbox, by the packet filter, keyed on the user's uid.

- `policy`: the uid range, the endpoints and the anchor name, checked when made.
- `render`: the anchor's text, a pure function of the policy.
- `pfctl`: `pfctl` behind a trait, with the real runner.
- `provision`: install, check and remove over a `Pfctl`.
- `counters`: the per-rule packet counters of the anchor, which show pf blocked a packet.
- `agent_flags`: the anchor the macOS agent's flags file names.
- `apply`: loads that anchor unless it is in force.
- `launchd`: the property list of the LaunchDaemon that keeps the anchor loaded.
- `daemon`: the property lists of the js-agent package's two LaunchDaemons.
- `testing`: the fakes the tests run against.

Not ported: `probe` and the `pf_probe` example (a root-only test tool, which stays in Rust) and the root test
`pf_as_root`. Everything builds and is tested on every platform with a fake `pfctl`; only the real `pfctl` needs a
Mac and root.

The public API takes and returns owned values only; no pointers. A refusal that Rust returns in an `Err` is a typed
error, raised.
"""

from .agent_flags import (
    AgentPf,
    DEFAULT_ANCHOR,
    DEFAULT_STATE_DIR,
    FactsSource,
    FileFacts,
    FlagFault,
    FlagsError,
    MAX_BYTES,
    Policy,
    SystemFacts,
    read,
    read_system,
)
from .apply import Applied, ApplyError, apply
from .counters import CountersError, RuleCounters, Which, block_packets, parse, rise
from .counters import read as read_counters
from .daemon import Daemon, pf_pool_plist
from .io_error import IoError
from .launchd import render_plist
from .pfctl import Output, Pfctl, SYSTEM_PFCTL, SystemPfctl
from .policy import (
    AnchorName,
    Endpoint,
    Ipv4,
    MAX_ANCHOR_LEN,
    MAX_COMPONENT_LEN,
    MAX_POOL_UIDS,
    MAX_UID,
    MIN_UID,
    PolicyError,
    UidRange,
)
from .provision import (
    Config,
    NO_TOKEN_FILE,
    PENDING_FILE,
    ProvisionError,
    Provisioner,
    READBACK_FILE,
    RULES_FILE,
    TOKEN_FILE,
    enforced,
    is_enabled,
    parse_token,
    references,
)
from .render import LINK_LOCAL, render
from .testing import FakePfctl, FixedFacts
