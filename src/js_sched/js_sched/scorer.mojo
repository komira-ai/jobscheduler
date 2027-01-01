# =============================================================================
# scorer.mojo: the scorer that ranks the workers the admission predicate
# passed, and the model of their predicted load placement hands it.
#
# The port of `Scorer`, `SlotHost` and `SlotLoad` of
# crates/js-sched/src/load.rs. The key the scorer ranks by, its settings and
# the facts it reads are in `score`.
#
# Departures from Rust, of form only:
#
# - Rust's `choose` and `choose_among` take the candidates as a slice of ids or
#   of references to them and answer with a reference; here both take a
#   `List[WorkerId]` and answer with a copy. `choose_explained` answers an
#   `Explained`, where Rust answers a pair.
# - `SlotLoad` keeps its hosts in a list sorted by worker and searched by
#   bisection (`SlotLoad.insert`), where Rust has a `BTreeMap` it fills in
#   place. A worker it holds no figures for stops the program, as Rust's
#   index into the map panics: placement builds the model from the very
#   candidates it scores.
# - `SlotHost` and `SlotLoad`, crate-private in Rust, are public here: Mojo
#   has no crate privacy. `SlotLoad` is `Sized`, so a caller can see it holds
#   one entry per worker, as the length of Rust's map says.
# - `Scorer.key` reads the fields of `ScoreConfig` that have no accessor
#   (balance, tolerance, key share), as Rust reads them in the same module.
# - `Admission::scorer` of src/admission.rs is not a method of `Admission`
#   here: `ScoreConfig.of` reads `LoadConfig`, so `admission` importing the
#   score would import itself. `scorer_of(cfg)` is the same expression,
#   `Scorer.new(ScoreConfig.of(cfg))`; the scheduler calls it with the
#   admission's `cfg`.
# =============================================================================

from std.os import abort

from js_sched.admission.config import LoadConfig
from js_sched.load import Charge, Choice, HORIZON, SLOTS
from js_sched.score import (
    COLD_MEMORY_MISS_DEN,
    COLD_MEMORY_MISS_NUM,
    DecidedBy,
    EVALUATIONS_PER_WORKER,
    FitShape,
    HostFacts,
    LeaseFacts,
    NEAR_SLOTS,
    PPM,
    Pack,
    PredictedLoad,
    ScoreConfig,
    ScoreKey,
    WARM_MEMORY_MISS_DEN,
    WARM_MEMORY_MISS_NUM,
    residual,
    tie_hash,
    weight,
)
from js_types.sched import Resources, WorkerId


def _ceil_div(p: UInt128, d: UInt128) -> UInt128:
    var q = p // d
    if p % d != 0:
        q += 1
    return q


def _sat_sub(a: UInt128, b: UInt128) -> UInt128:
    if a > b:
        return a - b
    return 0


@fieldwise_init
struct Explained(Copyable, Movable, Equatable):
    """The worker `Scorer.choose_explained` chose, and the rule that decided."""

    var worker: WorkerId
    var by: DecidedBy

    def __eq__(self, other: Self) -> Bool:
        return self.worker == other.worker and self.by == other.by

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct _Ranked(Copyable, Movable):
    """The best key among the candidates (its worker is the key's), and the
    next best."""

    var best: ScoreKey
    var runner_up: Optional[ScoreKey]


