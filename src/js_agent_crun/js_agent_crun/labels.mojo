# =============================================================================
# labels.mojo: the labels the crun runtime puts on a lease and records in its
# ledger.
#
# The port of the constants of crates/js-agent/src/lifecycle/runtime/label.rs.
# Those of the run's booking (`LABEL_RUN` to `KEYING_JOB`) are js_agent_core's
# (`js_agent_core.runtime`), imported here and not declared twice; the rest
# (`LABEL_AGENT`, `LABEL_CREATED_MS`, `LABEL_HOST_PORTS`, `LABEL_NETWORK`,
# `LABEL_NETWORK_PORTS`) are declared here, with the text of the Rust
# constants; the adoption reads the last three back. The package does not import js_agent_engine,
# which declares `LABEL_AGENT` and `LABEL_CREATED_MS` for its own runtime.
#
# Differences from Rust: the constants carry the prefix `LABEL_`, as those of
# js_agent_core do.
# =============================================================================

from js_agent_core.runtime import (
    KEYING_JOB,
    LABEL_CPU_MILLIS,
    LABEL_DISK_BYTES,
    LABEL_GPUS,
    LABEL_ISOLATION,
    LABEL_KEYING,
    LABEL_LEASE,
    LABEL_MEMORY_BYTES,
    LABEL_RUN,
    LABEL_SLOT,
    LABEL_WALL_MS,
)

comptime LABEL_AGENT: StaticString = "jobscheduler.dev/agent"
"""The id the agent registered under. A runtime puts it on every container it
makes and lists only the containers that carry it, so two agents sharing one
runtime never adopt each other's jobs."""
comptime LABEL_CREATED_MS: StaticString = "jobscheduler.dev/created-ms"
"""When a runtime made the container, in milliseconds since the Unix epoch."""
comptime LABEL_HOST_PORTS: StaticString = "jobscheduler.dev/host-ports"
"""The host ports of a run the crun runtime offers them to, each `HOST` or
`HOST:JOB`, comma separated in the start's order."""
comptime LABEL_NETWORK: StaticString = "jobscheduler.dev/network"
"""The network level a crun run was admitted at (`none`, `allow-list` or
`open`)."""
comptime LABEL_NETWORK_PORTS: StaticString = "jobscheduler.dev/network-ports"
"""The ports a wired crun run declared, each `HOST:CONTAINER`, comma
separated in the start's order."""
