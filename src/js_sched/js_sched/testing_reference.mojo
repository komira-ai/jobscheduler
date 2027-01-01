# =============================================================================
# testing_reference.mojo: a reference placement for placement by load, written
# from the design document and calling nothing in the scheduler.
#
# The port of crates/js-sched/tests/load_reference/mod.rs: the settings
# (`SLACK_PERMILLE`, `TOLERANCE_PPM`, `KEY_SHARE_PPM`, `BALANCE`,
# `UNMEASURED_FLOOR_MILLIS`, `PACK_LIMIT_PERMILLE`, `HORIZON`, `SLOT_WEIGHTS`,
# `FIT_WEIGHTS`), `Host`, `Pack`, `Ask`, `Rank`, `fnv1a`, `tie_hash` and
# `Placer`.
#
# It is a direct, slow reading of the document for flat charges only: each
# action is charged what it asks for in cores (cut to the worker's cores) and no
# memory, at every slot of the horizon, so each sum over slots is the weight of
# the slots times one residual. No worker measures, so every one is charged by
# prediction alone: the sum of the predicted cores of all its leases, each at
# least `UNMEASURED_FLOOR_MILLIS` (within the worker's cores). A host built with
# a lease cap is refused. The pack limit reads what a worker has booked (the
# cores and memory its leases asked for) with the new request added; the binding
# share is the larger of the cores' and the memory's, exact integers, a
# resource the worker has none of counting 0. A worker within the limit comes
# before every worker past it, and workers past it come in order of that share.
# The settings are the document's defaults: slack 10%, score tolerance 1% of
# capacity, key share 25%, balance 1, pack limit 50% (500 thousandths).
#
# Differences from the Rust code:
# - the `u128` figures are `UInt64`: every product the tests reach (memory of
#   at most a few GiB times a million, the weights times a million squared)
#   stays below 2^63, and the signed spare and headroom are `Int`;
# - `Host::new` raises where Rust panics on a lease cap, and `Placer::new` raises
#   where it panics on hosts out of name order;
# - `Ask` holds the candidates as a list of indices; its key is a `WorkKey`
#   copy;
# - the rank is compared field by field by `_rank_less`, the lowest wins, the
#   first of equals as `min_by_key` takes it;
# - `Placer.holds` answers the held worker of an operation by `held_by`, and
#   `hold_count` counts the heads that hold.
# =============================================================================

from std.testing import assert_true

from js_sched.ordered import OrderedMap, set_contains, set_insert
from js_types.sched import OperationId, Resources, WorkKey, WorkerId

# `s_cpu`, in thousandths: planned CPU stops at `C (1 + s_cpu)`.
comptime SLACK_PERMILLE: UInt64 = 100
# The score tolerance, in parts per million of the worker's own capacity.
comptime TOLERANCE_PPM: UInt64 = 10_000
# The share of a worker's cores one key may hold before the score treats the
# worker as concentrated on it, in parts per million.
comptime KEY_SHARE_PPM: UInt64 = 250_000
# `--placement-score-balance`.
comptime BALANCE: UInt64 = 1
# The least a lease is charged on a worker that never sent a reading, in
# millicores.
comptime UNMEASURED_FLOOR_MILLIS: UInt64 = 1_000
# `--placement-pack-limit`: the share of its cores or memory, in thousandths, up
# to which a worker is packed; past it, the least full worker comes first.
comptime PACK_LIMIT_PERMILLE: UInt64 = 500
# The minutes of the horizon `H`.
comptime HORIZON: UInt64 = 30
comptime _PPM: UInt64 = 1_000_000
comptime _FNV_OFFSET: UInt64 = 0xCBF29CE484222325
comptime _FNV_PRIME: UInt64 = 0x00000100000001B3
# The weights of the slots the safety keys read: `w(tau) = H + 1 - tau` for
# `tau` in `0..=H` (31 down to 1) and 1 for the `H+` slot.
comptime SLOT_WEIGHTS: UInt64 = (HORIZON + 1) * (HORIZON + 2) // 2 + 1
# The weights of the slots the fit reads: a flat lease has `L = 1`, so only
# `tau = 0`, of weight `H + 1`.
comptime FIT_WEIGHTS: UInt64 = HORIZON + 1