@fieldwise_init
struct Scorer(Copyable, Movable):
    """Ranks the workers the predicate passed."""

    var _config: ScoreConfig
    var _evaluations: UInt64

    @staticmethod
    def new(config: ScoreConfig) -> Self:
        """A scorer with `config`."""
        return Self(_config=config, _evaluations=0)

    @staticmethod
    def default() -> Self:
        """A scorer with the default config."""
        return Self.new(ScoreConfig.default())

    def evaluations(self) -> UInt64:
        """How many slot-resource evaluations this scorer has made."""
        return self._evaluations

    def choose[M: PredictedLoad](mut self, model: M, candidates: List[WorkerId]) -> Optional[WorkerId]:
        """The worker among `candidates` the lease goes to; empty for no
        candidate. One candidate is taken and nothing is scored. `candidates`
        are workers that passed the predicate; the score never adds one."""
        var choice = self.choose_among(model, candidates)
        if not choice:
            return Optional[WorkerId]()
        return Optional[WorkerId](choice.value().worker.copy())

    def choose_among[M: PredictedLoad](mut self, model: M, candidates: List[WorkerId]) -> Optional[Choice]:
        """As `choose`, with how the choice was made."""
        if len(candidates) == 1:
            return Optional[Choice](
                Choice(
                    worker=candidates[0].copy(),
                    scored=False,
                    slack_used=False,
                    distrusted=False,
                    concentrated=False,
                    tie_break=False,
                )
            )
        var ranked = self._rank(model, candidates)
        if not ranked:
            return Optional[Choice]()
        ref r = ranked.value()
        var tie_break = Bool(r.runner_up) and r.runner_up.value().same_primary_keys(r.best)
        return Optional[Choice](
            Choice(
                worker=r.best.worker(),
                scored=True,
                slack_used=r.best.slack() > 0,
                distrusted=r.best.distrusted(),
                concentrated=r.best.concentrated(),
                tie_break=tie_break,
            )
        )

    def choose_explained[M: PredictedLoad](mut self, model: M, candidates: List[WorkerId]) -> Optional[Explained]:
        """As `choose`, with the rule that decided: the first key (or
        tie-break) on which the chosen worker differs from the next best, or
        `DecidedBy.Only` for a single candidate, which is taken and not scored.
        The worker is the one `choose` returns for the same inputs."""
        if len(candidates) == 1:
            return Optional[Explained](Explained(worker=candidates[0].copy(), by=DecidedBy.Only))
        var ranked = self._rank(model, candidates)
        if not ranked:
            return Optional[Explained]()
        ref r = ranked.value()
        var by = DecidedBy.Only
        if r.runner_up:
            by = r.best.decided_by(r.runner_up.value())
        return Optional[Explained](Explained(worker=r.best.worker(), by=by))

    def _rank[M: PredictedLoad](mut self, model: M, candidates: List[WorkerId]) -> Optional[_Ranked]:
        """The best key among two or more `candidates`, and the next best
        key; empty for none."""
        var best = Optional[ScoreKey]()
        var runner_up = Optional[ScoreKey]()
        for i in range(len(candidates)):
            var key = self.key(model, candidates[i])
            if best and key >= best.value():
                if not runner_up or key < runner_up.value():
                    runner_up = Optional[ScoreKey](key^)
            else:
                runner_up = best^
                best = Optional[ScoreKey](key^)
        if not best:
            return Optional[_Ranked]()
        return Optional[_Ranked](_Ranked(best=best.take(), runner_up=runner_up^))

    def key[M: PredictedLoad](mut self, model: M, worker: WorkerId) -> ScoreKey:
        """The key of `worker` for the lease of `model`."""
        var lease = model.lease()
        var host = model.host(worker)
        var tc = host.cpu_capacity_millis
        var tm = host.memory_capacity_bytes
        var fit_slots = min(max(Int(host.fit_minutes), 1), HORIZON)
        var num = WARM_MEMORY_MISS_NUM
        var den = WARM_MEMORY_MISS_DEN
        if lease.cold or lease.retry:
            num = COLD_MEMORY_MISS_NUM
            den = COLD_MEMORY_MISS_DEN
        var tol = UInt128(self._config._slack_tol_ppm)
        var balance = UInt128(self._config._balance)
        var shape = self._config.fit()

        var slack = UInt128(0)
        var memory_unsafe = False
        var fit = UInt128(0)
        # The sums over the fit slots of the load and the new lease's charge:
        # CPU load, memory load, CPU charge, memory charge (for the `Flat`
        # shape).
        var area_lc = UInt128(0)
        var area_lm = UInt128(0)
        var area_nc = UInt128(0)
        var area_nm = UInt128(0)
        var near = Int128.MAX
        for slot in range(SLOTS):
            var load = model.load(worker, slot)
            var new = model.charge(worker, slot)
            var rc = residual(tc, load.cpu_millis, new.cpu_millis)
            var rm = residual(tm, load.memory_bytes, new.memory_bytes)
            var xc = rc[0]
            var xm = rm[0]
            var w = weight(slot)
            slack += w * (_sat_sub(rc[1], tol) + _sat_sub(rm[1], tol))
            var padded = UInt128(load.memory_bytes) + _ceil_div(UInt128(new.memory_bytes) * num, den)
            if padded > UInt128(tm):
                memory_unsafe = True
            if slot < fit_slots:
                var lo = min(xc, xm)
                var hi = max(xc, xm)
                if shape == FitShape.Linear:
                    fit += w * (2 * lo + balance * (hi - lo))
                else:
                    fit += w * (2 * lo * lo + balance * (hi - lo) * (hi - lo))
                area_lc += UInt128(load.cpu_millis)
                area_lm += UInt128(load.memory_bytes)
                area_nc += UInt128(new.cpu_millis)
                area_nm += UInt128(new.memory_bytes)
            if slot < NEAR_SLOTS:
                near = min(near, Int128(tc) - Int128(load.cpu_millis))
        if shape == FitShape.Flat:
            # `p_bar = area / L` at every fit slot, for the load and for the
            # new lease.
            var xc = residual(tc, _mean(area_lc, fit_slots), _mean(area_nc, fit_slots))[0]
            var xm = residual(tm, _mean(area_lm, fit_slots), _mean(area_nm, fit_slots))[0]
            var lo = min(xc, xm)
            var hi = max(xc, xm)
            var per_slot = 2 * lo * lo + balance * (hi - lo) * (hi - lo)
            var weights = UInt128(0)
            for slot in range(fit_slots):
                weights += weight(slot)
            fit = weights * per_slot
        self._evaluations += EVALUATIONS_PER_WORKER

        var same_key = UInt128(host.same_key_millis) + UInt128(host.new_key_millis)
        return ScoreKey(
            _slack=slack,
            _memory_unsafe=memory_unsafe,
            _pack=Pack.of(host.booked_with_lease, tc, tm, self._config.pack_limit_permille()),
            _distrusted=host.fallback or host.measured_above_predicted,
            _concentrated=same_key * PPM > UInt128(self._config._key_share_ppm) * UInt128(tc),
            _fit=fit,
            _uncovered=host.uncovered_leases,
            _cpu_capacity_millis=tc,
            _near_headroom_millis=near,
            _hash=tie_hash(lease.lease, worker),
            _worker=worker.copy(),
        )


