# =============================================================================
# engine_memory.mojo: the memory the walk judges: each host's charge by the sum of its jobs' memory curves, the room a queued job needs, the refusals for want of swap.
#
# The port of crates/js-sched-placer/src/memory_room.rs, memory_sum.rs, memory_no_swap.rs (`say_no_swap`) and the walk-facing parts of memory_shadow.rs (`begin_memory_walk`, `end_memory_walk`, `memory_decided`, `remaining_decided`, `judge_memory`) and `memory_start` of curve_fill.rs.
#
# Differences from Rust:
#
#   - Free functions that take the engine first (`mut engine: Engine`).
#   - `live_memory` and `last_reading`, private methods of Rust's `impl Engine`, are free functions here (`live_memory` is public so a test can read a live job's term).
#   - `book_refusal` and `book_no_swap` are called on the engine's refusal book (`engine.refused`) with the engine's log, as `engine_predict` is a layer above this module.
#   - A set (`BTreeSet`) is a sorted `List`; `BTreeMap` is `OrderedMap`.
#   - Rust's `memory_charge`, which hands the charge a walk holds for a host out by reference, has no function: `memory_start` and `memory_fill` read the charge (the held one, else the host's own) where it is kept, so a walk copies no sum.
#   - The lines of `remaining_decided` are said under the target `js_sched_placer::sizes::profile` and those of `say_no_swap` under `js_sched_placer::engine::memory_no_swap`, the targets of the Rust lines.
# =============================================================================

from js_caps import MEMORY_CAP_BYTES, COMPRESSOR
from js_jobs import JobRecord
from js_sched import Refusal
from js_sched.ordered import OrderedMap, set_contains, set_insert
from js_sched.scheduler.view import load_view
from js_sizing import HostSum, JobCurve, JobTerm, Key
from js_types import HostId, JobId
from js_types.accel_vocab import parse_unsigned
from js_types.sched import FarmTime, WorkerId

from ._arith import sat_add, sat_sub
from .curve_room_book import Fill, LiveJob, leaves_memory
from .engine import Engine
from .engine_memory_shadow import memory_reading, nonjob_reading, shadows_memory
from .curves import HostMemoryShadow, SumView
from .log import LogField, LogLevel
from .map import worker
from .memory_charge import HostCharge, HeldNow, swap_backed, swap_facts
from .memory_room import FOR_LIFE_MS
from .memory_shadow_book import FRESH_MS, PlacedMemory, Queued, curve_peak
from .sizes_base import class_name, key_of
from .sizes_class import Curves
from .sizes_mean import MeanKeys
from .sizes_mean import mean_keys_of as job_mean_keys
from .sizes_profile_ahead import Ahead, Resource
from .sizes_profile_ahead_on import ahead_of
from .walker import Walker


def books_memory_by_curve(engine: Engine, host: HostId) -> Bool:
    """Whether `host`'s memory is booked by its jobs' memory curves (`Engine::books_memory_by_curve`)."""
    var named = engine.curve.memory_hosts.books(host) and engine.curve.hosts.books(host)
    var reported = memory_capped(engine, host) or reports_compressor(engine, host) or reports_nonjob(engine, host)
    return engine.curves == Curves.On and named and reported


def reports_nonjob(engine: Engine, host: HostId) -> Bool:
    """Whether `host`'s agent reports the memory outside its jobs (`Engine::reports_nonjob`)."""
    var shape = engine.hosts.get(host)
    var swapped = Bool(shape) and swap_backed(shape.value().capabilities())
    return swapped and Bool(nonjob_reading(engine, host))


def nonjob_charged(engine: Engine, host: HostId) -> UInt64:
    """The non-job memory placement charges `host` (`Engine::nonjob_charged`)."""
    var reading = nonjob_reading(engine, host)
    var bytes = UInt64(0)
    if reading:
        bytes = reading.value()
    if memory_capped(engine, host):
        return 0
    return bytes


def memory_capped(engine: Engine, host: HostId) -> Bool:
    """Whether `host` reports a memory cap its jobs are held to (`Engine::memory_capped`)."""
    var shape = engine.hosts.get(host)
    if not shape:
        return False
    var text = shape.value().capabilities().get(String(MEMORY_CAP_BYTES))
    if not text:
        return False
    var cap = parse_unsigned(text.value(), UInt64.MAX)
    return Bool(cap) and cap.value() <= shape.value().resources().memory_bytes()


