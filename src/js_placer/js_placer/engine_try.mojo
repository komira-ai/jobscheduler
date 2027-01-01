# =============================================================================
# engine_try.mojo: one placement round of a queued job: the hosts it is offered, the curve and memory rules, the grant.
#
# The port of crates/js-sched-placer/src/engine/jobs.rs (`try_job`), memory_shadow.rs (`shadowed_try`), curve_room.rs (`or_on_the_rest`) and memory_room.rs (`judge_round`).
#
# Differences from Rust:
#
#   - Free functions that take the engine first (`mut engine: Engine`).
# =============================================================================

from js_jobs import AllocationRecord, JobRecord
from js_sched.ordered import OrderedMap
from js_types import HostId, JobId
from js_types.sched import FarmTime, OperationId, WorkerId

from .engine import Engine
from .walker import Walker
from js_sched.refusal import RefusalKind

from .curve_room_book import Granted
from js_sched.input import Event
from js_sched.ordered import set_contains, set_insert
from js_sched.scheduler.gate_ops import set_memory_judged
from js_sched.scheduler.handoff import forget_queued
from js_sched.scheduler.view import take_refusals
from js_sched.scheduler.recover import Recovered, recover
from js_sched.scheduler.view import next_operation

from .engine import Placed
from .engine_curve import ShadowRound, by_curve, judge_cpu, judge_in_shadow
from .engine_curve_walk import placed_by_curve
from .engine_hosts import place_again, place_one
from .engine_jobs import hold_job
from .engine_memory import judge_memory, memory_decided, within_memory
from .engine_memory_shadow import shadows_memory
from .engine_predict import book_refusal, book_refusals
from .engine_whole import feed, whole_tick
from .map import worker
from .sizes_observe_on import placed
from .walker import JOB_TERM


def try_job(mut engine: Engine, walker: Walker, room: List[HostId], capable: List[HostId], now: FarmTime, mut settled: Bool) -> Optional[HostId]:
    """One placement round for `walker`, held to `room` (the hosts the walk leaves open to it) and `capable`: the host it was placed on, held in the engine, or none, its operation forgotten (`Engine::try_job`)."""
    # The whole-node requests are placed first, numbered in their own term.
    whole_tick(engine, now)
    var operation = next_operation(engine.sched)
    recover(engine.sched, JOB_TERM, operation, operation.value, List[Recovered]())
    var open = List[HostId]()
    for host in room:
        if set_contains(capable, host) and not engine.port_held_on(host, walker.host_ports):
            open.append(host.copy())
    var free = List[HostId]()
    var full = List[HostId]()
    for host in open:
        if engine.room_fits(host, walker.booked):
            free.append(host.copy())
        else:
            full.append(host.copy())
    # A host the bookings fill by memory or open files is refused here, before the
    # scheduler sees it: say so, as the scheduler's refusals are said.
    for host in full:
        var refusal = engine.room.full_refusal(host, walker.booked)
        if refusal:
            book_refusal(engine, walker.job, worker(host), refusal.take())
    free = within_memory(engine, walker, free)
    var curved = by_curve(engine, walker, free)
    var only = List[WorkerId]()
    for host in curved.hosts:
        _ = set_insert(only, worker(host))
    var rest = List[WorkerId]()
    for host in curved.rest:
        _ = set_insert(rest, worker(host))
    if len(only) == 0:
        judge_in_shadow(engine, walker, ShadowRound(open.copy(), only.copy(), Optional[HostId](), List[Tuple[WorkerId, RefusalKind]]()))
        var next = OperationId(value=operation.value + 1 if operation.value != UInt64.MAX else operation.value)
        recover(engine.sched, JOB_TERM, next, operation.value, List[Recovered]())
        if not settled:
            _ = feed(engine, now, Event.Tick())
            settled = True
        return Optional[HostId]()
    if engine.job_rounds != UInt64.MAX:
        engine.job_rounds += 1
    judge_round(engine, operation, curved.judged, only, rest)
    var granted = place_one(engine, operation, walker.request.copy(), walker.wall_ns, walker.charge.copy(), only.copy(), now)
    var tried = or_on_the_rest(engine, operation, granted^, only^, rest^, now)
    granted = tried[0].copy()
    only = tried[1].copy()
    var refused = book_refusals(engine, walker.job)
    # A placement held below changes the scheduler; a round that placed nothing ticked it
    # at `now` and changed nothing after.
    settled = not granted
    var placed_on = Optional[HostId]()
    if granted:
        for host in room:
            if worker(host) == granted.value().worker:
                placed_on = Optional[HostId](host.copy())
                break
    judge_in_shadow(engine, walker, ShadowRound(open^, only^, placed_on.copy(), refused^))
    if placed_on:
        var host = placed_on.take()
        hold_job(engine, walker.job, host, walker.host_ports.copy(), Placed(granted.value().lease, operation))
        engine.room.add(host, walker.booked)
        placed_by_curve(engine, walker, host, now)
        placed(engine.sizes, walker.job, walker.booked)
        return Optional[HostId](host^)
    _ = forget_queued(engine.sched, operation)
    return Optional[HostId]()


