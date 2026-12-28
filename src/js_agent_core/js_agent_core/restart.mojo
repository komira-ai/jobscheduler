# =============================================================================
# restart.mojo: the lifecycle of an agent's start, made over what the runtime
# and the state root hold.
#
# The port of `Lifecycle::adopt` and its parts (crates/js-agent/src/lifecycle/
# machine/adopt.rs, owed.rs and held.rs), in this order:
#
# - the retired list is read back (an unreadable one is a finding);
# - the owed records of an earlier process are listed (an unreadable or cut
#   record, or a hook that cannot run the checks at the start, taints the
#   host `check-owed`);
# - each container is taken over or evicted, exited ones first, then the
#   longest running first (see adopt.mojo for what is taken over); a container
#   that cannot be removed stays booked, its slot quarantined, the host
#   tainted;
# - the scratch directories of no held or kept run are removed;
# - the owed checks run once for every owed run (a run whose scratch is still
#   there taints the host);
# - the unacknowledged results are held again, on the run they belong to.
#
# A free function over the `Lifecycle`, so the machine's own module stays
# under the file cap; `adopt` is the one constructor the agent uses.
# =============================================================================

from std.os.path import exists

from clock import Clock

from js_wire import Taint

from .adopt import (
    GPU_UNFIT,
    LABELS_UNREADABLE,
    LISTING_FULL,
    NEVER_STARTED,
    NOT_KEYED_BY_JOB,
    RUN_HELD,
    SLOT_HELD,
    keyed_by_job,
    label_run,
    label_slot,
    may_change_host,
    read_labels,
)
from .checks import CheckHook
from .codes import (
    CODE_HELD_UNREADABLE,
    CODE_OWED_CHECKED,
    CODE_OWED_FAILED,
    CODE_OWED_INCOMPLETE,
    CODE_OWED_UNREADABLE,
    CODE_SCRATCH_FAILED,
    CODE_UNADOPTABLE_CONTAINER,
    CODE_UNADOPTABLE_CONTAINER_KEPT,
    REASON_CHECK_OWED,
    REASON_HOST_JOB,
)
from .config import Config
from .event import Event
from .job import Booking, Job, Stage, cleanup_taint, host_taint
from .lifecycle import Lifecycle, Stuck
from .listing import listable
from .retired import Retired
from .runtime import Found, Runtime, RuntimeError


def _contains_u32(list: List[UInt32], value: UInt32) -> Bool:
    for item in list:
        if item == value:
            return True
    return False


def _longest_first(var found: List[Found]) -> List[Found]:
    """The containers, the longest running first (a selection sort: the list
    is at most the containers of one host)."""
    var out = List[Found](capacity=len(found))
    while len(found) > 0:
        var best = 0
        for j in range(1, len(found)):
            if found[j].running_ms > found[best].running_ms:
                best = j
        out.append(found.pop(best))
    return out^


def adopt[R: Runtime, H: CheckHook, C: Clock](
    var config: Config,
    var runtime: R,
    var checks: H,
    var clock: C,
    mut events: List[Event],
) raises RuntimeError -> Lifecycle[R, H, C]:
    """The lifecycle of an agent's start over what the runtime and the
    state root hold (see the header). Raises only when the runtime cannot
    list its containers: an agent that cannot see what it holds must not
    say hello."""
    var found = runtime.list_labelled()
    var life = Lifecycle[R, H, C](config^, runtime^, checks^, clock^)
    try:
        life.retired = Retired(life.config.state.read_retired())
    except e:
        events.append(Event.finding(String(), String(CODE_HELD_UNREADABLE), e.message))
    var ordered = _order(life, found^)
    var owed = _owed_at_start(life, events)
    for f in ordered:
        _take_over(life, f, events)
    var keep = life._held_ids()
    for stuck in life.stuck:
        if stuck.run_id:
            keep.append(stuck.run_id.value().copy())
    for name in life.config.scratch.sweep(keep):
        events.append(Event.finding(String(), String(CODE_SCRATCH_FAILED), "the scratch directory " + name + " cannot be removed"))
    _check_owed(life, owed, events)
    _restore_held(life, events)
    return life^

def _order[R: Runtime, H: CheckHook, C: Clock](mut life: Lifecycle[R, H, C], var found: List[Found]) -> List[Found]:
    """The containers, exited first, then the longest running first."""
    var exited = List[Found]()
    var running = List[Found]()
    for f in found:
        var done = False
        try:
            done = life.runtime.poll(f.id).is_exited()
        except:
            pass
        if done:
            exited.append(f.copy())
        else:
            running.append(f.copy())
    var out = _longest_first(exited^)
    out.extend(_longest_first(running^))
    return out^

def _take_over[R: Runtime, H: CheckHook, C: Clock](mut life: Lifecycle[R, H, C], found: Found, mut events: List[Event]):
    var why = Optional[StaticString]()
    var labelled = read_labels(found)
    if found.never_started:
        why = NEVER_STARTED
    elif not keyed_by_job(found):
        why = NOT_KEYED_BY_JOB
    elif not labelled:
        why = LABELS_UNREADABLE
    elif life._held_index(labelled.value().run_id):
        why = RUN_HELD
    elif labelled.value().slot and not life.slots.is_free(labelled.value().slot.value()):
        why = SLOT_HELD
    elif not listable(labelled.value().run_id, life._held_ids()):
        why = LISTING_FULL
    else:
        var used = life._standing().used_gpus.copy()
        for gpu in labelled.value().booking.gpus:
            if not life.config.capacity.offers_gpu(gpu) or _contains_u32(used, gpu):
                why = GPU_UNFIT
    if why:
        _evict(life, found, why.value(), events)
        return
    var l = labelled.value().copy()
    var now = life.now_ms()
    var left = l.wall_ms - found.running_ms if l.wall_ms > found.running_ms else UInt64(0)
    var host = may_change_host(found)
    var job = Job(l.run_id.copy(), l.lease_id.copy(), l.booking.copy(), l.slot, now + left, Stage.Running, found.id.copy(), host)
    job.adopted = True
    if l.slot:
        _ = life.slots.hold(l.slot.value())
    if host:
        life._seal(host_taint(l.run_id), None, events)
    life.adopted_leases.append(l.lease_id.copy())
    life.jobs.append(job^)
    events.append(Event.adopted(l.run_id.copy()))

