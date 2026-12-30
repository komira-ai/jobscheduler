"""The boot script of a launched machine (step J31 of
`docs/design/mojo-jobscheduler.md`; the port of crates/js-lease-server/src/bootstrap).

A `js_elastic` `BootPlan` is rendered into the script the machine runs, masked
(`render_masked`: every secret prints as `***`) or filled (`render_filled`, and
`payload` for the `BootPayload` a provider delivers). The package holds the
render and its `RenderError` and `BootSecrets`, the quoting of every value that
reaches the script (`word`, `single_quoted`, `unit_quoted`, `hex`), the block on
the metadata address and the user namespace of the jobs (their constants and the
texts `metadata_rules`, `metadata_unit` and `userns_merge`). It reads no clock,
no environment and opens no socket; the public API takes and returns owned
values only, no pointers.
"""

from .error import MAX_SECRET_BYTES, MAX_STEPS, RenderError
from .metadata import (
    DROP_RULES,
    METADATA_ADDRESS,
    METADATA_RULES_PATH,
    METADATA_TABLE,
    METADATA_UNIT,
    NFT_BIN,
    metadata_rules,
    metadata_unit,
)
from .render import (
    AGENT_PATH,
    GPU_TOOLKIT_HOOK_PATH,
    MASK,
    BootSecrets,
    cloud_init_traces,
    payload,
    render_filled,
    render_masked,
)
from .shell import hex, single_quoted, unit_quoted, word
from .userns import DAEMON_JSON, SUBID_COUNT, SUBID_START, SUBID_USER, userns_merge