def shadowed_try(mut engine: Engine, walker: Walker, room: List[HostId], capable: List[HostId], now: FarmTime, mut settled: Bool) -> Optional[HostId]:
    """`try_job` with the memory shadow's judgement of the round before it and the placement's verdict after it. The round places exactly as it would alone (`Engine::shadowed_try`)."""
    # A walk with no host held to a memory capacity judges nothing: the queue's rounds cost the shadow nothing then.
    var judging = shadows_memory(engine) and len(engine.memory.hosts) > 0
    var fits = False
    if judging:
        fits = judge_memory(engine, walker, room, capable)
    var host = try_job(engine, walker, room, capable, now, settled)
    if judging:
        memory_decided(engine, walker, fits, host, now)
    return host^


def or_on_the_rest(mut engine: Engine, operation: OperationId, granted: Optional[Granted], only: List[WorkerId], rest: List[WorkerId], now: FarmTime) -> Tuple[Optional[Granted], List[WorkerId]]:
    """The placement of a round's `operation`: `granted`, the first try's on `only`, unless it placed nothing while `rest` (the hosts `by_curve` held back) is not empty; then the operation is placed again at `now` on `only` and `rest` together, so that a curve host the job's curve fits but the scheduler refuses for something else (its memory, say) never keeps it off a plain host. Answers the placement and the hosts the round offered in the end (`Engine::or_on_the_rest`)."""
    if Bool(granted) or len(rest) == 0:
        return (granted.copy(), only.copy())
    var all = only.copy()
    for worker_ in rest:
        _ = set_insert(all, worker_.copy())
    # The second try asks the curve hosts again, and they refuse again: the first try's refusals are dropped, so each host's refusal of the job is counted once.
    _ = take_refusals(engine.sched)
    var again = place_again(engine, operation, all.copy(), now)
    return (again^, all^)


def judge_round(mut engine: Engine, operation: OperationId, cpu: OrderedMap[WorkerId, UInt64], offered_cpu: List[WorkerId], offered_memory: List[WorkerId]):
    """Tells the scheduler what the walk judges itself of `operation`: the CPU of the curve hosts of `cpu` (`judge_cpu`), and the memory of the hosts of the two tries (`offered_cpu` is the first try's set, `offered_memory` the second's) whose memory the walk judges: it did (`within_memory`) (`Engine::judge_round`)."""
    judge_cpu(engine, operation, cpu.copy())
    var judged = List[WorkerId]()
    for worker_ in offered_cpu:
        if set_contains(engine.remaining.judged, worker_):
            _ = set_insert(judged, worker_.copy())
    for worker_ in offered_memory:
        if set_contains(engine.remaining.judged, worker_):
            _ = set_insert(judged, worker_.copy())
    if len(judged) > 0:
        set_memory_judged(engine.sched, operation, judged^)
