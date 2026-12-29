# =============================================================================
# registry.mojo: the registry of hosts that register themselves.
#
# The port of `Registry` of crates/js-registry/src/registry.rs, with the parts
# of crates/js-registry/src/registry/ that this step ports: placer_side.rs
# (the lock with its housekeeping, and the calls that tell the placer),
# view.rs (the listing), and, from admit.rs and beat.rs, the methods that take
# a hello and a heartbeat. The pools, the clock, the session source and the
# placer are fixed when the registry is made; the tables are behind one lock.
#
# A `Registry` is a handle: a copy of it is the same registry. A call that
# reads the tables takes the lock once, runs to completion and gives it back
# on every path, a refusal included; most start with the housekeeping that
# forgets the hosts lost for good. `check_heartbeat` takes the lock without
# the housekeeping, and the reads of the pools alone (`pool_id`, `whole_node`,
# `heartbeat_interval`, `kept_for`, `longest_grace`, `forget_after`,
# `pool_grace`, `pool_cap`, `placement_shape_in`, `told_shape_in`) and an
# `adopt` of an unknown pool take no lock. The placer is told, and asked, while the lock is held: a placer
# never calls the registry (the lock is not reentrant).
#
# Differences from Rust:
#   - There is no `dyn`: a registry is generic over its placer `P`, its session
#     source `S` and its clock `C`. The clock is komira's `clock.Clock`, whose
#     reading is nanoseconds from an origin of its own; the registry reads it as
#     the time in milliseconds since the epoch (`Timestamp.from_millis(ns /
#     1_000_000)`), so a `ManualClock` that starts at `t` milliseconds in
#     nanoseconds plays the Rust `ManualClock::new(Timestamp::from_millis(t))`.
#   - `Registry::new` (system random sessions) is `os_registry`; the others are
#     `Registry(...)` (one pool) and `Registry.with_pools`.
#   - A `Duration` is `UInt64` nanoseconds (`heartbeat_interval`).
#   - The lock is komira's `SpinMutex`: not reentrant, never poisoned, and with
#     no guard, so each method locks, runs the body and unlocks.
#   - `bindings` and `providers_down` answer `OrderedMap`s, where Rust answers
#     `BTreeMap`s; `reserve` takes a list of host ids.
#   - The logic of the node rows (`adopt`), the cordons, the marks, the rows
#     and the taint helpers is in the modules of those names, as free
#     functions over the tables; the methods here take the lock around each,
#     tell the placer, and unlock on every path. The capacity provider
#     `StaticCapacity` is in `capacity`.
#   - A cordon request takes its lease as `UInt64` nanoseconds, and the
#     cordons it answers are `Cordon[UInt64]` of nanoseconds.
#   - `mirror_cordons` and `mirror_marks` take an `OrderedMap`; a call that
#     fails with `Busy` or `NotHeld` raises it.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_types import CordonHolder, HostId, HostMark, HostState, LeaseId, ProviderId, RequestId, Shape, Timestamp
from js_types.cordon import Asker, Cordon
from js_types.sched.usage import NodeLoad
from js_whole import WholeNodeConfig
from js_wire import Heartbeat, HeartbeatReply, Hello, Taint, Welcome
from sync import SpinMutex

from .adopt import Adopted, NodeSession, abandon_host, adopt_session, renumber_host
from .admit import Admission, apply_hello, judge
from .beat import HeartbeatCheck, apply_beat, clears, forgotten, parse, admitted, taint_after
from .config import ConfigError, PoolConfig
from .credential import Binding, Credential
from .cordon import (
    Cordoned,
    NotHeld,
    OwnHost,
    Uncordoned,
    cordons_of,
    lift_cordon,
    mirror_cordons_of,
    own_host_in,
    place_cordon,
    set_cordon_of,
)
from .host_view import HostView
from .marks import (
    Busy,
    drain_host,
    mark_ending_of,
    mirror_marks_of,
    release_marked,
    remove_host,
    retire_host,
    undrain_host,
)
from .rows import (
    forget_after_ns,
    forget_one,
    kept_for_ns,
    longest_grace_ns,
    placement_shape_of,
    pool_cap_of,
    pool_grace_ns,
    told_shape_of,
)
from .taint import clear_taint_of, take_stored_taint_of, taint_after_prepare_of
from .ordered import OrderedMap, set_insert
from .load import LoadSeconds
from .record import Record, ms_to_ns
from .refusal import Refusal
from .session import OsSessions, SessionSource, secret_text
from .state import _State, forget, lost_candidates, pool_named, pool_slot_of
from .placer import Placer
from .view import view_of