def reports_compressor(engine: Engine, host: HostId) -> Bool:
    """Whether `host` reports a memory compressor (`Engine::reports_compressor`)."""
    var shape = engine.hosts.get(host)
    return Bool(shape) and shape.value().capabilities().contains(String(COMPRESSOR))


def held_now(engine: Engine, job: JobId, host: HostId, now: FarmTime) -> Optional[UInt64]:
    """What `job` holds of `host`'s memory now, as the last jobs' memory reading gives it (`Engine::held_now`)."""
    var held = engine.remaining.held_now.get(job)
    if not held:
        return Optional[UInt64]()
    var age = sat_sub(now.as_millis(), held.value().at.as_millis())
    if held.value().host == host and age <= FRESH_MS:
        return Optional[UInt64](held.value().bytes)
    return Optional[UInt64]()


def jobs_memory_heard(mut engine: Engine, host: HostId, memory: OrderedMap[String, UInt64], now: FarmTime):
    """Keeps what each job on `host` held of its memory, as the host's agent reported it (`Engine::jobs_memory_heard`)."""
    if engine.curves == Curves.Off:
        return
    var kept = OrderedMap[JobId, HeldNow]()
    for i in range(len(engine.remaining.held_now)):
        ref old = engine.remaining.held_now.value_ref(i)
        if old.host != host:
            kept.insert(engine.remaining.held_now.key_at(i), old.copy())
    for i in range(len(memory)):
        try:
            var job = JobId.parse(memory.key_at(i))
            kept.insert(job^, HeldNow(host.copy(), now, memory.value_at(i)))
        except:
            continue
    engine.remaining.held_now = kept^


def last_reading(engine: Engine, host: HostId) -> Optional[UInt64]:
    """What `host` last read, however long ago, in bytes (`Engine::last_reading`)."""
    var reading = memory_reading(engine, host)
    if reading:
        return Optional[UInt64](reading.value()[1])
    return Optional[UInt64]()


def begin_remaining_walk(mut engine: Engine, hosts: List[HostId], now: FarmTime):
    """Starts the walk's ledger of the memory left on `hosts` (`Engine::begin_remaining_walk`)."""
    engine.remaining.judged = List[WorkerId]()
    engine.remaining.no_swap = OrderedMap[HostId, String]()
    var live = OrderedMap[JobId, HeldNow]()
    for i in range(len(engine.remaining.held_now)):
        var job = engine.remaining.held_now.key_at(i)
        if engine.book.live.contains(job):
            live.insert(job^, engine.remaining.held_now.value_at(i))
    engine.remaining.held_now = live^
    var charges = OrderedMap[HostId, HostCharge]()
    var judged = List[HostId]()
    var held_to = List[HostId]()
    for host in hosts:
        var limit = engine.room.memory_capacity(host)
        if not limit:
            continue
        held_to.append(host.copy())
        # A host judged by curve has a shape: it reported a memory cap, the
        # compressor or, with its shape known, its memory outside its jobs.
        var shape = engine.hosts.get(host)
        var by_curve = books_memory_by_curve(engine, host)
        if shape and by_curve and not swap_backed(shape.value().capabilities()):
            var facts = swap_facts(shape.value().capabilities())
            engine.remaining.no_swap.insert(host.copy(), facts^)
            judged.append(host.copy())
            continue
        # A host the walk judges is charged by its last reading, of any age: a
        # late or missing heartbeat must not read as room; and before its first
        # reading by its jobs and leases alone, with no host term. Any other
        # host, which keeps the flat test, is charged (for the shadow's counts)
        # by a fresh reading alone.
        if by_curve:
            var charge = charge_of(engine, host, limit.value(), last_reading(engine, host), now)
            charges.insert(host.copy(), charge^)
            judged.append(host.copy())
        else:
            var used = fresh_reading(engine, host, now)
            if used:
                var charge = charge_of(engine, host, limit.value(), used, now)
                charges.insert(host.copy(), charge^)
    for host in judged:
        engine.room.judge_memory(host)
        _ = set_insert(engine.remaining.judged, worker(host))
    engine.remaining.charges = charges^
    say_no_swap(engine, held_to)