def _mean(sum: UInt128, slots: Int) -> UInt64:
    """`sum / slots`, rounded down, for a sum of `slots` figures of 64 bits:
    the mean of such figures fits 64 bits (Rust saturates a mean that does not,
    which cannot happen)."""
    return UInt64(sum // UInt128(slots))


@fieldwise_init
struct SlotHost(Copyable, Movable):
    """The figures of one candidate in a `SlotLoad`."""

    # The predicate's left side at each slot, without the new lease: `SLOTS`
    # charges.
    var left: List[Charge]
    # The new lease's charge on this worker at each slot, as the predicate
    # charges it: `SLOTS` charges.
    var new: List[Charge]
    var facts: HostFacts

    @staticmethod
    def of(
        capacity: Resources,
        left: List[Charge],
        new: List[Charge],
        new_key_millis: UInt64,
        facts: HostFacts,
    ) -> Self:
        """The figures of a candidate: what the predicate computed for it.
        `facts` has the scalars the ledger gave; the capacity and the new
        lease's `p_bar` (`new_key_millis`, its flat CPU cost on this worker)
        are set here. (Rust's `SlotHost::new`: a Mojo struct cannot give a
        field and a method one name.)"""
        var f = facts
        f.cpu_capacity_millis = capacity.cpu_millis
        f.memory_capacity_bytes = capacity.memory_bytes
        f.new_key_millis = new_key_millis
        return Self(left=left.copy(), new=new.copy(), facts=f)


@fieldwise_init
struct _SlotEntry(Copyable, Movable):
    var worker: WorkerId
    var host: SlotHost


def _lower_bound(hosts: List[_SlotEntry], worker: WorkerId) -> Int:
    """The index of the first entry of `hosts` (sorted by worker) whose worker
    is not below `worker`."""
    var lo = 0
    var hi = len(hosts)
    while lo < hi:
        var mid = (lo + hi) // 2
        if hosts[mid].worker < worker:
            lo = mid + 1
        else:
            hi = mid
    return lo


struct SlotLoad(Copyable, Movable, PredictedLoad, Sized):
    """The predicted load of the candidates, slot by slot: the left side of the
    predicate and the new lease's charge as it charges them at each of the
    `SLOTS`. Under the flat rule every slot of a host holds the same
    figures."""

    # The lease being placed.
    var _lease: LeaseFacts
    # Sorted by worker, one entry per worker.
    var _hosts: List[_SlotEntry]

    def __init__(out self, lease: LeaseFacts):
        """A model of the lease `lease` with no candidate yet."""
        self._lease = lease
        self._hosts = List[_SlotEntry]()

    def insert(mut self, worker: WorkerId, var host: SlotHost):
        """Sets the figures of `worker` to `host`, replacing any it had."""
        var at = _lower_bound(self._hosts, worker)
        if at < len(self._hosts) and self._hosts[at].worker == worker:
            self._hosts[at].host = host^
            return
        self._hosts.insert(at, _SlotEntry(worker=worker.copy(), host=host^))

    def __len__(self) -> Int:
        """How many candidates the model has figures for."""
        return len(self._hosts)

    def _at(self, worker: WorkerId) -> Int:
        """The index of `worker`'s entry; stops the program when there is none,
        as Rust's index into its map panics."""
        var at = _lower_bound(self._hosts, worker)
        if at == len(self._hosts) or not (self._hosts[at].worker == worker):
            abort(String("SlotLoad: no figures for the worker ", worker))
        return at

    def lease(self) -> LeaseFacts:
        """The lease being placed."""
        return self._lease

    def load(self, worker: WorkerId, slot: Int) -> Charge:
        """The predicate's left side at `slot` for `worker`."""
        return self._hosts[self._at(worker)].host.left[slot]

    def charge(self, worker: WorkerId, slot: Int) -> Charge:
        """The new lease's charge at `slot` on `worker`."""
        return self._hosts[self._at(worker)].host.new[slot]

    def host(self, worker: WorkerId) -> HostFacts:
        """The scalars of `worker`."""
        return self._hosts[self._at(worker)].host.facts


def scorer_of(cfg: LoadConfig) -> Scorer:
    """The scorer for the settings `cfg`: `Admission::scorer` of the Rust
    crate, which reads the admission's settings."""
    return Scorer.new(ScoreConfig.of(cfg))
