# =============================================================================
# refusal_book.mojo: why a host was not given a queued job: what the walk books
# of the scheduler's refusals, what a pass says of them and what it tells the
# metrics.
#
# The port of crates/js-sched-placer/src/refusals.rs, all but the two methods
# that read the scheduler or the engine's clock: `Book`, `Tally`, `DownTally`,
# `NoSwapTally`, `Refused` (`is_empty`, `no_swap`, `count`, `latest`,
# `announce`, `announce_terms`), `summary`, `no_swap_detail`, `joined`,
# `figures`, `TERMS_EVERY_MS`, `PROVIDER_DOWN`, `MEMORY_NO_SWAP` and
# `SAID_KINDS`; and the bodies of `Engine.book_refusals`, `book_refusal`,
# `book_provider_down`, `book_no_swap`, `forget_terms_said` and `take_refused`
# as methods of `Book`.
#
# After each placement round of the walk the engine takes the refusals of that
# round, which are those of the one job just offered, and books each: logged at
# debug level with the job, the host, the kind and the figures, and kept per
# host and kind with how many there were and the figures of the latest. The
# pass says, at debug level, once per host, why the host was not filled, counts
# each refusal by kind in the server's metrics (`PassMetrics.refused`) and
# says at info level one line whatever the number of hosts. A host refused as
# `memory-curve` or `cpu-curve` also gets an info line of its own, at most once
# in `TERMS_EVERY_MS` of farm time per host and kind. A host refused for a
# mount provider down there that a job names is booked as `provider-down`, and
# a host whose memory the walk judges but whose agent reported no swap as
# `memory-no-swap`.
#
# Differences from Rust:
#
#   - `Book.book_refusals` takes the `Refusals` the engine took from its
#     scheduler (`take_refusals`) as an argument; `Book.take` takes the engine's
#     time (`take_refused`). The log is the `PlaceLog` the caller gives, under
#     the target `js_placer::refusals`; a `tracing` field written `%x` is the
#     text of `x`, a `&str` field is quoted.
#   - `PassMetrics` is a generic parameter of `announce`; its durations and
#     reasons are `UInt64` and `String`.
#   - The key `(WorkerId, RefusalKind)` of `said` and `(HostId, RefusalKind)` of
#     `due` are the structs `SaidKey` and `DueKey`; a map `BTreeMap<RefusalKind,
#     ..>` is an `OrderedMap`; a `BTreeSet<String>` of provider names is a sorted
#     `List[String]`.
#   - A `Latest` (job, refusal) is a struct; `Refused.latest` answers it. Rust's
#     method `Refused.no_swap(host)` is `no_swap_of`, since `no_swap` is the
#     field.
#   - `figures` writes the `correction` signed with `+` or `-`, and divides the
#     correction by the unit's scale truncating towards zero, as `i128` does.
#   - Public here: Mojo has no crate privacy.
# =============================================================================

from js_sched import Refusal, RefusalKind
from js_sched.refusal import Refusals
from js_sched.ordered import OrderedMap, set_insert
from js_types import HostId, JobId
from js_types.sched import FarmTime, WorkerId

from .log import LogField, LogLevel, PlaceLog, quoted
from .map import host_id
from .pass_sinks import PassMetrics

# The reason a host refused a queued job for a mount provider down there that the
# job names, as the pass's line and the metrics spell it.
comptime PROVIDER_DOWN: String = "provider-down"

# The reason a host whose memory the walk judges refused a queued job because its
# agent reported no swap behind its jobs' memory charge, as the pass's line and
# the metrics spell it.
comptime MEMORY_NO_SWAP: String = "memory-no-swap"

# The least farm time, in milliseconds, between two info lines of one host's
# `memory-curve` figures, or of its `cpu-curve` figures: a pass says them for a
# host refused as that kind when no pass has said them for it in this long.
comptime TERMS_EVERY_MS: UInt64 = 60_000

# The target of the lines of this module.
comptime _TARGET: String = "js_placer::refusals"