def unoffered_charges(mut engine: Engine, offered: List[HostId], now: FarmTime) -> List[Tuple[HostId, HostCharge]]:
    """The charges of the hosts that book memory by curve and are not in `offered` (`Engine::unoffered_charges`)."""
    var judged = List[HostId]()
    for i in range(len(engine.hosts)):
        var host = engine.hosts.key_at(i)
        if set_contains(offered, host):
            continue
        if books_memory_by_curve(engine, host) and swap_backed(engine.hosts.value_ref(i).capabilities()):
            judged.append(host^)
    var charges = List[Tuple[HostId, HostCharge]]()
    for host in judged:
        var used = last_reading(engine, host)
        var charge = charge_of(engine, host, 0, used, now)
        charges.append(Tuple[HostId, HostCharge](host.copy(), charge^))
    return charges^


def within_memory(mut engine: Engine, walker: Walker, free: List[HostId]) -> List[HostId]:
    """The hosts of `free` whose memory the walk judges that `walker`'s memory curve fits (`Engine::within_memory`)."""
    var any_judged = False
    for host in free:
        if judges_memory(engine, host) or refuses_unswapped(engine, host):
            any_judged = True
            break
    if not any_judged:
        return free.copy()
    var kept = List[HostId]()
    for host in free:
        var facts = engine.remaining.no_swap.get(host)
        if facts:
            engine.refused.book_no_swap(engine.sizes.log, walker.job.copy(), host.copy(), facts.take())
            continue
        var over = Optional[Refusal]()
        if judges_memory(engine, host):
            var at = engine.remaining.held.index_of(host)
            if at >= 0:
                over = engine.remaining.held.value_ref(at).first_over(walker.memory)
            else:
                var charged = engine.remaining.charges.index_of(host)
                over = engine.remaining.charges.value_ref(charged).first_over(walker.memory)
        if over:
            engine.refused.book_refusal(engine.sizes.log, walker.job.copy(), worker(host), over.take())
        else:
            kept.append(host.copy())
    return kept^


def _fill_of(charge: HostCharge, term: JobCurve) -> Fill:
    # How full `charge` would be with `term` added.
    return Fill(charge.fullest(term), charge.limit())


def memory_fill(engine: Engine, host: HostId, term: JobCurve) -> Fill:
    """How full the memory charge of a host whose memory the walk judges would be with `term` added: the charge the walk holds for it, else its own, read where it is kept (`Engine::memory_charge`)."""
    var held = engine.remaining.held.index_of(host)
    if held >= 0:
        return _fill_of(engine.remaining.held.value_ref(held), term)
    return _fill_of(engine.remaining.charges.value_ref(engine.remaining.charges.index_of(host)), term)


def judges_memory(engine: Engine, host: HostId) -> Bool:
    """Whether the walk judges `host`'s memory by the sum of its jobs' curves (`Engine::judges_memory`)."""
    return set_contains(engine.remaining.judged, worker(host)) and engine.remaining.charges.contains(host)


def refuses_unswapped(engine: Engine, host: HostId) -> Bool:
    """Whether the walk refuses every job on `host` for want of swap (`Engine::refuses_unswapped`)."""
    return engine.remaining.no_swap.contains(host)


def fresh_reading(engine: Engine, host: HostId, now: FarmTime) -> Optional[UInt64]:
    """The non-job memory `host` reported within `FRESH_MS` of `now` (`Engine::fresh_reading`)."""
    var reading = memory_reading(engine, host)
    if not reading:
        return Optional[UInt64]()
    var age = sat_sub(now.as_millis(), reading.value()[0].as_millis())
    if age <= FRESH_MS:
        return Optional[UInt64](reading.value()[1])
    return Optional[UInt64]()


def say_no_swap(mut engine: Engine, judged: List[HostId]):
    """Says how the hosts the walk judged stand against the last walk's for want of swap (`Engine::say_no_swap`)."""
    for host in judged:
        var now = engine.remaining.no_swap.get(host)
        var before = engine.remaining.standing.get(host)
        if Bool(now) == Bool(before) and (not now or now.value() == before.value()):
            continue
        if now:
            var facts = now.take()
            engine.sizes.log.say(
                LogLevel.Warn,
                "js_sched_placer::engine::memory_no_swap",
                "a host is refused every queued job: its agent reports no swap to take what its jobs hold beyond their memory charge",
                [LogField(name="host", value=String(host)), LogField(name="facts", value=facts)],
            )
            engine.remaining.standing.insert(host.copy(), facts^)
        else:
            var shape = engine.hosts.get(host)
            var facts = String("")
            if shape:
                facts = swap_facts(shape.value().capabilities())
            engine.sizes.log.say(
                LogLevel.Info,
                "js_sched_placer::engine::memory_no_swap",
                "a host is no longer refused queued jobs for want of swap",
                [LogField(name="host", value=String(host)), LogField(name="facts", value=facts^)],
            )
            _ = engine.remaining.standing.remove(host)


