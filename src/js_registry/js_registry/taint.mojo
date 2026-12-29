# =============================================================================
# taint.mojo: the taint a failed prepare of a whole-host job puts on its host,
# the clear an operator makes, and the taint a caller takes from a store it
# shares with other servers.
#
# The port of crates/js-registry/src/registry/taint.rs. A taint ends by the
# host's own word (a heartbeat: its report that it cleared the taint, or its
# saying it holds none when the taint is one the agent made, which a
# `host-unsafe` taint is not), or by `clear_taint_of`, which the operator's
# call makes after the caller has written the binding without it, and which is
# the only end of a `host-unsafe` taint and of a host job's. The functions
# here change the tables of one `_State`; `Registry` takes the lock around
# each.
# =============================================================================

from js_types import HostId
from js_wire import Taint

from ._eq import opt_taint_eq
from .beat import agent_made
from .state import _State
from .whole import prepare_taint


def taint_after_prepare_of(mut state: _State, host: HostId) -> Bool:
    """Taints `host` as a refused `host-unsafe` prepare does, when the
    registry knows the host and it has no taint yet: the first taint is kept.
    Answers whether the host's taint changed."""
    var at = state.records.find(host)
    if at < 0:
        return False
    ref record = state.records.items[at]
    if record.taint:
        return False
    record.taint = Optional[Taint](prepare_taint())
    return True


def clear_taint_of(mut state: _State, host: HostId) -> Optional[Taint]:
    """Ends the taint of `host`, whoever set it, and answers the taint it
    held: none when the registry does not hold `host` or the host has none."""
    var at = state.records.find(host)
    if at < 0:
        return Optional[Taint]()
    ref record = state.records.items[at]
    var held = record.taint.copy()
    record.taint = Optional[Taint]()
    return held^


def take_stored_taint_of(mut state: _State, host: HostId, stored: Optional[Taint]) -> Bool:
    """Takes `stored`, the taint the host's binding holds in the store, as the
    taint of `host`: it replaces the taint the registry holds, or ends it when
    `stored` is none. A taint the server made itself is never replaced or
    ended. Answers whether the host's taint changed."""
    var at = state.records.find(host)
    if at < 0:
        return False
    ref record = state.records.items[at]
    var server_made = Bool(record.taint) and not agent_made(record.taint.value())
    if server_made or opt_taint_eq(record.taint, stored):
        return False
    record.taint = stored.copy()
    return True