@fieldwise_init
struct HostLease(Copyable, Movable):
    """A lease of a host: the action key and the cores it was charged when
    placed."""

    var key: WorkKey
    var cpu: UInt64


@fieldwise_init
struct Pack(Copyable, Movable):
    """Where a worker stands against the pack limit with the new lease booked:
    within it, or past it by the share of its binding resource in parts per
    million, rounded up. `Within` is the smaller, so it comes first; among
    `Past`, the smaller share."""

    var within: Bool
    var share: UInt64

    @staticmethod
    def Within() -> Self:
        """Within the limit."""
        return Self(within=True, share=0)

    @staticmethod
    def Past(share: UInt64) -> Self:
        """Past the limit by `share` parts per million."""
        return Self(within=False, share=share)

    def less(self, other: Self) -> Bool:
        """Whether this comes before `other`."""
        if self.within != other.within:
            return self.within
        return self.share < other.share

    def same(self, other: Self) -> Bool:
        """Whether neither comes before the other."""
        return self.within == other.within and self.share == other.share


struct Host(Copyable, Movable):
    """A worker as one placement round finds it."""

    var name: WorkerId
    var capacity: Resources
    # GPUs and VM slots booked by its leases (the axes the load predicate does
    # not sum).
    var booked_gpus: UInt64
    var booked_vms: UInt64
    # One lease holds the node alone.
    var whole: Bool
    # Each lease it holds, as the action key and the cores it was charged when
    # placed.
    var leases: List[HostLease]
    # The memory its leases asked for, in bytes (see `with_booked_memory`).
    var booked_memory: UInt64
    # The cores it is charged: the sum over `leases`, each at least the floor.
    var charged: UInt64

    def __init__(
        out self,
        var name: WorkerId,
        var capacity: Resources,
        booked_gpus: UInt64,
        booked_vms: UInt64,
        whole: Bool,
        var leases: List[HostLease],
    ) raises:
        assert_true(not Bool(capacity.leases), "the reference does not model a lease cap")
        self.name = name^
        self.capacity = capacity^
        self.booked_gpus = booked_gpus
        self.booked_vms = booked_vms
        self.whole = whole
        self.leases = List[HostLease]()
        self.booked_memory = 0
        self.charged = 0
        for lease in leases:
            self.charged += max(lease.cpu, self._floor())
            self.leases.append(lease.copy())

    def with_booked_memory(var self, bytes: UInt64) -> Self:
        """This host with `bytes` of memory booked by its leases: the sum of
        what each asked for. The pack limit reads it; the load rule charges no
        memory."""
        self.booked_memory = bytes
        return self^

    def _booked_cpu(self) -> UInt64:
        """The cores its leases asked for: each lease's charge before the
        floor."""
        var total = UInt64(0)
        for lease in self.leases:
            total += lease.cpu
        return total

    def _pack_with(self, request: Resources, limit_permille: UInt64) -> Pack:
        """Where the host stands against the pack limit with a lease of
        `request` booked."""
        var booked = List[UInt64]()
        var capacity = List[UInt64]()
        booked.append(self._booked_cpu() + request.cpu_millis)
        capacity.append(self.capacity.cpu_millis)
        booked.append(self.booked_memory + request.memory_bytes)
        capacity.append(self.capacity.memory_bytes)
        # A resource of no capacity has share 0: it is never the binding one.
        var within = True
        for i in range(2):
            if capacity[i] > 0 and booked[i] * 1_000 > limit_permille * capacity[i]:
                within = False
        if within:
            return Pack.Within()
        var binding = UInt64(0)
        for i in range(2):
            if capacity[i] > 0:
                var share = (booked[i] * _PPM + capacity[i] - 1) // capacity[i]
                binding = max(binding, share)
        return Pack.Past(binding)

    def _floor(self) -> UInt64:
        """The least a lease is charged here, in millicores."""
        return min(UNMEASURED_FLOOR_MILLIS, self.capacity.cpu_millis)

    def charge_of(self, request: Resources) -> UInt64:
        """The cores a lease of `request` is charged here: what it asks for,
        cut to the worker's cores. This is what the host remembers of it."""
        return min(request.cpu_millis, self.capacity.cpu_millis)

    def owns_whole(self, request: Resources) -> Bool:
        """`request` is an action at the whole host's memory: it runs alone."""
        return (
            request.memory_bytes > 0
            and request.memory_bytes >= self.capacity.memory_bytes
        )

    def left(self) -> UInt64:
        """The cores the host is charged before a new lease: every lease, at
        least the floor."""
        return self.charged

    def new_charge(self, request: Resources) -> UInt64:
        """What `request` adds to `left`: its charge, at least the floor."""
        return max(self.charge_of(request), self._floor())

    def cpu_limit(self) -> UInt64:
        """The most the host is planned to: `C_cpu (1 + s_cpu)`, rounded
        down."""
        return self.capacity.cpu_millis * (1_000 + SLACK_PERMILLE) // 1_000

    def has_room(self, request: Resources) -> Bool:
        """Whether `request` may be placed here but for the load: nothing holds
        the node alone, its GPUs and VM slots are free, the cores and memory are
        ones the worker has, and an action at the whole host's memory finds the
        worker without a lease."""
        return (
            not self.whole
            and request.gpus <= _sat_sub(self.capacity.gpus, self.booked_gpus)
            and request.vms <= _sat_sub(self.capacity.vms, self.booked_vms)
            and request.cpu_millis <= self.capacity.cpu_millis
            and request.memory_bytes <= self.capacity.memory_bytes
            and (not self.owns_whole(request) or len(self.leases) == 0)
        )

    def within_limits(self, request: Resources) -> Bool:
        """Whether the load predicate admits `request`: the cores charged plus
        its own stay within the limit. The memory side is 0 = 0 for a lease
        with no learned cost."""
        return self.left() + self.new_charge(request) <= self.cpu_limit()

    def admits(self, request: Resources) -> Bool:
        """Whether `request` may be placed here under the load rule."""
        return self.has_room(request) and self.within_limits(request)

    def book(mut self, key: WorkKey, request: Resources):
        """Books a lease of `key` and `request` on the host."""
        self.whole = self.whole or self.owns_whole(request)
        self.booked_gpus += request.gpus
        self.booked_vms += request.vms
        self.booked_memory += request.memory_bytes
        var charge = self.charge_of(request)
        self.charged += max(charge, self._floor())
        self.leases.append(HostLease(key.copy(), charge))