def _host_term(used: UInt64, in_reading: UInt64, leases: UInt64, saw_jobs: Bool) -> Int64:
    # The host term, signed: what the reading `used` shows beyond what the jobs
    # it saw are predicted to hold (`in_reading`) and the scheduler's other
    # leases `leases`, held to the 64 bits the sum reads; never above 0 when the
    # reading saw no job.
    var signed = Int128(used) - Int128(in_reading) - Int128(leases)
    if not saw_jobs and signed > 0:
        signed = 0
    if signed < Int128(Int64.MIN):
        return Int64.MIN
    if signed > Int128(Int64.MAX):
        return Int64.MAX
    return Int64(signed)


def _memory_term(ahead: Optional[Ahead], booked: UInt64) -> JobCurve:
    # A job's memory term from what its classes say of it: its curve when one of
    # them has a point at its age, else its flat figure, or `booked` while no
    # bounds are known, held for as long as there is.
    if not ahead:
        return JobCurve.held(booked, FOR_LIFE_MS)
    if ahead.value().curve:
        return ahead.value().curve.value().copy()
    return JobCurve.held(ahead.value().flat, FOR_LIFE_MS)


def live_memory(mut engine: Engine, held: LiveJob, age_ms: UInt64, now: FarmTime) -> JobCurve:
    """What a live job `age_ms` old at `now` is predicted to hold from now, in bytes, before its own report raises it (`Engine::live_memory`)."""
    if not held.mean_keys:
        return JobCurve.held(held.memory_bytes, FOR_LIFE_MS)
    var ahead = ahead_of(engine.sizes, held.mean_keys.value(), Resource.Memory, age_ms, now, engine.book.curves)
    return _memory_term(ahead, held.memory_bytes)


def charge_of(mut engine: Engine, host: HostId, limit: UInt64, used: Optional[UInt64], now: FarmTime) -> HostCharge:
    """The memory charge of `host`, of `limit` bytes with `used` read (`Engine::charge_of`)."""
    var here = List[JobId]()
    for i in range(len(engine.book.live)):
        if engine.book.live.value_ref(i).host == host:
            here.append(engine.book.live.key_at(i))
    var read_ms = Optional[UInt64]()
    var reading = memory_reading(engine, host)
    if reading:
        read_ms = Optional[UInt64](reading.value()[0].as_millis())
    var ids = List[JobId]()
    var terms = List[JobTerm]()
    var flat = UInt64(0)
    var seen = UInt64(0)
    var saw_jobs = False
    for job in here:
        var got = engine.book.live.get(job)
        var held = got.take()
        var report = held_now(engine, job, host, now)
        var age = UInt64(0)
        if held.started_ms:
            age = sat_sub(now.as_millis(), held.started_ms.value())
        var curve = live_memory(engine, held, age, now)
        # What the job holds now, which the reading holds too: its report, else
        # its curve now.
        var holds = curve.value_at(0)
        if report:
            holds = report.value()
        var term: JobTerm
        if report:
            term = JobTerm.reported(curve^, report.value())
        else:
            term = JobTerm(curve^)
        if held.started_ms and read_ms and held.started_ms.value() <= read_ms.value():
            seen = sat_add(seen, holds)
            saw_jobs = True
        flat = sat_add(flat, held.memory_bytes)
        ids.append(job.copy())
        terms.append(term^)
    var leases = UInt64(0)
    var view = load_view(engine.sched, worker(host))
    if view:
        var all = sat_add(view.value().predicted_memory_bytes, view.value().vm_memory_bytes)
        leases = sat_sub(all, flat)
    var host_term = Int64(0)
    if used:
        host_term = _host_term(used.value(), seen, leases, saw_jobs)
    # `N` joins `L` in the sum's flat part, held at every offset and never
    # faded; the host term is taken off `L` alone, as the reading holds nothing
    # outside the jobs.
    var nonjob = nonjob_charged(engine, host)
    var sum = HostSum(terms^, sat_add(leases, nonjob), host_term)
    return HostCharge(sum^, ids^, limit, nonjob)