# The scale of a figure in MiB.
comptime _MIB: UInt64 = 1 << 20


def said_kinds() -> List[RefusalKind]:
    """The kinds whose refusals of a host get an info line of their own, at most
    once in `TERMS_EVERY_MS` per host and kind."""
    var out = List[RefusalKind]()
    out.append(RefusalKind.CpuCurve)
    out.append(RefusalKind.MemoryCurve)
    return out^


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    var sum = a + b
    if sum < a:
        return UInt64.MAX
    return sum


@fieldwise_init
struct Tally(Copyable, Movable, Equatable):
    """How often a host refused for one kind in a walk, and the latest of
    them."""

    var count: UInt64
    """How many refusals."""
    var job: JobId
    """The job of the latest."""
    var latest: Refusal
    """The figures of the latest."""

    def __eq__(self, other: Self) -> Bool:
        return self.count == other.count and self.job == other.job and self.latest == other.latest

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Latest(Copyable, Movable, Equatable):
    """The latest refusal of a host for a kind: its job and its figures."""

    var job: JobId
    """The job refused."""
    var refusal: Refusal
    """The figures of the refusal."""

    def __eq__(self, other: Self) -> Bool:
        return self.job == other.job and self.refusal == other.refusal

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct DownTally(Copyable, Movable, Equatable):
    """How often a host refused jobs for a provider down, the latest job and the
    providers down there that it named (a sorted set)."""

    var count: UInt64
    """How many refusals."""
    var job: JobId
    """The latest job."""
    var named: List[String]
    """The providers down there that it named."""

    def __eq__(self, other: Self) -> Bool:
        if self.count != other.count or self.job != other.job or len(self.named) != len(other.named):
            return False
        for i in range(len(self.named)):
            if self.named[i] != other.named[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct NoSwapTally(Copyable, Movable, Equatable):
    """How often a host refused for want of swap (`MEMORY_NO_SWAP`), the latest
    job and the swap facts its agent stated."""

    var count: UInt64
    """How many refusals."""
    var job: JobId
    """The latest job."""
    var facts: String
    """The swap facts its agent stated."""

    def __eq__(self, other: Self) -> Bool:
        return self.count == other.count and self.job == other.job and self.facts == other.facts

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct WorkerKind(Copyable, Movable, Equatable):
    """A worker and the kind it refused a job for."""

    var worker: WorkerId
    """The worker."""
    var kind: RefusalKind
    """The kind of its refusal."""

    def __eq__(self, other: Self) -> Bool:
        return self.worker == other.worker and self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct SaidKey(Copyable, Movable, Comparable):
    """A worker and a kind whose figures a pass said: the key of
    `Book.said`."""

    var worker: WorkerId
    """The worker."""
    var kind: RefusalKind
    """The kind said."""

    def __eq__(self, other: Self) -> Bool:
        return self.worker == other.worker and self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self.worker != other.worker:
            return self.worker < other.worker
        return self.kind < other.kind

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)


@fieldwise_init
struct DueKey(Copyable, Movable, Comparable):
    """A host and a kind whose latest refusal a pass says at info: an element of
    `Refused.due`."""

    var host: HostId
    """The host."""
    var kind: RefusalKind
    """The kind."""

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self.host != other.host:
            return self.host < other.host
        return self.kind < other.kind

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)