def _sat_sub(a: UInt64, b: UInt64) -> UInt64:
    if a < b:
        return 0
    return a - b


@fieldwise_init
struct Ask(Copyable, Movable):
    """One queued request, as a round meets it."""

    var operation: OperationId
    var key: WorkKey
    var resources: Resources
    # A number shared by every request that runs on the same set of workers
    # (platform and kind): one head holds one worker per pool.
    var pool: Int
    # The workers (indices into the round's hosts) it may use at all: live,
    # serving, not cordoned, satisfying its platform, and not one its earlier
    # runs ended on while another could take it.
    var candidates: List[Int]


@fieldwise_init
struct Rank(Copyable, Movable):
    """The key a candidate is ranked by; lower is better, compared field by
    field. The third key of the document (a worker in fallback) is left out: it
    is the same for every host."""

    # 1: the weighted overshoot past 100% of the cores, beyond the tolerance.
    var slack: UInt64
    # 2: a memory miss would not fit. Always false here: a lease with no
    # learned cost charges no memory.
    var memory_unsafe: Bool
    # The pack limit, between keys 2 and 3: within it before past it, past it
    # the least full first.
    var pack: Pack
    # 4: the lease's key would take more than its share of the worker's cores.
    var concentrated: Bool
    # 5: the leftover of the binding resource squared, and the stranded
    # resource.
    var fit: UInt64
    # Tie-break 1: fewer leases no reading covers (every lease of a worker that
    # sent no reading).
    var uncovered: Int
    # Tie-break 2: the larger worker (compared reversed).
    var larger: UInt64
    # Tie-break 3: the larger headroom over the next five minutes (compared
    # reversed).
    var headroom: Int
    # Tie-break 4: the hash of lease and worker.
    var hash: UInt64
    # Tie-break 5.
    var name: WorkerId