def queued_memory(mut engine: Engine, job: JobRecord, booked: UInt64, now: FarmTime) -> JobCurve:
    """The memory curve a queued `job` of `booked` bytes is charged (`Engine::queued_memory`)."""
    if engine.curves == Curves.Off:
        return JobCurve()
    if not leaves_memory(job):
        return JobCurve.held(booked, FOR_LIFE_MS)
    var keys = job_mean_keys(job)
    var ahead = ahead_of(engine.sizes, keys, Resource.Memory, 0, now, engine.book.curves)
    return _memory_term(ahead, booked)


def memory_start(engine: Engine, host: HostId, walker: Walker, from_ms: UInt64) -> Optional[UInt64]:
    """The first start at or after `from_ms` from which `walker`'s memory curve fits `host` (`Engine::memory_start`)."""
    if refuses_unswapped(engine, host):
        return Optional[UInt64]()
    if not judges_memory(engine, host):
        return Optional[UInt64](from_ms)
    var held = engine.remaining.held.index_of(host)
    if held >= 0:
        return engine.remaining.held.value_ref(held).earliest(walker.memory, from_ms)
    return engine.remaining.charges.value_ref(engine.remaining.charges.index_of(host)).earliest(walker.memory, from_ms)


def begin_memory_walk(mut engine: Engine, hosts: List[HostId], queued: List[JobRecord], now: FarmTime):
    """Starts the memory shadow's walk over `hosts` and the jobs `queued` (`Engine::begin_memory_walk`)."""
    if not shadows_memory(engine):
        return
    var ids = List[JobId]()
    for job in queued:
        _ = set_insert(ids, job.id.copy())
    var since = OrderedMap[JobId, FarmTime]()
    for i in range(len(engine.memory.remaining_since)):
        var job = engine.memory.remaining_since.key_at(i)
        if set_contains(ids, job):
            since.insert(job^, engine.memory.remaining_since.value_at(i))
    engine.memory.remaining_since = since^
    var waiting = OrderedMap[JobId, Queued]()
    for job in queued:
        var key = Optional[Key]()
        var mean = Optional[MeanKeys]()
        if leaves_memory(job):
            key = Optional[Key](key_of(job))
            mean = Optional[MeanKeys](job_mean_keys(job))
        waiting.insert(job.id.copy(), Queued(key^, class_name(job), mean^))
    engine.memory.queued = waiting^
    engine.memory.placed = OrderedMap[JobId, PlacedMemory]()
    var held_to = List[HostId]()
    for host in hosts:
        if engine.room.memory_capacity(host):
            _ = set_insert(held_to, host.copy())
    engine.memory.hosts = held_to^
    begin_remaining_walk(engine, hosts, now)


def _seen_at(mut engine: Engine, host: HostId) -> Int:
    # The index of `host`'s entry of the memory shadow's view, put there when
    # it has none.
    var at = engine.memory.view.hosts.index_of(host)
    if at < 0:
        engine.memory.view.hosts.insert(host.copy(), HostMemoryShadow())
        at = engine.memory.view.hosts.index_of(host)
    return at


def end_memory_walk(mut engine: Engine, offered: List[HostId], now: FarmTime):
    """Ends the memory shadow's walk, with `offered` the hosts it offered (`Engine::end_memory_walk`)."""
    var kept = OrderedMap[HostId, HostMemoryShadow]()
    for i in range(len(engine.memory.view.hosts)):
        var host = engine.memory.view.hosts.key_at(i)
        if set_contains(engine.memory.hosts, host):
            kept.insert(host^, engine.memory.view.hosts.value_at(i))
    engine.memory.view.hosts = kept^
    var walked = engine.memory.hosts.copy()
    for host in walked:
        var charge = engine.remaining.charges.get(host)
        var judged = judges_memory(engine, host)
        var at = _seen_at(engine, host)
        var no_swap = engine.remaining.no_swap.contains(host)
        ref seen = engine.memory.view.hosts.value_mut(at)
        seen.remaining_bytes = Optional[UInt64]()
        seen.judged = Optional[SumView]()
        if charge:
            seen.remaining_bytes = Optional[UInt64](charge.value().peak().total)
            if judged:
                seen.judged = Optional[SumView](charge.value().view())
        seen.no_swap = no_swap
    var unoffered = unoffered_charges(engine, offered, now)
    for entry in unoffered:
        var at = _seen_at(engine, entry[0])
        ref seen = engine.memory.view.hosts.value_mut(at)
        seen.remaining_bytes = Optional[UInt64](entry[1].peak().total)
        seen.judged = Optional[SumView](entry[1].view())