struct _Shared[P: Placer, S: SessionSource, C: Clock](Movable):
    """What a registry and its copies share: the pools, the clock, the session
    source and the placer, which never change, and the lock with the tables it
    guards."""

    var pools: List[PoolConfig]
    var clock: Self.C
    var sessions: Self.S
    var placer: Self.P
    var mutex: SpinMutex
    var state: _State

    def __init__(out self, var pools: List[PoolConfig], var clock: Self.C, var sessions: Self.S, var placer: Self.P):
        self.pools = pools^
        self.clock = clock^
        self.sessions = sessions^
        self.placer = placer^
        self.mutex = SpinMutex()
        self.state = _State()


struct Registry[P: Placer, S: SessionSource, C: Clock](Copyable, Movable):
    """The registry of hosts that register themselves: the pools it serves,
    its sessions and hosts. A copy of a registry is the same registry."""

    var _shared: ArcPointer[_Shared[Self.P, Self.S, Self.C]]

    def __init__(out self, var config: PoolConfig, var clock: Self.C, var sessions: Self.S, var placer: Self.P):
        """A registry of one pool, with sessions from `sessions` and the
        placer `placer`, reading time from `clock`."""
        var pools = List[PoolConfig]()
        pools.append(config^)
        self._shared = ArcPointer[_Shared[Self.P, Self.S, Self.C]](
            _Shared[Self.P, Self.S, Self.C](pools^, clock^, sessions^, placer^)
        )

    def __init__(out self, *, var _pools: List[PoolConfig], var _clock: Self.C, var _sessions: Self.S, var _placer: Self.P):
        self._shared = ArcPointer[_Shared[Self.P, Self.S, Self.C]](
            _Shared[Self.P, Self.S, Self.C](_pools^, _clock^, _sessions^, _placer^)
        )

    @staticmethod
    def with_pools(
        var first: PoolConfig,
        var more: List[PoolConfig],
        var clock: Self.C,
        var sessions: Self.S,
        var placer: Self.P,
    ) raises ConfigError -> Self:
        """A registry of several pools, `first` and then `more`. Two pools of
        one name are refused: a hello could not say which it joins."""
        var pools = List[PoolConfig]()
        pools.append(first^)
        for pool in more:
            pools.append(pool.copy())
        var names = List[ProviderId]()
        for pool in pools:
            if not set_insert(names, pool.name()):
                raise ConfigError.PoolNamedTwice(pool.name().as_str())
        return Self(_pools=pools^, _clock=clock^, _sessions=sessions^, _placer=placer^)

    # -- the lock and the placer ----------------------------------------------

    def _now(self) -> Timestamp:
        """The registry's clock as a time in milliseconds since the epoch."""
        ref cell = self._shared[]
        return Timestamp.from_millis(cell.clock.now_ns() // 1_000_000)

    def _lock_at(self, now: Timestamp):
        """Takes the lock and forgets the hosts lost for good at `now`, telling
        the placer of each: the housekeeping every call but `check_heartbeat`
        starts with. A host the placer holds work on is kept."""
        ref cell = self._shared[]
        cell.mutex.lock()
        var lost = lost_candidates(cell.pools, cell.state, now)
        var free = List[HostId]()
        for host in lost:
            if not cell.placer.holds_work_on(host):
                free.append(host.copy())
        var gone = forget(cell.state, free)
        for host in gone:
            cell.placer.host_gone(host)

    def _unlock(self):
        ref cell = self._shared[]
        cell.mutex.unlock()

    def advance(self):
        """Runs the housekeeping now: forgets the hosts lost for good, with no
        other effect. Called on a tick, so a host is forgotten even when no
        other call comes."""
        self._lock_at(self._now())
        self._unlock()

    # -- the settings ---------------------------------------------------------

    def pool_id(self) -> ProviderId:
        """The name of the first pool."""
        ref cell = self._shared[]
        return cell.pools[0].name()

    def whole_node(self) -> Optional[WholeNodeConfig]:
        """The whole-node settings of the first pool."""
        ref cell = self._shared[]
        return cell.pools[0].whole_node()

    def heartbeat_interval(self) -> UInt64:
        """The shortest heartbeat interval of the pools, in nanoseconds."""
        ref cell = self._shared[]
        var ms = cell.pools[0].heartbeat_interval_ms()
        for i in range(1, len(cell.pools)):
            var other = cell.pools[i].heartbeat_interval_ms()
            if other < ms:
                ms = other
        return ms_to_ns(ms)

    # -- hello ----------------------------------------------------------------

    def hello(self, hello: Hello, credential: Credential) raises Refusal -> Welcome:
        """Admits or refuses a hello presented with `credential`. An admitted
        host gets a new session: the next epoch, and a secret its heartbeats
        must carry."""
        var admission = self.judge_hello(hello, credential, False)
        return self.take_hello(admission^)

    def hello_as_certified_host(self, hello: Hello, credential: Credential) raises Refusal -> Welcome:
        """`hello` for a host that presented its host certificate: a host bound
        to another credential that is not live is taken over (its binding, with
        its taint and cordon and its epoch, moves to `credential`)."""
        var admission = self.judge_hello(hello, credential, True)
        return self.take_hello(admission^)

    def judge_hello(self, hello: Hello, credential: Credential, certified: Bool) raises Refusal -> Admission:
        """Judges a hello and, when it is admissible, draws the session secret
        for it, changing nothing: `take_hello` records what was admitted. Every
        refusal of `hello` is the one this gives for the same state, and the
        secret is drawn after all of them."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        try:
            var judged = judge(cell.pools, cell.state, hello, credential, certified, now)
            var fresh = cell.sessions.fresh()
            if not fresh:
                raise Refusal.SessionUnavailable()
            var admission = Admission(
                hello=hello.copy(),
                credential=credential.copy(),
                host=judged.host.copy(),
                protocol=judged.protocol,
                pool=judged.pool,
                claim=judged.claim.copy(),
                rebinding=judged.rebinding,
                secret=secret_text(fresh.value()),
            )
            cell.mutex.unlock()
            return admission^
        except e:
            cell.mutex.unlock()
            raise e^

    def take_hello(self, var admission: Admission) -> Welcome:
        """Records the hello `admission` stands for and answers its welcome. It
        cannot refuse: what the judgement saw may have changed since, and the
        record is made from the registry as it is now (the epoch follows the
        host's record, and its taint, cordon and mark are kept)."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        var taken = apply_hello(cell.pools, cell.state, admission^, now)
        if taken.listed:
            cell.placer.host_up(taken.host, taken.listed.value())
        cell.mutex.unlock()
        return taken.welcome.copy()

    # -- heartbeat ------------------------------------------------------------

    def heartbeat(self, heartbeat: Heartbeat, credential: Credential) raises Refusal -> HeartbeatReply:
        """Takes a heartbeat from the host it names, and answers its reply. A
        refusal changes nothing: the host's last-heard time, phase and held
        runs stay as they were."""
        var host = parse(heartbeat)
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        try:
            var beaten = apply_beat(cell.pools, cell.state, host, heartbeat, credential, now)
            if beaten.reshaped:
                cell.placer.host_reshaped(host, beaten.reshaped.value())
            cell.placer.heard(host, beaten.reading)
            if not beaten.late:
                cell.placer.jobs_memory(host, beaten.jobs)
            var reply = beaten.reply.copy()
            cell.mutex.unlock()
            return reply^
        except e:
            cell.mutex.unlock()
            raise e^

    def check_heartbeat(self, heartbeat: Heartbeat, credential: Credential) raises Refusal -> HeartbeatCheck:
        """What `heartbeat` would do, changing nothing: it refuses what
        `heartbeat` refuses, and names the taint the beat would record. It
        does not run the housekeeping; it answers as if that had run, so a host
        out of retention that the placer holds no work on is refused as
        unknown."""
        var host = parse(heartbeat)
        var now = self._now()
        ref cell = self._shared[]
        cell.mutex.lock()
        try:
            var at = cell.state.records.find(host)
            if at >= 0:
                ref seen = cell.state.records.items[at]
                ref config = cell.pools[pool_slot_of(cell.pools, seen)]
                if forgotten(cell.state.book, host, seen, now, config) and not cell.placer.holds_work_on(host):
                    at = -1
            admitted(cell.state.records, at, heartbeat, credential)
            ref record = cell.state.records.items[at]
            var cleared = clears(record, heartbeat)
            var taint = Optional[Taint]()
            if not Bool(record.taint) or cleared:
                taint = taint_after(record, heartbeat)
            var check = HeartbeatCheck(host.copy(), taint^, cleared)
            cell.mutex.unlock()
            return check^
        except e:
            cell.mutex.unlock()
            raise e^

    # -- the tables -----------------------------------------------------------

    def reserve(self, ids: List[HostId]):
        """Reserves host ids to another source of hosts: a hello for one is
        refused as `host-listed`."""
        self._lock_at(self._now())
        ref cell = self._shared[]
        for id in ids:
            _ = set_insert(cell.state.reserved, id.copy())
        cell.mutex.unlock()

    def providers_down(self) -> OrderedMap[HostId, List[String]]:
        """The mount providers each host reports gone, for the hosts that
        report any."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        var out = OrderedMap[HostId, List[String]]()
        for i in range(len(cell.state.records.ids)):
            ref record = cell.state.records.items[i]
            if len(record.providers_down) > 0:
                out.insert(cell.state.records.ids[i].copy(), record.providers_down.copy())
        cell.mutex.unlock()
        return out^

    def bindings(self) -> OrderedMap[HostId, Binding]:
        """What each host id is bound to, with the taint and the cordon the
        registry holds for it (a cordon that has lapsed is left out), for a
        caller that keeps them across a restart."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        var out = OrderedMap[HostId, Binding]()
        for i in range(len(cell.state.records.ids)):
            ref record = cell.state.records.items[i]
            if not record.binding:
                continue
            var until = Optional[UInt64]()
            if Bool(record.cordon) and record.cordon.value() > now:
                until = Optional[UInt64](record.cordon.value().millis())
            var binding = record.binding.value().copy().with_taint(record.taint.copy())
            out.insert(cell.state.records.ids[i].copy(), binding^.with_cordon(until))
        cell.mutex.unlock()
        return out^

    def taint_host(self, host: HostId, var taint: Taint) -> Bool:
        """Taints `host`; the first taint stands. Answers whether this call set
        it (false for a host with no record or one already tainted)."""
        self._lock_at(self._now())
        ref cell = self._shared[]
        var at = cell.state.records.find(host)
        var set = False
        if at >= 0:
            ref record = cell.state.records.items[at]
            if not record.taint:
                record.taint = Optional[Taint](taint^)
                set = True
        cell.mutex.unlock()
        return set

    def restore_tainted(self, host: HostId, var binding: Binding):
        """Puts back a host a restart lost, from the binding that was kept for
        it: an awaiting record with its taint and its unlapsed cordon, listed
        with the first pool's booking, bound as it was. A binding with neither
        is ignored, and so is one for a host the registry already holds."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        var cordoned = False
        var until = binding.cordon_until_ms()
        if until:
            cordoned = until.value() > now.millis()
        var kept = Bool(binding.taint()) or cordoned
        if kept and not cell.state.records.contains(host):
            cell.pools[0].list_in(cell.state.book, host.copy())
            cell.state.records.put(host, Record.awaiting(Optional[Binding](binding^), now))
        cell.mutex.unlock()

    def hosts(self) -> List[HostView]:
        """Every host, in id order."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        var out = List[HostView]()
        for i in range(len(cell.state.records.ids)):
            out.append(view_of(cell.pools, cell.state.records.ids[i], cell.state.records.items[i], now))
        cell.mutex.unlock()
        return out^

    def silent_since(self, host: HostId) -> Optional[Timestamp]:
        """When the silence of `host` passed its pool's grace, when it has."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        var out = Optional[Timestamp]()
        var at = cell.state.records.find(host)
        if at >= 0:
            ref record = cell.state.records.items[at]
            out = record.silent_since(now, cell.pools[pool_slot_of(cell.pools, record)].grace_ms())
        cell.mutex.unlock()
        return out

    # -- the node rows --------------------------------------------------------

    def kept_for(self, pool: String) -> Optional[UInt64]:
        """How long a host of the pool named `pool` is kept after it was last
        heard before it is forgotten: the pool's grace and its lost retention,
        in nanoseconds; none for a pool the registry does not have."""
        ref cell = self._shared[]
        return kept_for_ns(cell.pools, pool)

    def adopt(self, host: HostId, node: NodeSession) -> Adopted:
        """Takes the session of `host` that another server's hello wrote into
        the registry, as if its hello had been admitted here, when the
        registry holds no record of the host, holds one with no session, or
        holds one of an older epoch than `node.epoch`; no admission check runs.
        The record keeps its taint, cordon, holder, mark and binding, the host
        is listed in the book and told to the placer as a hello does, and it
        counts as heard `node.silent_for` ago. A record in session at the same
        or a newer epoch is kept; a pool the registry does not have changes
        nothing."""
        ref cell = self._shared[]
        # The pool is looked up first, as in Rust: a pool the registry has not
        # answers before the clock, the lock and the housekeeping.
        if pool_named(cell.pools, node.pool) < 0:
            return Adopted.UnknownPool
        var now = self._now()
        self._lock_at(now)
        var done = adopt_session(cell.pools, cell.state, host, node, now)
        if done.told:
            cell.placer.host_up(host, done.told.value())
        cell.mutex.unlock()
        return done.adopted

    def renumber(self, host: HostId, from_epoch: UInt64, to_epoch: UInt64) -> Bool:
        """Gives the record of `host` whose epoch is `from_epoch` the epoch
        `to_epoch`: a hello admitted here whose row the store numbered. False,
        and nothing changed, when the registry holds no record of the host at
        `from_epoch`."""
        self._lock_at(self._now())
        ref cell = self._shared[]
        var done = renumber_host(cell.state, host, from_epoch, to_epoch)
        cell.mutex.unlock()
        return done

    def abandon(self, host: HostId, epoch: UInt64) -> Bool:
        """Ends the session of `host` when the registry holds it in session
        epoch `epoch`, as if the host had not said hello since a restart: its
        beats are refused as an unknown host, a hello for it is not refused as
        live, and its retention counts from now. Its taint, cordon and binding
        are kept. False, and nothing changed, otherwise."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        var done = abandon_host(cell.state, host, epoch, now)
        cell.mutex.unlock()
        return done

    # -- the rows of the store ------------------------------------------------

    def longest_grace(self) -> UInt64:
        """The longest grace of the pools, in nanoseconds: a host's row heard
        within it is live, whichever pool the host is in."""
        ref cell = self._shared[]
        return longest_grace_ns(cell.pools)

    def forget_after(self) -> UInt64:
        """The longest grace plus the longest lost-host retention of the
        pools, in nanoseconds: how long a host's row may stay silent before
        the row is forgotten."""
        ref cell = self._shared[]
        return forget_after_ns(cell.pools)

    def pool_grace(self, pool: String) -> Optional[UInt64]:
        """The grace of the pool named `pool`, in nanoseconds; none for a pool
        the registry does not serve."""
        ref cell = self._shared[]
        return pool_grace_ns(cell.pools, pool)

    def pool_cap(self, pool: String) -> Optional[Int]:
        """The machine cap of the pool named `pool`; none for a pool the
        registry does not serve and for a pool with no machine cap."""
        ref cell = self._shared[]
        return pool_cap_of(cell.pools, pool)

    def forget_host(self, host: HostId) -> Bool:
        """Forgets `host` now, binding included, as the housekeeping forgets a
        host lost past its pool's retention, without waiting the retention
        out; the placer is told it is gone. A live host is kept. Answers
        whether a host was forgotten."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        var done = forget_one(cell.pools, cell.state, host, now)
        if done:
            cell.placer.host_gone(host)
        cell.mutex.unlock()
        return done

    def placement_shape_in(self, pool: String, booked: Shape, claim: Optional[Shape]) -> Optional[Shape]:
        """The shape a job is placed against on a host of the pool named
        `pool` whose row books it as `booked` and whose hello claimed
        `claim`; none for a pool the registry does not serve."""
        ref cell = self._shared[]
        return placement_shape_of(cell.pools, pool, booked, claim)

    def told_shape_in(self, pool: String, claim: Optional[Shape]) -> Optional[Shape]:
        """The shape the placer is told of a host of the pool named `pool`
        whose last hello claimed `claim`; none for a pool the registry does
        not serve."""
        ref cell = self._shared[]
        return told_shape_of(cell.pools, pool, claim)

    # -- the cordons ----------------------------------------------------------

    def cordon(self, host: HostId, lease: UInt64, by: Asker) raises NotHeld -> Cordoned:
        """Cordons `host` until `lease` nanoseconds after now, by the rule of
        `js_types.cordon.cordon` for the asker `by`. From then on the host
        takes no new job until the cordon lapses or `uncordon` ends it."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        try:
            var done = place_cordon(cell.pools, cell.state, host, lease, by, now)
            cell.mutex.unlock()
            return done^
        except e:
            cell.mutex.unlock()
            raise e^

    def uncordon(self, host: HostId, holder: Optional[CordonHolder]) raises NotHeld -> Uncordoned:
        """Ends the cordon of `host`, if it has one, by the rule of
        `js_types.cordon.uncordon`. Ending a cordon that is not there is not an
        error."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        try:
            var done = lift_cordon(cell.pools, cell.state, host, holder, now)
            cell.mutex.unlock()
            return done^
        except e:
            cell.mutex.unlock()
            raise e^

    def set_cordon(self, host: HostId, cordon: Optional[Cordon[UInt64]]) raises NotHeld -> OwnHost:
        """Sets the cordon of `host` exactly to `cordon`, which a store
        decided: it lapses its `until` after now and is held by its holder;
        none clears it."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        try:
            var done = set_cordon_of(cell.pools, cell.state, host, cordon, now)
            cell.mutex.unlock()
            return done^
        except e:
            cell.mutex.unlock()
            raise e^

    def mirror_cordons(self, cordons: OrderedMap[HostId, Cordon[UInt64]]):
        """Sets the cordon of every host the registry holds to the entry
        `cordons` has for it, and clears the cordon of a host it has none for;
        a host in `cordons` that the registry does not hold is ignored."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        mirror_cordons_of(cell.state, cordons, now)
        cell.mutex.unlock()

    def cordons(self) -> OrderedMap[HostId, Cordon[UInt64]]:
        """Every cordon in force, by host, with the time it has left and its
        holder."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        var out = cordons_of(cell.state, now)
        cell.mutex.unlock()
        return out^

    def own_host(self, host: HostId) -> Optional[OwnHost]:
        """`host` as it is read about itself, or none for a host the registry
        does not hold."""
        var now = self._now()
        ref cell = self._shared[]
        self._lock_at(now)
        var out = own_host_in(cell.pools, cell.state, host, now)
        cell.mutex.unlock()
        return out^

    # -- the marks ------------------------------------------------------------

    def drain(self, host: HostId) raises Busy:
        """Marks `host` draining if it is quiet: from then on it takes no new
        job. Draining a draining host is ok and changes nothing. A busy host
        keeps the state it had."""
        self._lock_at(self._now())
        ref cell = self._shared[]
        try:
            drain_host(cell.state, host)
        except e:
            cell.mutex.unlock()
            raise e^
        cell.mutex.unlock()

    def retire(self, host: HostId) raises Busy:
        """Marks `host` draining whether or not it is quiet, for a host that
        has reached the scaler's `max_age`; no work it has is cut. Retiring a
        draining host is ok and changes nothing."""
        self._lock_at(self._now())
        ref cell = self._shared[]
        try:
            retire_host(cell.state, host)
        except e:
            cell.mutex.unlock()
            raise e^
        cell.mutex.unlock()

    def undrain(self, host: HostId) raises Busy:
        """Clears the draining mark of `host`, so it takes jobs again. A host
        with no mark is left as it is."""
        self._lock_at(self._now())
        ref cell = self._shared[]
        try:
            undrain_host(cell.state, host)
        except e:
            cell.mutex.unlock()
            raise e^
        cell.mutex.unlock()

    def release_host(self, host: HostId) raises Busy:
        """Marks the draining `host` releasing, only if it is still quiet: the
        check and the mark are made under the registry's lock. Releasing a
        releasing host is ok."""
        self._lock_at(self._now())
        ref cell = self._shared[]
        try:
            release_marked(cell.state, host)
        except e:
            cell.mutex.unlock()
            raise e^
        cell.mutex.unlock()

    def remove(self, host: HostId) raises Busy:
        """Drops the releasing `host`, binding and runs included, and frees
        its place in the pool's machine limit; the placer is told it is gone. A
        host the registry does not hold is already removed, which is ok."""
        self._lock_at(self._now())
        ref cell = self._shared[]
        try:
            var dropped = remove_host(cell.state, host)
            if dropped:
                cell.placer.host_gone(host)
        except e:
            cell.mutex.unlock()
            raise e^
        cell.mutex.unlock()

    def mark_ending(self, host: HostId):
        """Marks `host` releasing whether or not it is quiet, and keeps the
        mark for a host the registry does not hold yet: its first hello is
        admitted already marked. `remove` ends it."""
        self._lock_at(self._now())
        ref cell = self._shared[]
        mark_ending_of(cell.state, host)
        cell.mutex.unlock()

    def mirror_marks(self, marks: OrderedMap[HostId, HostMark]):
        """Sets the marks of the held hosts from `marks`, the job store's
        `hostmark` rows by host: a host named draining or releasing gets that
        mark, and a held host the map does not name loses its mark. A host the
        registry does not hold is ignored, and so is any other mark. The hosts
        `mark_ending` marked ahead of their first hello stay marked for it."""
        self._lock_at(self._now())
        ref cell = self._shared[]
        mirror_marks_of(cell.state, marks)
        cell.mutex.unlock()

    # -- the taints -----------------------------------------------------------

    def taint_after_prepare(self, host: HostId) -> Bool:
        """Taints `host` as a refused `host-unsafe` prepare does, when the
        registry knows the host and it has no taint yet. Answers whether the
        host's taint changed."""
        self._lock_at(self._now())
        ref cell = self._shared[]
        var changed = taint_after_prepare_of(cell.state, host)
        cell.mutex.unlock()
        return changed

    def clear_taint(self, host: HostId) -> Optional[Taint]:
        """Ends the taint of `host`, whoever set it, and answers the taint it
        held: none when the registry does not hold `host` or the host has
        none."""
        self._lock_at(self._now())
        ref cell = self._shared[]
        var held = clear_taint_of(cell.state, host)
        cell.mutex.unlock()
        return held^

    def take_stored_taint(self, host: HostId, stored: Optional[Taint]) -> Bool:
        """Takes `stored`, the taint the host's binding holds in the store a
        server shares with others, as the taint of `host`: it replaces the
        taint the registry holds, or ends it when `stored` is none. A taint
        the server made itself is never replaced or ended. Answers whether the
        host's taint changed."""
        self._lock_at(self._now())
        ref cell = self._shared[]
        var changed = take_stored_taint_of(cell.state, host, stored)
        cell.mutex.unlock()
        return changed



def os_registry[
    P: Placer, C: Clock
](var config: PoolConfig, var clock: C, var placer: P) -> Registry[P, OsSessions, C]:
    """A registry of one pool whose session secrets come from the operating
    system's random source."""
    return Registry[P, OsSessions, C](config^, clock^, OsSessions(), placer^)