def _then(decided: Int, differs: Bool, less: Bool) -> Int:
    """The verdict of a comparison so far (0 undecided, 1 before, 2 not before),
    after the field whose figures `differs` and, if they do, whether `a`'s is
    `less`: the first field that differs decides."""
    if decided != 0:
        return decided
    return Int(differs) * (2 - Int(less))


def _rank_less(a: Rank, b: Rank) -> Bool:
    """Whether `a` ranks before `b`: the fields in order, the first that differs
    decides."""
    var d = _then(0, a.slack != b.slack, a.slack < b.slack)
    d = _then(d, a.memory_unsafe != b.memory_unsafe, not a.memory_unsafe)
    d = _then(d, not a.pack.same(b.pack), a.pack.less(b.pack))
    d = _then(d, a.concentrated != b.concentrated, not a.concentrated)
    d = _then(d, a.fit != b.fit, a.fit < b.fit)
    d = _then(d, a.uncovered != b.uncovered, a.uncovered < b.uncovered)
    d = _then(d, a.larger != b.larger, a.larger > b.larger)
    d = _then(d, a.headroom != b.headroom, a.headroom > b.headroom)
    d = _then(d, a.hash != b.hash, a.hash < b.hash)
    return d == 1 or (d == 0 and a.name < b.name)


@fieldwise_init
struct Residual(Copyable, Movable):
    """The leftover and the overshoot of a capacity, in parts per million."""

    var leftover: UInt64
    var over: UInt64


def residual(capacity: UInt64, load: UInt64, new: UInt64) -> Residual:
    """The leftover `x` and the overshoot `o`, in parts per million of
    `capacity`, of `capacity - load - new`: floor division, one of the two is 0,
    a capacity of 0 counts as 1."""
    var cap = max(capacity, UInt64(1))
    var spare = Int(cap) - Int(load) - Int(new)
    var magnitude = spare
    if spare < 0:
        magnitude = -spare
    var ppm = UInt64(magnitude) * _PPM // cap
    if spare >= 0:
        return Residual(ppm, 0)
    return Residual(0, ppm)


def fnv1a(bytes: List[UInt8]) -> UInt64:
    """The 64-bit FNV-1a hash of `bytes`."""
    var hash = _FNV_OFFSET
    for byte in bytes:
        hash = hash ^ UInt64(byte)
        hash = hash * _FNV_PRIME
    return hash


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def tie_hash(term: UInt64, seq: UInt64, worker: WorkerId) -> UInt64:
    """The last tie-break: FNV-1a of the lease id's `term-seq` text and the
    worker id, each preceded by its length as a `u32` in little-endian bytes."""
    var lease = String(term) + "-" + String(seq)
    var parts = List[List[UInt8]]()
    parts.append(bytes_of(lease))
    parts.append(bytes_of(worker.as_str()))
    var out = List[UInt8]()
    for part in parts:
        var n = UInt32(len(part))
        out.append(UInt8(n & 0xFF))
        out.append(UInt8((n >> 8) & 0xFF))
        out.append(UInt8((n >> 16) & 0xFF))
        out.append(UInt8((n >> 24) & 0xFF))
        for b in part:
            out.append(b)
    return fnv1a(out)


