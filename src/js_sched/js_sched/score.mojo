# =============================================================================
# score.mojo: where a lease goes among the workers the admission predicate
# passed: the facts the score reads, its settings, and the key it ranks by.
#
# The port of the scoring half of crates/js-sched/src/load.rs
# (`docs/design/placement-by-load.md`, Scoring). The score ranks only the
# workers the predicate passed. It is handed no worker the predicate refused,
# so it cannot admit anything and cannot move the fault bound. It compares the
# new lease's charge with each candidate's predicted load, slot by slot, and
# prefers the worker the lease fits most tightly, as long as that worker's
# bookings stay within the pack limit (50% of its capacity by default) with the
# lease. When no candidate stays within it, the lease goes to the candidate
# whose bookings are the smallest share of its capacity. Two keys come before
# the pack limit: overshoot of the capacity (key 1) and room for a memory miss
# (key 2). It is integer arithmetic only, so a replay ranks the same way every
# time. Time is in logical minutes; nothing here reads a clock.
#
# Everything the score needs about costs and load comes through one seam, the
# trait `PredictedLoad`. The scorer that walks the candidates (`Scorer`) and
# the model placement builds (`SlotLoad`) are in `scorer`.
#
# How this implementation reads the design (four points, as the Rust module
# reads them, and the tests pin each):
#
# - The slots `tau` in `0..H` are inclusive of `H`: 31 minute slots (minutes 0
#   to 30, with `H = 30`) plus the `H+` slot make 32 (`SLOTS`), 64 evaluations
#   per candidate (`EVALUATIONS_PER_WORKER`).
# - The lease id in the tie-break hash is its `term-seq` text (`1-2`, the form
#   on the root wire), not the text `js_types.sched.LeaseId` writes (`1.2`).
# - A capacity of 0 is taken as 1, so no residual divides by zero.
# - After the hash, a final tie-break on the worker id makes the order total:
#   two candidates are never equal, whatever the hash.
#
# Departures from Rust, of form only: the Rust enums `FitShape`, `Pack` and
# `DecidedBy` are structs with `comptime` members (`Pack.past(n)`,
# `DecidedBy.key(n)` and `DecidedBy.tie_break(n)` for the variants that carry a
# number); `ScoreConfig::new` answers an `Optional`; a field of `ScoreKey` is
# `_name` beside its accessor `name()`, as a Mojo struct cannot give a field and
# a method one name, and the two `Reverse` fields hold their values as they are
# and compare the other way. `Pack::of`, `ScoreKey::same_primary_keys`,
# `weight`, `residual`, `tie_hash` and `fnv1a`, private in Rust, are public here: Mojo has no crate privacy.
# `fnv1a` takes its parts as strings, hashing their bytes.
# =============================================================================

from js_sched.admission.config import LoadConfig
from js_sched.load import (
    Charge,
    DEFAULT_PACK_LIMIT_PERMILLE,
    HORIZON,
    H_PLUS,
    MAX_BALANCE,
    MAX_PACK_LIMIT_PERMILLE,
    SLOTS,
)
from js_types.sched import LeaseId, WorkerId

# The slots at the start that the third tie-break looks at: the next five
# minutes.
comptime NEAR_SLOTS: Int = 5

# Evaluations one scored worker costs: every slot, for CPU and for memory.
comptime EVALUATIONS_PER_WORKER: UInt64 = UInt64(2 * SLOTS)

# A million parts: residuals are in parts per million of the worker's own
# capacity.
comptime PPM: UInt128 = 1_000_000

# Memory miss factor for a warm key, 13/10 (the memory target `k_m`).
comptime WARM_MEMORY_MISS_NUM: UInt128 = 13
comptime WARM_MEMORY_MISS_DEN: UInt128 = 10

# Memory miss factor for a cold key, 163/100.
comptime COLD_MEMORY_MISS_NUM: UInt128 = 163
comptime COLD_MEMORY_MISS_DEN: UInt128 = 100