def judge_memory(engine: Engine, walker: Walker, room: List[HostId], capable: List[HostId]) -> Bool:
    """Whether the memory rule would have placed `walker` where the walk did (`Engine::judge_memory`)."""
    for host in room:
        if not set_contains(capable, host):
            continue
        if engine.port_held_on(host, walker.host_ports):
            continue
        if not set_contains(engine.memory.hosts, host):
            continue
        if not engine.room.fits_without_memory(host, walker.booked):
            continue
        if not engine.room.booked_memory_refusal(host, walker.booked):
            continue
        var at = engine.remaining.charges.index_of(host)
        if at >= 0 and engine.remaining.charges.value_ref(at).fits(walker.memory):
            return True
    return False


def memory_decided(mut engine: Engine, walker: Walker, fits: Bool, host: Optional[HostId], now: FarmTime):
    """Keeps the memory rule's answer for `walker` (`Engine::memory_decided`)."""
    if not host:
        if fits and not engine.memory.remaining_since.contains(walker.job):
            engine.memory.remaining_since.insert(walker.job.copy(), now)
        return
    var since = engine.memory.remaining_since.remove(walker.job)
    if not set_contains(engine.memory.hosts, host.value()):
        return
    remaining_decided(engine, walker, host.value(), since, now)


def remaining_decided(mut engine: Engine, walker: Walker, host: HostId, since: Optional[FarmTime], now: FarmTime):
    """Keeps what `walker`'s placement on `host` leaves of its memory (`Engine::remaining_decided`)."""
    var judged = judges_memory(engine, host)
    var over = False
    var at = engine.remaining.charges.index_of(host)
    if at >= 0:
        ref charge = engine.remaining.charges.value_mut(at)
        over = not charge.fits(walker.memory)
        var before = charge.peak().total
        charge.add(walker.job, walker.memory)
        var peak = curve_peak(walker.memory)
        engine.memory.placed.insert(
            walker.job.copy(),
            PlacedMemory(
                peak.value,
                peak.from_ms,
                before,
                charge.peak().total,
                charge.limit(),
                judged,
            ),
        )
    var held_at = engine.remaining.held.index_of(host)
    if held_at >= 0:
        engine.remaining.held.value_mut(held_at).add(walker.job, walker.memory)
    var class_ = String("")
    var queued = engine.memory.queued.get(walker.job)
    if queued:
        class_ = queued.value().class_.copy()
    # The words "remaining maximum" in these lines, and in the metrics' names,
    # predate the memory sum and are kept so that log filters and dashboards
    # keep reading them: what is judged is the job's curve against the host's
    # sum.
    if over:
        engine.memory.view.remaining_later = sat_add(engine.memory.view.remaining_later, 1)
        engine.sizes.log.say(
            LogLevel.Info,
            "js_sched_placer::sizes::profile",
            "placement curves: a job's remaining maximum would not have placed it on its host",
            [
                LogField(name="job", value=String(walker.job.as_str())),
                LogField(name="class", value=class_^),
                LogField(name="host", value=String(host)),
            ],
        )
    elif since:
        var sooner_ms = sat_sub(now.as_millis(), since.value().as_millis())
        engine.memory.view.remaining_sooner = sat_add(engine.memory.view.remaining_sooner, 1)
        engine.memory.view.remaining_sooner_ms = sat_add(engine.memory.view.remaining_sooner_ms, sooner_ms)
        engine.sizes.log.say(
            LogLevel.Info,
            "js_sched_placer::sizes::profile",
            "placement curves: a job's remaining maximum would have placed it sooner",
            [
                LogField(name="job", value=String(walker.job.as_str())),
                LogField(name="class", value=class_^),
                LogField(name="host", value=String(host)),
                LogField(name="sooner_ms", value=String(sooner_ms)),
            ],
        )
    else:
        engine.memory.view.remaining_same = sat_add(engine.memory.view.remaining_same, 1)
