# =============================================================================
# defaults.mojo: the session timing the server proposes unless configured
# otherwise, and the rule that ties a grace to the heartbeat interval.
#
# The port of the constants and `grace_covers_heartbeats` of
# crates/js-agent-wire/src/lib.rs. A duration the Rust crate holds as a
# `Duration` is a `UInt64` of milliseconds here.
# =============================================================================

# The heartbeat interval the server proposes in `Welcome` unless its
# configuration says otherwise, in milliseconds.
comptime DEFAULT_HEARTBEAT_INTERVAL_MS: UInt64 = 5_000
# How long a host may stay silent before the server treats it as lost, unless
# its configuration says otherwise, in milliseconds.
comptime DEFAULT_GRACE_MS: UInt64 = 15_000
# The longest `Retry-After` an agent obeys, in milliseconds: a server that asks
# for more is not allowed to silence the host for longer. It bounds the wait
# before an agent's next hello, so a server that restarts must allow for it
# before it reads a missing host as gone.
comptime RETRY_AFTER_CAP_MS: UInt64 = 120_000
# The hellos one credential may say in a burst, unless the server's
# configuration says otherwise (`--agent-hello-burst`).
comptime DEFAULT_HELLO_BURST: UInt32 = 60
# How often a credential that spent its burst is allowed one more hello, in
# milliseconds, unless the server's configuration says otherwise
# (`--agent-hello-interval`).
comptime DEFAULT_HELLO_INTERVAL_MS: UInt64 = 1_000


def grace_covers_heartbeats(heartbeat_interval_ms: UInt64, grace_ms: UInt64) -> Bool:
    """Whether a grace period is long enough for the heartbeat interval: more
    than two intervals (saturating), so one lost heartbeat never makes a live
    host look lost."""
    var twice = heartbeat_interval_ms * 2
    if heartbeat_interval_ms > UInt64.MAX // 2:
        twice = UInt64.MAX
    return grace_ms > twice