@fieldwise_init
struct LeaseFacts(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What the score needs to know about the lease being placed."""

    # The lease, hashed into the last tie-break.
    var lease: LeaseId
    # Whether its action key is cold (no learned cost). A cold key's memory is
    # held to the larger miss factor.
    var cold: Bool
    # Whether the lease is a rerun up the memory ladder (`LeaseCost.retry`).
    # Its memory is held to the larger miss factor too: the last run missed.
    var retry: Bool

    def __eq__(self, other: Self) -> Bool:
        return self.lease == other.lease and self.cold == other.cold and self.retry == other.retry

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct HostFacts(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What the score needs to know about one candidate worker, besides its
    curves."""

    # `C_cpu`: the worker's CPU capacity in millicores (100%, not the cap).
    var cpu_capacity_millis: UInt64
    # `C_mem`: the worker's memory capacity in bytes.
    var memory_capacity_bytes: UInt64
    # `L`: the leading minutes at least half of the key's runs reached
    # (`life_minutes` of `js_sizing`) when the lease is charged by a curve,
    # else 1. It is the attempt's value, the same on every candidate, including
    # fallback hosts. Clamped to `1..=HORIZON` by the score.
    var fit_minutes: UInt8
    # The worker is in fallback: no measurement, or a stale signal, or a kind
    # of node that reports none.
    var fallback: Bool
    # The measured CPU (the whole host's) exceeds the predicted sum of the
    # worker's covered leases (`M > P_c`).
    var measured_above_predicted: Bool
    # The worker's leases (covered and uncovered) of the new lease's action
    # key, summed as the key's flat cost `p_bar`, in millicores.
    var same_key_millis: UInt64
    # The new lease's own `p_bar`, in millicores.
    var new_key_millis: UInt64
    # How many of the worker's leases are uncovered by its last measurement.
    var uncovered_leases: UInt32
    # What the worker has booked with the new lease's booking added: CPU in
    # millicores, memory in bytes. The pack limit compares it with the
    # capacity.
    var booked_with_lease: Charge

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu_capacity_millis == other.cpu_capacity_millis
            and self.memory_capacity_bytes == other.memory_capacity_bytes
            and self.fit_minutes == other.fit_minutes
            and self.fallback == other.fallback
            and self.measured_above_predicted == other.measured_above_predicted
            and self.same_key_millis == other.same_key_millis
            and self.new_key_millis == other.new_key_millis
            and self.uncovered_leases == other.uncovered_leases
            and self.booked_with_lease == other.booked_with_lease
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait PredictedLoad:
    """The one seam the score reads costs and load through. The admission
    predicate provides it from the cost records of the worker's leases
    (`SlotLoad`); tests provide a fake.

    A slot is `0..=HORIZON` for that many minutes from now, or `H_PLUS`."""

    def lease(self) -> LeaseFacts:
        """The lease being placed."""
        ...

    def load(self, worker: WorkerId, slot: Int) -> Charge:
        """The predicate's left side at `slot` for `worker` without the new
        lease: its predicted CPU `Lc` and memory `Lm` load."""
        ...

    def charge(self, worker: WorkerId, slot: Int) -> Charge:
        """The new lease's charge at `slot` on `worker`, exactly as the
        predicate charges it: its curve, or the flat charge at every slot for a
        lease charged flat there."""
        ...

    def host(self, worker: WorkerId) -> HostFacts:
        """The scalars of `worker`."""
        ...


@fieldwise_init
struct FitShape(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How key 5, the fit, is computed. Keys 1 to 4, the pack limit and the
    tie-breaks are the same in every shape; only the fit changes, so a harness
    can run every shape through one code path. Placement always uses
    `FitShape.Squared`; the other shapes are for comparing rankers in
    simulations."""

    var _v: UInt8

    # The weighted sum of `2 * min^2 + b * (max - min)^2` over the lease's `L`
    # minutes. The default.
    comptime Squared = FitShape(_v=0)
    # The same sum without the squares: `2 * min + b * (max - min)`, a
    # weighted sum of the residuals themselves.
    comptime Linear = FitShape(_v=1)
    # The squared fit with both the new lease's charge and the host's load
    # replaced, at each of the `L` fit slots, by their mean over those slots
    # (`area / L`, floor division): the fit of a lease and a host that were
    # charged flat.
    comptime Flat = FitShape(_v=2)

    @staticmethod
    def default() -> Self:
        """`FitShape.Squared`."""
        return Self.Squared

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the shape's name."""
        if self == Self.Squared:
            writer.write("Squared")
        elif self == Self.Linear:
            writer.write("Linear")
        else:
            writer.write("Flat")


@fieldwise_init
struct ScoreConfig(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The flags of the score."""

    var _balance: UInt32
    var _slack_tol_ppm: UInt64
    var _key_share_ppm: UInt64
    var _pack_limit_permille: UInt32
    var _fit: FitShape

    @staticmethod
    def new(balance: UInt32, slack_tol_ppm: UInt64, key_share_ppm: UInt64) -> Optional[Self]:
        """`--placement-score-balance` `balance` (0 to `MAX_BALANCE`),
        `--placement-score-slack-tol-ppm` and `--placement-key-share` in parts
        per million, with the default pack limit
        (`DEFAULT_PACK_LIMIT_PERMILLE`). Empty when `balance` is above the
        range."""
        if balance > MAX_BALANCE:
            return Optional[Self]()
        return Optional[Self](
            Self(
                _balance=balance,
                _slack_tol_ppm=slack_tol_ppm,
                _key_share_ppm=key_share_ppm,
                _pack_limit_permille=DEFAULT_PACK_LIMIT_PERMILLE,
                _fit=FitShape.Squared,
            )
        )

    @staticmethod
    def default() -> Self:
        """Balance 1, tolerance 1% of capacity, key share 25%, pack limit 50%
        of capacity."""
        return Self(
            _balance=1,
            _slack_tol_ppm=10_000,
            _key_share_ppm=250_000,
            _pack_limit_permille=DEFAULT_PACK_LIMIT_PERMILLE,
            _fit=FitShape.Squared,
        )

    @staticmethod
    def of(cfg: LoadConfig) -> Self:
        """The score flags of `cfg`, each brought into its range."""
        return Self(
            _balance=min(cfg.score_balance, MAX_BALANCE),
            _slack_tol_ppm=cfg.score_slack_tol_ppm,
            _key_share_ppm=UInt64(min(cfg.key_share_percent, UInt32(100))) * 10_000,
            _pack_limit_permille=min(cfg.pack_limit_permille, MAX_PACK_LIMIT_PERMILLE),
            _fit=FitShape.Squared,
        )

    def with_pack_limit(self, permille: UInt32) -> Self:
        """This config with `--placement-pack-limit` at `permille` thousandths
        of a worker's capacity, brought down to `MAX_PACK_LIMIT_PERMILLE`."""
        var out = self
        out._pack_limit_permille = min(permille, MAX_PACK_LIMIT_PERMILLE)
        return out

    def pack_limit_permille(self) -> UInt32:
        """The pack limit, in thousandths of a worker's capacity."""
        return self._pack_limit_permille

    def with_fit(self, fit: FitShape) -> Self:
        """This config with the fit computed as `fit`. Placement never calls
        it: it scores with the default, `FitShape.Squared`."""
        var out = self
        out._fit = fit
        return out

    def fit(self) -> FitShape:
        """How the fit is computed."""
        return self._fit

    def __eq__(self, other: Self) -> Bool:
        return (
            self._balance == other._balance
            and self._slack_tol_ppm == other._slack_tol_ppm
            and self._key_share_ppm == other._key_share_ppm
            and self._pack_limit_permille == other._pack_limit_permille
            and self._fit == other._fit
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _ppm_share(booked: UInt64, capacity: UInt64) -> UInt128:
    """`booked` in parts per million of `capacity`, rounded up; 0 for a
    capacity of 0."""
    if capacity == 0:
        return 0
    var p = UInt128(booked) * PPM
    var d = UInt128(capacity)
    var q = p // d
    if p % d != 0:
        q += 1
    return q


@fieldwise_init
struct Pack(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """Where a worker stands against the pack limit with the new lease booked;
    the smaller is the better. The score compares it after key 2 and before key
    3. A worker within the limit comes before every worker past it, and workers
    past it come in the order of their booked share: the least full first."""

    var _past: Bool
    # For a worker past the limit, the larger of its CPU and memory shares, in
    # parts per million of its capacity, rounded up; 0 within it.
    var _share: UInt64

    # The worker's bookings with the lease stay at or under the limit in CPU
    # and in memory: the fit (key 5) packs it.
    comptime Within = Pack(_past=False, _share=0)

    @staticmethod
    def past(share: UInt64) -> Self:
        """The worker's bookings with the lease pass the limit in CPU or in
        memory; it holds `share`, the larger of the two shares, in parts per
        million of its capacity, rounded up."""
        return Self(_past=True, _share=share)

    @staticmethod
    def of(booked: Charge, cpu: UInt64, memory: UInt64, limit_permille: UInt32) -> Self:
        """Where a worker of CPU capacity `cpu` millicores and memory capacity
        `memory` bytes, with `booked` booked (the new lease included), stands
        against `limit_permille`. A resource the worker has none of is one it
        cannot fill: its share is 0."""
        var binding = max(
            _ppm_share(booked.cpu_millis, cpu), _ppm_share(booked.memory_bytes, memory)
        )
        if binding * 1000 <= UInt128(limit_permille) * PPM:
            return Self.Within
        if binding > UInt128(UInt64.MAX):
            return Self.past(UInt64.MAX)
        return Self.past(UInt64(binding))

    def _cmp(self, other: Self) -> Int:
        if self._past != other._past:
            return 1 if self._past else -1
        if self._share < other._share:
            return -1
        if self._share > other._share:
            return 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._cmp(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self._cmp(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self._cmp(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._cmp(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._cmp(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._cmp(other) >= 0

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Within` or `Past(<share>)`."""
        if self._past:
            writer.write("Past(", self._share, ")")
        else:
            writer.write("Within")


@fieldwise_init
struct DecidedBy(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """Which rule told the chosen worker from the next best. The rules order as
    Rust's enum does: every key, then the pack limit, then every tie-break,
    then `Only`; keys and tie-breaks by their number."""

    var _kind: UInt8
    var _n: UInt8

    # Keys 1 and 2 were equal and the pack limit told the two apart: one was
    # within it and the other past it, or both were past it with different
    # booked shares.
    comptime PackLimit = DecidedBy(_kind=1, _n=0)
    # There was one candidate.
    comptime Only = DecidedBy(_kind=3, _n=0)

    @staticmethod
    def key(n: UInt8) -> Self:
        """Key 1 to 5 (`n`): the first key on which the two differed."""
        return Self(_kind=0, _n=n)

    @staticmethod
    def tie_break(n: UInt8) -> Self:
        """Tie-break 1 to 5 (`n`): keys 1 to 5 and the pack limit were equal
        and this was the first tie-break on which the two differed. 1 is fewer
        uncovered leases, 2 the larger CPU capacity, 3 the larger headroom over
        the next five minutes, 4 the hash of lease and worker, 5 the worker
        id."""
        return Self(_kind=2, _n=n)

    def _cmp(self, other: Self) -> Int:
        if self._kind != other._kind:
            return -1 if self._kind < other._kind else 1
        if self._n != other._n:
            return -1 if self._n < other._n else 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._cmp(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self._cmp(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self._cmp(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._cmp(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._cmp(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._cmp(other) >= 0

    def write_to(self, mut writer: Some[Writer]):
        """Writes the rule as Rust's `Debug` does: `Key(1)`, `PackLimit`,
        `TieBreak(3)` or `Only`."""
        if self._kind == 0:
            writer.write("Key(", self._n, ")")
        elif self._kind == 1:
            writer.write("PackLimit")
        elif self._kind == 2:
            writer.write("TieBreak(", self._n, ")")
        else:
            writer.write("Only")


def _cmp_u128(a: UInt128, b: UInt128) -> Int:
    if a < b:
        return -1
    if a > b:
        return 1
    return 0


def _cmp_bool(a: Bool, b: Bool) -> Int:
    """`False` before `True`."""
    if a == b:
        return 0
    return 1 if a else -1


@fieldwise_init
struct ScoreKey(Copyable, Movable, Equatable, Comparable):
    """The ordering of one worker for one lease; lower is better, compared
    field by field in the order they are declared."""

    var _slack: UInt128
    var _memory_unsafe: Bool
    var _pack: Pack
    var _distrusted: Bool
    var _concentrated: Bool
    var _fit: UInt128
    var _uncovered: UInt32
    # Compared the other way: the larger capacity first.
    var _cpu_capacity_millis: UInt64
    # Compared the other way: the larger headroom first.
    var _near_headroom_millis: Int128
    var _hash: UInt64
    var _worker: WorkerId

    def slack(self) -> UInt128:
        """Key 1: the weighted overshoot beyond 100% plus the tolerance, over
        every slot."""
        return self._slack

    def memory_unsafe(self) -> Bool:
        """Key 2: a memory miss would not fit at some slot."""
        return self._memory_unsafe

    def pack(self) -> Pack:
        """The pack limit, between keys 2 and 3: where the worker stands
        against it with the lease booked."""
        return self._pack

    def distrusted(self) -> Bool:
        """Key 3: the worker is in fallback or measured (the whole host) above
        the predictions of its covered leases."""
        return self._distrusted

    def concentrated(self) -> Bool:
        """Key 4: the lease's key would exceed its share of the worker."""
        return self._concentrated

    def fit(self) -> UInt128:
        """Key 5: the fit, in the shape the scorer's config names."""
        return self._fit

    def uncovered(self) -> UInt32:
        """Tie-break 1: the worker's leases not covered by its last
        measurement."""
        return self._uncovered

    def cpu_capacity_millis(self) -> UInt64:
        """Tie-break 2: the worker's CPU capacity in millicores (larger
        wins)."""
        return self._cpu_capacity_millis

    def near_headroom_millis(self) -> Int128:
        """Tie-break 3: the smallest CPU headroom over the next five minutes
        (larger wins)."""
        return self._near_headroom_millis

    def hash(self) -> UInt64:
        """Tie-break 4: the hash of lease and worker (smaller wins)."""
        return self._hash

    def worker(self) -> WorkerId:
        """Tie-break 5: the worker."""
        return self._worker.copy()

    def decided_by(self, other: Self) -> DecidedBy:
        """The first rule, in the order keys 1 and 2, the pack limit, keys 3 to
        5, then the tie-breaks, on which `self` and `other` differ. Two keys of
        different workers always differ in the last."""
        if self._slack != other._slack:
            return DecidedBy.key(1)
        elif self._memory_unsafe != other._memory_unsafe:
            return DecidedBy.key(2)
        elif self._pack != other._pack:
            return DecidedBy.PackLimit
        elif self._distrusted != other._distrusted:
            return DecidedBy.key(3)
        elif self._concentrated != other._concentrated:
            return DecidedBy.key(4)
        elif self._fit != other._fit:
            return DecidedBy.key(5)
        elif self._uncovered != other._uncovered:
            return DecidedBy.tie_break(1)
        elif self._cpu_capacity_millis != other._cpu_capacity_millis:
            return DecidedBy.tie_break(2)
        elif self._near_headroom_millis != other._near_headroom_millis:
            return DecidedBy.tie_break(3)
        elif self._hash != other._hash:
            return DecidedBy.tie_break(4)
        return DecidedBy.tie_break(5)

    def same_primary_keys(self, other: Self) -> Bool:
        """Whether keys 1 to 5 and the pack limit are equal: only the
        tie-breaks tell the two apart."""
        return (
            self._slack == other._slack
            and self._memory_unsafe == other._memory_unsafe
            and self._pack == other._pack
            and self._distrusted == other._distrusted
            and self._concentrated == other._concentrated
            and self._fit == other._fit
        )

    def _cmp(self, other: Self) -> Int:
        """-1, 0 or 1, field by field."""
        var c = _cmp_u128(self._slack, other._slack)
        if c != 0:
            return c
        c = _cmp_bool(self._memory_unsafe, other._memory_unsafe)
        if c != 0:
            return c
        c = self._pack._cmp(other._pack)
        if c != 0:
            return c
        c = _cmp_bool(self._distrusted, other._distrusted)
        if c != 0:
            return c
        c = _cmp_bool(self._concentrated, other._concentrated)
        if c != 0:
            return c
        c = _cmp_u128(self._fit, other._fit)
        if c != 0:
            return c
        if self._uncovered != other._uncovered:
            return -1 if self._uncovered < other._uncovered else 1
        if self._cpu_capacity_millis != other._cpu_capacity_millis:
            return -1 if self._cpu_capacity_millis > other._cpu_capacity_millis else 1
        if self._near_headroom_millis != other._near_headroom_millis:
            return -1 if self._near_headroom_millis > other._near_headroom_millis else 1
        if self._hash != other._hash:
            return -1 if self._hash < other._hash else 1
        if not (self._worker == other._worker):
            return -1 if self._worker < other._worker else 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._cmp(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self._cmp(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self._cmp(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._cmp(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._cmp(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._cmp(other) >= 0


def weight(slot: Int) -> UInt128:
    """The weight of `slot`: 31 for minute 0 down to 1 for minute 30, and 1
    for `H+`."""
    if slot == H_PLUS:
        return 1
    return UInt128(HORIZON + 1 - slot)


def residual(t: UInt64, load: UInt64, new: UInt64) -> Tuple[UInt128, UInt128]:
    """`(x, o)` for a resource of capacity `t` carrying `load` and `new`: the
    leftover `x` and the overshoot `o` in parts per million of `t`, rounded
    down. One of them is 0. A capacity of 0 is taken as 1, so nothing divides
    by zero."""
    var cap = UInt128(max(t, UInt64(1)))
    var used = UInt128(load) + UInt128(new)
    if used <= cap:
        return ((cap - used) * PPM // cap, UInt128(0))
    return (UInt128(0), (used - cap) * PPM // cap)


def fnv1a(parts: List[String]) -> UInt64:
    """FNV-1a over the bytes of each part preceded by its length as a 32-bit
    count in little-endian bytes, so that `("ab", "c")` and `("a", "bc")`
    differ. Not a seeded hasher: the figure is the same in every process."""
    var hash: UInt64 = 0xCBF29CE484222325
    for i in range(len(parts)):
        var bytes = parts[i].as_bytes()
        var n = len(bytes)
        # The length, saturating at the largest 32-bit count, as Rust's does.
        var length = UInt32(min(n, 0xFFFF_FFFF))
        for k in range(4):
            hash ^= UInt64((length >> UInt32(8 * k)) & 0xFF)
            hash = hash * 0x100000001B3
        for j in range(n):
            hash ^= UInt64(bytes[j])
            hash = hash * 0x100000001B3
    return hash


def tie_hash(lease: LeaseId, worker: WorkerId) -> UInt64:
    """The 64-bit FNV-1a hash of `len(lease) as u32 LE, lease, len(worker) as
    u32 LE, worker`, where `lease` is the lease's `term-seq` text (`1-2`). That
    is deliberately not the text `js_types.sched.LeaseId` writes (`1.2`): every
    implementation of the tie-break hashes this text, and the pinned vectors in
    the tests fix it."""
    var parts = List[String]()
    parts.append(String(lease.term, "-", lease.seq))
    parts.append(worker.as_str())
    return fnv1a(parts)
