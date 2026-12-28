# =============================================================================
# listing.mojo: how many jobs a heartbeat can list: each held job takes the
# room of its longest entry, and the jobs together stay inside the part of the
# heartbeat's body budget the listing has, so a heartbeat always fits.
#
# The port of the budget of crates/js-agent/src/lifecycle/machine/listing.rs
# (`entry_len`, `LISTED_BUDGET`, `listable`). A start that would not fit is
# skipped (`Skip::Full`) and its job is never held.
#
# Differences from Rust: the fit of the results inside one heartbeat (which
# result rides which beat, and the cut of log tails) is the session's, and is
# ported with it (step J15); this module holds the admission half only.
# =============================================================================

from js_wire import HeldJob, HeldState
from js_wire.limits import HEARTBEAT_BODY_BUDGET, MAX_LOAD_BYTES, MAX_MEMORY_BYTES

comptime ENVELOPE_MARGIN: Int = 4096
"""The room kept for the heartbeat's other members."""
comptime RESULT_RESERVE: Int = 8192
"""The room kept for results beside the listing."""
comptime LIST_ROOM: Int = HEARTBEAT_BODY_BUDGET - MAX_LOAD_BYTES - ENVELOPE_MARGIN
"""The room of the listing and its results in one heartbeat."""
comptime LISTED_BUDGET: Int = LIST_ROOM - RESULT_RESERVE
"""The room the held jobs' entries may take together."""


def entry_len(job_id: String) -> Int:
    """The most room the entry of `job_id` takes in a heartbeat's listing,
    with its comma: the longer of its exited and its running forms."""
    var exited = HeldJob(job_id.copy(), HeldState.ExitedUnacked, None, None).encode()
    var running = HeldJob(job_id.copy(), HeldState.Running, None, MAX_MEMORY_BYTES).encode()
    return max(exited.byte_length(), running.byte_length()) + 1


def listable(job_id: String, held: List[String]) -> Bool:
    """Whether a heartbeat could list `job_id` beside the jobs `held`."""
    var used = 0
    for id in held:
        used += entry_len(id)
    return used + entry_len(job_id) <= LISTED_BUDGET
