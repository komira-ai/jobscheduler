# =============================================================================
# outage.mojo: the state store being down.
#
# The port of crates/js-sched/src/scheduler/outage.rs: `store_unavailable`,
# `store_available` and `settling`.
# =============================================================================

from js_sched.fence import LEASE_GRACE_NS
from js_sched.scheduler.core import Scheduler
from js_types.sched import FarmTime


def store_unavailable(mut s: Scheduler):
    """The state store refused a write: nothing is given up or placed until
    `store_available`."""
    s.store_down = True


def store_available(mut s: Scheduler, now: FarmTime):
    """The state store took a write again at `now`. Every expiry timer restarts:
    for `LEASE_GRACE` after `now` no lease is given up for the silence of its
    worker, so an outage that kept the scheduler from hearing its workers does not
    requeue all running work at once. A worker that is not heard from by then has
    its leases given up as a silent worker's are. A heartbeat is not held back: the
    running set it lists is heard now, and a lease it leaves out is given up as
    ever."""
    s.store_down = False
    s.grace_until = now.saturating_add(LEASE_GRACE_NS)


def settling(s: Scheduler) -> Bool:
    """Whether giving a lease up for silence waits: the store is down, or has not
    been back for the grace."""
    return s.store_down or s.now < s.grace_until