def _kinds_eq(a: OrderedMap[RefusalKind, Tally], b: OrderedMap[RefusalKind, Tally]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a.key_at(i) != b.key_at(i) or a.value_at(i) != b.value_at(i):
            return False
    return True


struct Book(Copyable, Movable):
    """The refusals of a walk, per host and kind, until the pass takes them."""

    var hosts: OrderedMap[WorkerId, OrderedMap[RefusalKind, Tally]]
    """Per worker, per kind: the refusals and the latest one."""
    var down: OrderedMap[HostId, DownTally]
    """The hosts refused jobs for a provider down (`PROVIDER_DOWN`)."""
    var no_swap: OrderedMap[HostId, NoSwapTally]
    """The hosts refused jobs for want of swap (`MEMORY_NO_SWAP`)."""
    var dropped: UInt64
    """Refusals the scheduler's buffer could not keep."""
    var said: OrderedMap[SaidKey, FarmTime]
    """When a pass last said each host's `memory-curve` and `cpu-curve` figures
    at info: kept across passes, so they are said at most once in
    `TERMS_EVERY_MS`."""

    def __init__(out self):
        """An empty book."""
        self.hosts = OrderedMap[WorkerId, OrderedMap[RefusalKind, Tally]]()
        self.down = OrderedMap[HostId, DownTally]()
        self.no_swap = OrderedMap[HostId, NoSwapTally]()
        self.dropped = 0
        self.said = OrderedMap[SaidKey, FarmTime]()

    def book_refusals(mut self, log: PlaceLog, job: JobId, taken: Refusals) -> List[WorkerKind]:
        """Books the refusals of the round just run for `job`, which the
        scheduler's `take_refusals` gave as `taken`: logs each and adds it to
        the book. Answers the worker and kind of each, for the shadow of the
        curve mode to judge the round by."""
        self.dropped = _sat_add(self.dropped, taken.dropped)
        var kinds = List[WorkerKind]()
        for kept in taken.kept:
            kinds.append(WorkerKind(kept.worker.copy(), kept.refusal.kind))
            self.book_refusal(log, job, kept.worker.copy(), kept.refusal)
        return kinds^

    def book_refusal(mut self, log: PlaceLog, job: JobId, var worker: WorkerId, refusal: Refusal):
        """Logs that `worker` refused `job` for `refusal` and adds it to the
        book."""
        _say_refused(log, job, worker.as_str(), String(refusal.kind.as_str()), figures(refusal))
        var at = self.hosts.index_of(worker)
        if at < 0:
            self.hosts.insert(worker.copy(), OrderedMap[RefusalKind, Tally]())
            at = self.hosts.index_of(worker)
        var kinds_at = self.hosts.value_ref(at).index_of(refusal.kind)
        if kinds_at < 0:
            self.hosts.value_mut(at).insert(refusal.kind, Tally(0, job.copy(), refusal))
            kinds_at = self.hosts.value_ref(at).index_of(refusal.kind)
        ref kinds = self.hosts.value_mut(at)
        ref tally = kinds.value_mut(kinds_at)
        tally.count = _sat_add(tally.count, 1)
        tally.job = job.copy()
        tally.latest = refusal

    def book_provider_down(mut self, log: PlaceLog, job: JobId, host: HostId, var named: List[String]):
        """Logs that `host` was refused `job` because the providers `named`,
        which the job names, are down there, and adds it to the book."""
        _say_refused(log, job, String(host), PROVIDER_DOWN, joined(named) + " down on the host")
        var count = UInt64(0)
        var had = self.down.get(host)
        if had:
            count = had.value().count
        self.down.insert(host.copy(), DownTally(_sat_add(count, 1), job.copy(), named^))

    def book_no_swap(mut self, log: PlaceLog, job: JobId, host: HostId, var facts: String):
        """Logs that `host` was refused `job` because its agent last said no
        swap takes what its jobs hold beyond their memory charge, `facts` being
        the swap facts it stated, and adds it to the book."""
        _say_refused(log, job, String(host), MEMORY_NO_SWAP, no_swap_detail(facts))
        var count = UInt64(0)
        var had = self.no_swap.get(host)
        if had:
            count = had.value().count
        self.no_swap.insert(host.copy(), NoSwapTally(_sat_add(count, 1), job.copy(), facts^))

    def forget_terms_said(mut self, worker: WorkerId):
        """Forgets when `worker`'s `memory-curve` and `cpu-curve` figures were
        last said: its host is gone, and a host that comes back under its name
        has them said at its first refusal."""
        var kept = OrderedMap[SaidKey, FarmTime]()
        for i in range(len(self.said)):
            var key = self.said.key_at(i)
            if key.worker != worker:
                kept.insert(key^, self.said.value_at(i))
        self.said = kept^

    def take(mut self, now: FarmTime) -> Refused:
        """The refusals the walks since the last call booked, emptying the book,
        with the hosts refused as `memory-curve` or `cpu-curve` whose figures are
        due at info at the engine's time `now` (`TERMS_EVERY_MS`)."""
        var due = List[SaidKey]()
        for kind in said_kinds():
            for i in range(len(self.hosts)):
                var worker = self.hosts.key_at(i)
                if not self.hosts.value_ref(i).contains(kind):
                    continue
                var last = self.said.get(SaidKey(worker.copy(), kind))
                var is_due = True
                if last:
                    var since = UInt64(0)
                    if now.as_millis() > last.value().as_millis():
                        since = now.as_millis() - last.value().as_millis()
                    is_due = since >= TERMS_EVERY_MS
                if is_due:
                    due.append(SaidKey(worker^, kind))
        for key in due:
            self.said.insert(key.copy(), now)
        var out = Refused()
        # Every worker of the engine is a host's (`map.worker`), so each name is a
        # host id; one that is not is left out.
        for key in due:
            try:
                _ = set_insert(out.due, DueKey(host_id(key.worker), key.kind))
            except:
                pass
        for i in range(len(self.hosts)):
            try:
                out.hosts.insert(host_id(self.hosts.key_at(i)), self.hosts.value_at(i))
            except:
                pass
        out.down = self.down.copy()
        out.no_swap = self.no_swap.copy()
        out.dropped = self.dropped
        self.hosts = OrderedMap[WorkerId, OrderedMap[RefusalKind, Tally]]()
        self.down = OrderedMap[HostId, DownTally]()
        self.no_swap = OrderedMap[HostId, NoSwapTally]()
        self.dropped = 0
        return out^


struct Refused(Copyable, Movable, Equatable):
    """What the book held when the pass took it."""

    var hosts: OrderedMap[HostId, OrderedMap[RefusalKind, Tally]]
    """Per host, per kind: the refusals and the latest one's job and figures."""
    var down: OrderedMap[HostId, DownTally]
    """Per host: the refusals for a provider down (`PROVIDER_DOWN`), the latest
    one's job and the providers down there that it named."""
    var no_swap: OrderedMap[HostId, NoSwapTally]
    """Per host: the refusals for want of swap (`MEMORY_NO_SWAP`), the latest
    one's job and the swap facts the host's agent stated."""
    var dropped: UInt64
    """Refusals the scheduler's buffer could not keep."""
    var due: List[DueKey]
    """The hosts and kinds (`said_kinds`) whose latest refusal this pass says at
    info: a sorted set."""

    def __init__(out self):
        """Nothing refused (the Rust `Default`)."""
        self.hosts = OrderedMap[HostId, OrderedMap[RefusalKind, Tally]]()
        self.down = OrderedMap[HostId, DownTally]()
        self.no_swap = OrderedMap[HostId, NoSwapTally]()
        self.dropped = 0
        self.due = List[DueKey]()

    def is_empty(self) -> Bool:
        """Whether no host refused a job."""
        return len(self.hosts) == 0 and len(self.down) == 0 and len(self.no_swap) == 0 and self.dropped == 0

    def no_swap_of(self, host: HostId) -> Optional[NoSwapTally]:
        """The refusals counted for `host` for want of swap (`MEMORY_NO_SWAP`),
        with the latest one's job and the swap facts the host's agent stated."""
        return self.no_swap.get(host)

    def count(self, host: HostId, kind: RefusalKind) -> UInt64:
        """The refusals counted for `host` and `kind`."""
        var kinds = self.hosts.get(host)
        if kinds:
            var tally = kinds.value().get(kind)
            if tally:
                return tally.value().count
        return 0

    def latest(self, host: HostId, kind: RefusalKind) -> Optional[Latest]:
        """The job and figures of the latest refusal of `host` for `kind`."""
        var kinds = self.hosts.get(host)
        if kinds:
            var tally = kinds.value().get(kind)
            if tally:
                var found = tally.value().copy()
                return Optional[Latest](Latest(found.job.copy(), found.latest.copy()))
        return Optional[Latest]()

    def announce[M: PassMetrics](self, log: PlaceLog, metrics: M):
        """Tells `metrics` each refusal by host and kind, logs one debug line per
        host (its count for each kind, with the job and the figures of the latest
        refusal of that kind, and last its count for a provider down, with the
        latest job and the providers down there that it named, then its count for
        want of swap, with the latest job and the swap facts its agent stated),
        then one info line for each host whose `memory-curve` or `cpu-curve`
        figures are due (`TERMS_EVERY_MS`, `announce_terms`), and then, when any
        host refused, one info line for the whole pass (`summary`): how many hosts
        refused, the count of each reason over them, and each host's count of each
        reason."""
        var hosts = List[HostId]()
        for key in self.hosts.keys():
            _ = set_insert(hosts, key.copy())
        for key in self.down.keys():
            _ = set_insert(hosts, key.copy())
        for key in self.no_swap.keys():
            _ = set_insert(hosts, key.copy())
        var tallies = List[HostCounts]()
        for host in hosts:
            var said = List[String]()
            var counts = List[ReasonCount]()
            var by_kind = self.hosts.get(host)
            if by_kind:
                var kinds = by_kind.take()
                for i in range(len(kinds)):
                    var kind = kinds.key_at(i)
                    var tally = kinds.value_at(i)
                    for _ in range(Int(tally.count)):
                        metrics.refused(host.copy(), String(kind.as_str()))
                    var latest = figures(tally.latest)
                    said.append(
                        String(kind.as_str()) + " x" + String(tally.count) + " (latest job " + String(tally.job)
                        + ": " + latest + ")"
                    )
                    counts.append(ReasonCount(String(kind.as_str()), tally.count))
            var down = self.down.get(host)
            if down:
                var found = down.take()
                for _ in range(Int(found.count)):
                    metrics.refused(host.copy(), PROVIDER_DOWN)
                said.append(
                    PROVIDER_DOWN + " x" + String(found.count) + " (latest job " + String(found.job) + ": "
                    + joined(found.named) + " down on the host)"
                )
                counts.append(ReasonCount(PROVIDER_DOWN, found.count))
            var no_swap = self.no_swap.get(host)
            if no_swap:
                var found = no_swap.take()
                for _ in range(Int(found.count)):
                    metrics.refused(host.copy(), MEMORY_NO_SWAP)
                said.append(
                    MEMORY_NO_SWAP + " x" + String(found.count) + " (latest job " + String(found.job) + ": "
                    + no_swap_detail(found.facts) + ")"
                )
                counts.append(ReasonCount(MEMORY_NO_SWAP, found.count))
            var fields = List[LogField]()
            fields.append(LogField("host", String(host)))
            fields.append(LogField("refusals", _join(said, "; ")))
            log.say(LogLevel.Debug, _TARGET, "a host refused queued jobs in this pass", fields)
            tallies.append(HostCounts(host.copy(), counts^))
        self.announce_terms(log)
        var told = summary(tallies)
        if told:
            var line = told.take()
            var fields = List[LogField]()
            fields.append(LogField("hosts", String(line.hosts)))
            fields.append(LogField("reasons", line.reasons))
            fields.append(LogField("refusals", line.refusals))
            log.say(LogLevel.Info, _TARGET, "queued jobs were refused in this pass", fields)
        if self.dropped > 0:
            var fields = List[LogField]()
            fields.append(LogField("dropped", String(self.dropped)))
            log.say(
                LogLevel.Warn,
                _TARGET,
                "refusals the scheduler could not keep were counted and not logged",
                fields,
            )

    def announce_terms(self, log: PlaceLog):
        """Logs at info, for each host and kind of `said_kinds` due
        (`TERMS_EVERY_MS`), how many jobs the host refused as that kind in the
        pass and the latest one's figures (`counted + new > limit`, with the
        offset of the sum that failed and the readings' correction there)."""
        for i in range(len(self.hosts)):
            var host = self.hosts.key_at(i)
            var kinds = self.hosts.value_at(i)
            for kind in said_kinds():
                if not _contains_due(self.due, DueKey(host.copy(), kind)):
                    continue
                var found = kinds.get(kind)
                if not found:
                    continue
                var tally = found.take()
                var fields = List[LogField]()
                fields.append(LogField("host", String(host)))
                fields.append(LogField("refused", String(tally.count)))
                fields.append(LogField("job", String(tally.job)))
                fields.append(LogField("detail", figures(tally.latest)))
                if kind == RefusalKind.MemoryCurve:
                    log.say(
                        LogLevel.Info,
                        _TARGET,
                        "a host refused queued jobs as memory-curve; what filled its memory sum",
                        fields,
                    )
                else:
                    log.say(
                        LogLevel.Info,
                        _TARGET,
                        "a host refused queued jobs as cpu-curve; what filled its CPU sum",
                        fields,
                    )

    def __eq__(self, other: Self) -> Bool:
        if (
            len(self.hosts) != len(other.hosts)
            or len(self.down) != len(other.down)
            or len(self.no_swap) != len(other.no_swap)
            or self.dropped != other.dropped
            or len(self.due) != len(other.due)
        ):
            return False
        for i in range(len(self.hosts)):
            if self.hosts.key_at(i) != other.hosts.key_at(i):
                return False
            if not _kinds_eq(self.hosts.value_at(i), other.hosts.value_at(i)):
                return False
        for i in range(len(self.down)):
            if self.down.key_at(i) != other.down.key_at(i) or self.down.value_at(i) != other.down.value_at(i):
                return False
        for i in range(len(self.no_swap)):
            if self.no_swap.key_at(i) != other.no_swap.key_at(i):
                return False
            if self.no_swap.value_at(i) != other.no_swap.value_at(i):
                return False
        for i in range(len(self.due)):
            if self.due[i] != other.due[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _contains_due(due: List[DueKey], key: DueKey) -> Bool:
    for item in due:
        if item == key:
            return True
    return False


def _say_refused(log: PlaceLog, job: JobId, host: String, reason: String, detail: String):
    var fields = List[LogField]()
    fields.append(LogField("job", String(job)))
    fields.append(LogField("host", host))
    fields.append(LogField("reason", quoted(reason)))
    fields.append(LogField("detail", detail))
    log.say(LogLevel.Debug, _TARGET, "a host refused a queued job", fields)


def _join(items: List[String], separator: String) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += separator
        out += items[i]
    return out^


@fieldwise_init
struct ReasonCount(Copyable, Movable, Equatable):
    """A reason and how many refusals a host had for it."""

    var reason: String
    """The reason's name."""
    var count: UInt64
    """The refusals."""

    def __eq__(self, other: Self) -> Bool:
        return self.reason == other.reason and self.count == other.count

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct HostCounts(Copyable, Movable):
    """A host that refused, with its count of each reason in the order its debug
    line says them."""

    var host: HostId
    """The host."""
    var counts: List[ReasonCount]
    """Its count of each reason."""


@fieldwise_init
struct Summary(Copyable, Movable, Equatable):
    """The parts of the pass's info line (`summary`)."""

    var hosts: Int
    """How many hosts refused."""
    var reasons: String
    """The count of each reason over every host (`cpu x3, provider-down x1`)."""
    var refusals: String
    """Each host's counts (`a: cpu x2; b: cpu x1, provider-down x1`)."""

    def __eq__(self, other: Self) -> Bool:
        return self.hosts == other.hosts and self.reasons == other.reasons and self.refusals == other.refusals

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def summary(tallies: List[HostCounts]) -> Optional[Summary]:
    """The pass's info line of `tallies` (each host that refused, with its count
    of each reason in the order its debug line says them): the number of hosts;
    the count of each reason over every host, by the reason's name (`cpu x3,
    provider-down x1`); and each host's counts, by host (`a: cpu x2; b: cpu x1,
    provider-down x1`). Nothing when no host refused."""
    if len(tallies) == 0:
        return Optional[Summary]()
    var reasons = OrderedMap[String, UInt64]()
    var hosts = List[String]()
    for tally in tallies:
        var said = List[String]()
        for item in tally.counts:
            var total = UInt64(0)
            var had = reasons.get(item.reason)
            if had:
                total = had.value()
            reasons.insert(item.reason.copy(), _sat_add(total, item.count))
            said.append(item.reason + " x" + String(item.count))
        hosts.append(String(tally.host) + ": " + _join(said, ", "))
    var told = List[String]()
    for i in range(len(reasons)):
        told.append(reasons.key_at(i) + " x" + String(reasons.value_at(i)))
    return Optional[Summary](Summary(len(tallies), _join(told, ", "), _join(hosts, "; ")))


def no_swap_detail(facts: String) -> String:
    """What a `memory-no-swap` refusal says of a host whose agent stated the swap
    facts `facts`."""
    return (
        "not schedulable for memory: its agent reported no swap to take what its jobs hold beyond their charge ("
        + facts
        + ")"
    )


def joined(named: List[String]) -> String:
    """The names `named`, in order, joined by `, `."""
    return _join(named, ", ")


def figures(refusal: Refusal) -> String:
    """The figures of a refusal: `counted + new > limit`, with the unit of its
    kind; for CPU, the load the host's fresh reading measured, or that it had
    none and was charged by bookings; for `cpu-curve` and `memory-curve`, after
    them, the offset `s` in seconds, to the millisecond, at which the sum was
    largest over the first point of the job's curve that did not fit, and the
    readings' correction in the sum there, signed, in the figures' unit
    (`s=40.250s correction=-6000m`): `counted` is the sum at `s`, `new` the job's
    figure at the point."""
    var unit = String("m")
    var scale = UInt64(1)
    var kind = refusal.kind
    if kind == RefusalKind.Cpu or kind == RefusalKind.CpuCurve:
        unit = String("m")
    elif (
        kind == RefusalKind.PredictedMemory
        or kind == RefusalKind.BookedMemory
        or kind == RefusalKind.MemoryCurve
    ):
        unit = String("MiB")
        scale = _MIB
    elif kind == RefusalKind.ColdCap:
        unit = String("cold")
    else:
        unit = String(" files")
    var text = (
        "counted " + String(refusal.counted // scale) + unit + " + new " + String(refusal.new // scale) + unit
        + " > limit " + String(refusal.limit // scale) + unit
    )
    if kind == RefusalKind.Cpu:
        if refusal.measured_cpu_millis:
            text += " (measured " + String(refusal.measured_cpu_millis.value()) + "m)"
        else:
            text += " (no fresh load reading: charged by bookings)"
    if (kind == RefusalKind.CpuCurve or kind == RefusalKind.MemoryCurve) and refusal.terms:
        var terms = refusal.terms.value()
        var secs = terms.offset_ms // 1_000
        var millis = terms.offset_ms % 1_000
        var padded = String(millis)
        while padded.byte_length() < 3:
            var joined = "0" + padded
            padded = joined^
        var negative = terms.correction < 0
        var magnitude = UInt128(terms.correction) if not negative else UInt128(-terms.correction)
        var shown = magnitude // UInt128(scale)
        var sign = String("-") if negative and shown != 0 else String("+")
        text += " s=" + String(secs) + "." + padded + "s correction=" + sign + String(shown) + unit
    return text^