def _evict[R: Runtime, H: CheckHook, C: Clock](mut life: Lifecycle[R, H, C], found: Found, why: StaticString, mut events: List[Event]):
    var run = label_run(found)
    if may_change_host(found):
        life._seal(Taint(String(REASON_HOST_JOB), run.copy(), None), None, events)
    try:
        life.runtime.stop(found.id, life.config.stop_grace_ms)
    except:
        pass
    try:
        life.runtime.remove(found.id)
        events.append(
            Event.finding(String(), String(CODE_UNADOPTABLE_CONTAINER), "container " + found.id.id + ": " + why + "; stopped and removed")
        )
    except e:
        life._seal(cleanup_taint(None, CODE_UNADOPTABLE_CONTAINER_KEPT), None, events)
        var booking = Booking(life.config.capacity.cpu_millis, life.config.capacity.memory_bytes, life.config.capacity.disk_bytes, life.config.capacity.gpus.copy())
        var labelled = read_labels(found)
        if labelled:
            booking = labelled.value().booking.copy()
        var slot = label_slot(found)
        if slot:
            life.slots.quarantine(slot.value())
        life.stuck.append(Stuck(run^, found.id.copy(), booking^, slot))
        events.append(
            Event.finding(
                String(),
                String(CODE_UNADOPTABLE_CONTAINER_KEPT),
                "container " + found.id.id + ": " + why + "; not removed, still on the host and booked: " + e.message,
            )
        )

def _owed_at_start[R: Runtime, H: CheckHook, C: Clock](mut life: Lifecycle[R, H, C], mut events: List[Event]) -> List[String]:
    var runs: List[String]
    try:
        runs = life.config.state.owed()
    except:
        life._seal(Taint(String(REASON_CHECK_OWED), None, String(CODE_OWED_UNREADABLE)), None, events)
        return List[String]()
    if len(runs) == 0:
        return runs^
    for run in runs:
        if not life.config.state.owed_complete(run):
            life._seal(Taint(String(REASON_CHECK_OWED), run.copy(), String(CODE_OWED_INCOMPLETE)), None, events)
            return List[String]()
    if not life.checks.checks_owed_at_start():
        life._seal(Taint(String(REASON_CHECK_OWED), runs[0].copy(), None), None, events)
        return List[String]()
    return runs^

def _check_owed[R: Runtime, H: CheckHook, C: Clock](mut life: Lifecycle[R, H, C], owed: List[String], mut events: List[Event]):
    if len(owed) == 0:
        return
    var first = owed[0].copy()
    for run in owed:
        if life._held_index(run):
            continue
        var dir = life.config.scratch.of(run)
        if exists(dir):
            life._seal(
                Taint(String(REASON_CHECK_OWED), run.copy(), String(CODE_SCRATCH_FAILED)),
                "the directory " + dir + " of run " + run + " is still on the host after the sweep",
                events,
            )
            return
    var found = life.checks.run_restored(first)
    if found:
        life._seal(Taint(String(REASON_CHECK_OWED), first.copy(), found.value().code.copy()), found.value().message(), events)
        return
    for run in owed:
        try:
            life.config.state.settle(run)
        except e:
            life._seal(
                Taint(String(REASON_CHECK_OWED), first.copy(), String(CODE_OWED_FAILED)),
                "a record of owed checks cannot be removed: " + e.message,
                events,
            )
            return
    events.append(
        Event.finding(
            String(),
            String(CODE_OWED_CHECKED),
            "the post-job checks owed by " + String(len(owed)) + " run(s) of an earlier process (" + first + " first) ran at the start and passed; their records are removed",
        )
    )

def _restore_held[R: Runtime, H: CheckHook, C: Clock](mut life: Lifecycle[R, H, C], mut events: List[Event]):
    var unreadable = List[String]()
    var records = life.config.state.read_held(unreadable)
    for why in unreadable:
        events.append(Event.finding(String(), String(CODE_HELD_UNREADABLE), why.copy()))
    for record in records:
        var id = record.result.run_id.copy()
        var held = life._held_index(id)
        if held:
            life.jobs[held.value()].result = record.result.copy()
            life.jobs[held.value()].input_failure = record.input_failure.copy()
            life.jobs[held.value()].host_memory = record.host_memory
            life._written.append(id^)
            continue
        if not listable(id, life._held_ids()):
            try:
                life.config.state.remove_held(id)
            except:
                pass
            events.append(Event.finding(id.copy(), String(CODE_HELD_UNREADABLE), "held/" + id + ".json: the agent can hold no more runs"))
            continue
        var booking = Booking(0, 0, 0, List[UInt32]())
        var job = Job(id.copy(), record.result.lease_id.copy(), booking^, None, 0, Stage.Freed, None, False)
        job.result = record.result.copy()
        job.input_failure = record.input_failure.copy()
        job.host_memory = record.host_memory
        life.jobs.append(job^)
        life._written.append(id^)