def _share_less(a_num: UInt64, a_den: UInt64, b_num: UInt64, b_den: UInt64) -> Bool:
    """`a / b` against `c / d` for positive denominators: whether the first is
    the smaller."""
    return a_num * b_den < b_num * a_den


struct Placer(Movable):
    """One placement round of the load rule over `hosts`, a request at a time in
    queue order."""

    var hosts: List[Host]
    var term: UInt64
    var next_seq: UInt64
    # Workers held for a blocked head, by index: no later request is placed
    # there.
    var reserved: List[Int]
    # The pools that have a head holding a worker this round.
    var held_pools: List[Int]
    # The worker each head holds this round.
    var holds: OrderedMap[OperationId, WorkerId]
    # The pack limit in thousandths: `PACK_LIMIT_PERMILLE` unless a test that is
    # about another key moves it out of the way with `with_pack_limit`.
    var pack_limit_permille: UInt64

    def __init__(
        out self, var hosts: List[Host], term: UInt64, next_seq: UInt64
    ) raises:
        """A round over `hosts`, which must be in name order, handing out lease
        numbers from `next_seq` of `term`. Nothing is carried from the round
        before: a hold is picked again every round."""
        for i in range(1, len(hosts)):
            assert_true(hosts[i - 1].name < hosts[i].name, "hosts are in name order")
        self.hosts = hosts^
        self.term = term
        self.next_seq = next_seq
        self.reserved = List[Int]()
        self.held_pools = List[Int]()
        self.holds = OrderedMap[OperationId, WorkerId]()
        self.pack_limit_permille = PACK_LIMIT_PERMILLE

    def with_pack_limit(var self, permille: UInt64) -> Self:
        """This round with the pack limit at `permille` thousandths. The fleet
        simulations never call it; a test of another key uses it to keep the
        pack limit out of the way (a limit past every share the test reaches
        puts every worker within it)."""
        self.pack_limit_permille = permille
        return self^

    def held_by(self, operation: OperationId) -> Optional[WorkerId]:
        """The worker the head `operation` holds now."""
        return self.holds.get(operation)

    def hold_count(self) -> Int:
        """How many heads hold a worker now."""
        return len(self.holds)

    def _roomy(self, ask: Ask) -> List[Int]:
        """The candidates of `ask` that no head holds and that have room for it
        but for the load."""
        var out = List[Int]()
        for i in ask.candidates:
            if not set_contains(self.reserved, i) and self.hosts[i].has_room(
                ask.resources
            ):
                out.append(i)
        return out^

    def fits(self, ask: Ask) -> Bool:
        """Whether some worker takes `ask` now, without placing it."""
        var roomy = self._roomy(ask)
        for i in roomy:
            if self.hosts[i].within_limits(ask.resources):
                return True
        return False

    def kept_off_overcharged(self, ask: Ask) -> Bool:
        """Whether some worker that has room for `ask` is charged past its
        limit already: the load keeps the request off it though nothing else
        does."""
        var roomy = self._roomy(ask)
        for i in roomy:
            ref h = self.hosts[i]
            if h.left() > h.cpu_limit() and not h.within_limits(ask.resources):
                return True
        return False

    def place(mut self, ask: Ask) -> Optional[Int]:
        """Places `ask`: the worker the load rule chooses, booked, or empty if
        none admits it; and a request that has room somewhere but for the load,
        the first of its pool, holds the worker with the smallest binding
        ratio."""
        var roomy = self._roomy(ask)
        var admitted = List[Int]()
        for i in roomy:
            if self.hosts[i].within_limits(ask.resources):
                admitted.append(i)
        var lease_seq = self.next_seq
        var chosen = self._choose(ask, admitted, lease_seq)
        if not chosen:
            if len(roomy) > 0 and not set_contains(self.held_pools, ask.pool):
                self._hold(ask)
            return Optional[Int]()
        self.hosts[chosen.value()].book(ask.key, ask.resources)
        self.next_seq += 1
        return chosen

    def _choose(self, ask: Ask, admitted: List[Int], seq: UInt64) -> Optional[Int]:
        """The worker among `admitted` the request goes to. A worker the request
        would own whole is not scored: the score ranks those that stay shared,
        one of them is taken as it is, and when every worker would be owned
        whole the first by name is taken (each is empty)."""
        var shared = List[Int]()
        for i in admitted:
            if not self.hosts[i].owns_whole(ask.resources):
                shared.append(i)
        if len(shared) == 0:
            var best = Optional[Int]()
            for i in admitted:
                if not best or self.hosts[i].name < self.hosts[best.value()].name:
                    best = Optional[Int](i)
            return best
        if len(shared) == 1:
            return Optional[Int](shared[0])
        var best = shared[0]
        var best_rank = self._rank(self.hosts[best], ask, seq)
        for k in range(1, len(shared)):
            var rank = self._rank(self.hosts[shared[k]], ask, seq)
            if _rank_less(rank, best_rank):
                best = shared[k]
                best_rank = rank^
        return Optional[Int](best)

    def _rank(self, host: Host, ask: Ask, seq: UInt64) -> Rank:
        var left = host.left()
        var new = host.new_charge(ask.resources)
        var cpu = residual(host.capacity.cpu_millis, left, new)
        # Memory: nothing is charged, so the leftover is all of it.
        var memory = residual(host.capacity.memory_bytes, 0, 0)
        var lo = min(cpu.leftover, memory.leftover)
        var hi = max(cpu.leftover, memory.leftover)
        var same_key = UInt64(0)
        for lease in host.leases:
            if lease.key == ask.key:
                same_key += lease.cpu
        var p_bar = host.charge_of(ask.resources)
        var over = UInt64(0)
        if cpu.over > TOLERANCE_PPM:
            over = cpu.over - TOLERANCE_PPM
        return Rank(
            slack=SLOT_WEIGHTS * over,
            memory_unsafe=False,
            pack=host._pack_with(ask.resources, self.pack_limit_permille),
            concentrated=(same_key + p_bar) * _PPM
            > KEY_SHARE_PPM * host.capacity.cpu_millis,
            fit=FIT_WEIGHTS * (2 * lo * lo + BALANCE * (hi - lo) * (hi - lo)),
            uncovered=len(host.leases),
            larger=host.capacity.cpu_millis,
            headroom=Int(host.capacity.cpu_millis) - Int(left),
            hash=tie_hash(self.term, seq, host.name),
            name=host.name.copy(),
        )

    def _hold(mut self, ask: Ask):
        """A blocked head holds, of the workers it could run on but for the load
        that no head holds and that it would not own whole, the one it would
        leave the least full (its binding ratio, the cores charged with its own
        over the worker's cores), the first by name among equals. Nothing is
        kept from the last round: the pick is made again every round. (The
        scheduler ranks by the time the head could start first; no lease of the
        simulated worlds has an end, so no worker has a start time and the
        binding ratio decides alone.)"""
        var pick = -1
        var pick_num = UInt64(0)
        var pick_den = UInt64(1)
        var roomy = self._roomy(ask)
        for i in roomy:
            if not self.hosts[i].owns_whole(ask.resources):
                var num = self.hosts[i].left() + self.hosts[i].new_charge(ask.resources)
                var den = self.hosts[i].capacity.cpu_millis
                # The ratio of a worker with no cores is 0, as is the memory side's.
                if den == 0:
                    num = 0
                    den = 1
                # The first of equals is kept, and the candidates are in name order.
                if pick < 0 or _share_less(num, den, pick_num, pick_den):
                    pick = i
                    pick_num = num
                    pick_den = den
        if pick >= 0:
            _ = set_insert(self.reserved, pick)
            _ = set_insert(self.held_pools, ask.pool)
            self.holds.insert(ask.operation, self.hosts[pick].name.copy())
