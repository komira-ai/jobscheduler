# =============================================================================
# test_heartbeat_load.mojo: a heartbeat's load under the booked rule.
#
# The port of crates/js-sched/tests/heartbeat_load.rs: the test
# a_load_changes_nothing_the_scheduler_does.
#
# Catches: a scheduler that was not given a load configuration acting on the
# `load` of a heartbeat: it answers a heartbeat with a load exactly as it answers
# the same heartbeat without one.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.input import DaemonInstance, Event, Input
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.machine import apply
from js_sched.testing_rig import GIB, linux
from js_types.sched import Effect, FarmTime, LeaseId, Resources, WorkerId
from js_types.sched.usage import LeaseClock, LeaseMinute, NodeLoad


def _farm() raises -> Scheduler:
    var s = Scheduler(1)
    var up = Event.WorkerUp(
        WorkerId.new("node-a"),
        DaemonInstance.new("one"),
        False,
        Resources.new(1_000, GIB),
        linux(),
    )
    assert_equal(len(apply(s, Input.new(FarmTime.from_millis(0), up^))), 0)
    return s^


def _beat(mut s: Scheduler, load: Optional[NodeLoad]) -> List[Effect]:
    var event = Event.Heartbeat(WorkerId.new("node-a"), List[LeaseId](), load.copy())
    return apply(s, Input.new(FarmTime.from_millis(5_000), event^))


def _same(a: List[Effect], b: List[Effect]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def test_a_load_changes_nothing_the_scheduler_does() raises:
    var covered = List[LeaseId]()
    covered.append(LeaseId.new(1, 1))
    var load = NodeLoad(
        seq=7,
        mono_usec=1,
        cpu_usage_usec=UInt64.MAX,
        memory_working_set_bytes=UInt64.MAX,
        memory_active_file_bytes=2,
        host_swap_used_bytes=5,
        jobs_memory_bytes=Optional[UInt64](),
        nonjob_memory_bytes=Optional[UInt64](),
        covered=covered^,
        actions_cpu_limited=True,
        cpu_throttled_usec=3,
        cpu_pressure_some_total_usec=4,
        lease_clocks=List[LeaseClock](),
        minutes=List[LeaseMinute](),
    )
    var loaded = _farm()
    var plain = _farm()
    assert_true(_same(_beat(loaded, Optional[NodeLoad](load^)), _beat(plain, Optional[NodeLoad]())))
    assert_true(_same(_beat(loaded, Optional[NodeLoad]()), _beat(plain, Optional[NodeLoad]())))


def main() raises:
    test_a_load_changes_nothing_the_scheduler_does()
    print("test_heartbeat_load: PASS")
