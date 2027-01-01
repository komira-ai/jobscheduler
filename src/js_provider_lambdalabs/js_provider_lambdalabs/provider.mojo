# =============================================================================
# provider.mojo: the provider: `CapacityProvider` over `LambdaApi`, with the
# cost guard.
#
# The port of `provider.rs` of the Rust crate js-provider-lambdalabs.
#
# What differs from the Rust crate: the provider is generic over its API and its
# clock (`LambdaProvider[A, C]`) where Rust holds trait objects, and is a handle
# over one shared state (`ArcPointer`), so a copy is the same provider. Each of
# the three locks (the launch lock, the records, the key) is a komira
# `SpinMutex` next to what it guards (a waiter yields, then sleeps in short steps, so
# a lock held across a request does not burn a core per waiter); no path raises
# while holding one. The
# guard's times are the nanoseconds of the clock, and a wait the provider
# answers is in milliseconds rounded up. `catalog` makes its call when it is
# called and answers an already complete future. A warning that Rust logs from
# `select::offers` is logged here from `Offered.faults`.
# =============================================================================

from clock import Clock
from std.memory import ArcPointer
from sync import SpinMutex

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootStep,
    Capacity,
    CapacityProvider,
    CheckResult,
    Claim,
    Demand,
    Extra,
    Held,
    Hello,
    HostName,
    HostRef,
    HostStatus,
    NoEvents,
    Observed,
    Offer,
    ProviderCaps,
    ProviderError,
    Reason,
    ReadyCatalog,
    Refusal,
    RefusalCode,
    Released,
    Secret,
)
from js_types import ProviderId

from . import account
from .account import Sweep
from .api import LambdaApi
from .checks import live_checks
from .config import ElasticConfig, Mode
from .error import ApiError
from .`guard` import (
    Answered,
    Launching,
    Probe,
    debug,
    error as log_error,
    info,
    saturating_add,
    saturating_sub,
    settle,
    warn,
)
from .host import steps
from .model import Instance, InstanceId, InstanceTypeOffer, LaunchRequest, Tag
from .options import OptionTable
from .own import LabelError, Owner, held_of
from .prepare import PrepareError, ensure_firewall, failed, settle_key, unprotected
from .records import Listing, Pending, Records
from .select import candidates, capabilities, offers as select_offers

comptime PROVIDER_NAME: StaticString = "lambdalabs"
"""The provider's name: the kind a configuration names it by."""

comptime PAYLOAD_LIMIT: Int = 1_000_000
"""The most bytes of boot payload this provider carries: the user data of a
launch.

UNVERIFIED. Lambda's published API description says the user data "cannot exceed
1MB in size", and does not say whether that is 10^6 or 2^20 bytes, whether it
counts the text as sent (JSON escapes included) or what the check does at the
edge. This is the smaller reading, 10^6 bytes of the payload itself. No call has
been made to see where the API refuses; the first live launch is the check, and
a payload the API refuses after this accepts it comes back as a refusal, not a
launch."""

comptime _NS_PER_MS: UInt64 = 1_000_000


def _refuse(code: RefusalCode, var reason: Reason) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=reason^))


def _ms_up(ns: UInt64) -> UInt64:
    """`ns` nanoseconds in milliseconds, rounded up."""
    return saturating_add(ns, _NS_PER_MS - 1) // _NS_PER_MS


def _ns(ms: UInt64) -> UInt64:
    """`ms` milliseconds in nanoseconds, at most `UInt64.MAX`."""
    if ms > UInt64.MAX // _NS_PER_MS:
        return UInt64.MAX
    return ms * _NS_PER_MS


struct _Shared[A: LambdaApi, C: Clock](Movable):
    """What the handles of one provider share."""

    var api: Self.A
    var clock: Self.C
    var config: ElasticConfig
    var options: OptionTable
    var owner: Owner
    # The launch lock and what it protects: held across the list and the launch.
    var launch_lock: SpinMutex
    var gate: Launching
    # What it knows of the instances it holds, for the calls that make no
    # request. Never held while a request is in flight, so those calls never
    # wait for one; taken after the launch lock when both are held.
    var records_lock: SpinMutex
    var records: Records
    # The name of the ssh key every launch holds, once settled.
    var key_lock: SpinMutex
    var key: Optional[String]
    # Whether a list has succeeded (a 404 on a read by id is trusted only after
    # one), and whether the dry run was logged at info level.
    var flags_lock: SpinMutex
    var probed: Bool
    var dry_run_logged: Bool

    def __init__(out self, var api: Self.A, var clock: Self.C, var options: OptionTable, var config: ElasticConfig):
        self.owner = Owner.new(config.scheduler)
        self.api = api^
        self.clock = clock^
        self.config = config^
        self.options = options^
        self.launch_lock = SpinMutex()
        self.gate = Launching()
        self.records_lock = SpinMutex()
        self.records = Records()
        self.key_lock = SpinMutex()
        self.key = None
        self.flags_lock = SpinMutex()
        self.probed = False
        self.dry_run_logged = False

    def probed_now(mut self) -> Bool:
        self.flags_lock.lock()
        var seen = self.probed
        self.flags_lock.unlock()
        return seen

    def set_probed(mut self, seen: Bool):
        self.flags_lock.lock()
        self.probed = seen
        self.flags_lock.unlock()

    def first_dry_run(mut self) -> Bool:
        """Whether this is the first dry run to be logged."""
        self.flags_lock.lock()
        var first = not self.dry_run_logged
        self.dry_run_logged = True
        self.flags_lock.unlock()
        return first

    def trust_absent(mut self, error: ApiError) -> Bool:
        """Trusts a 404 on a read by id only after a list has worked: a key that
        cannot see instances must not read them as gone."""
        var seen = self.probed_now()
        var trusted = account.trust_absent(self.api, error, seen)
        self.set_probed(seen)
        return trusted

    def release_id(mut self, id: HostRef) -> Released:
        """Terminates one instance, if it is ours, and reads it back."""
        var seen = self.probed_now()
        var released = account.release(self.api, self.owner, seen, id)
        self.set_probed(seen)
        return released^

    def saw(mut self, rows: List[Instance]):
        """Notes what a list that worked showed."""
        var claimed = List[Listing]()
        for row in rows:
            claimed.append(Listing(self.owner.claim(row), held_of(row)))
        self.records_lock.lock()
        self.records.listed(claimed)
        self.records_lock.unlock()

    def remember(mut self, mut gate: Launching, answer: Acquired):
        """Copies what the launch guard holds after an acquire whose answer is
        `answer`: every instance a launch answered with that no list has shown
        as ours (the extras of a launch included), and the acquire ids of the
        launches with no answer. The extras the answer released are noted as
        their release read them back.

        What the guard's probes of unlisted instances read is noted after it, so
        an instance a probe found gone or terminated is not left supplied."""
        var held = List[Held]()
        for launched in gate.answered:
            held.append(launched.held.copy())
        var unresolved = List[Pending]()
        for entry in gate.unknown:
            unresolved.append(Pending(entry.acquire.copy(), gate.attempt_of(entry.acquire)))
        self.records_lock.lock()
        self.records.guarded(held, unresolved, answer.extras)
        for probe in gate.probed:
            self.records.observed(probe.id, probe.observed)
        self.records_lock.unlock()
        gate.probed = List[Probe]()


struct LambdaProvider[A: LambdaApi, C: Clock](CapacityProvider, Copyable, Movable):
    """The Lambda provider for one scheduler. A copy of it is the same
    provider."""

    comptime Catalog = ReadyCatalog
    comptime Events = NoEvents

    var _state: ArcPointer[_Shared[Self.A, Self.C]]

    @staticmethod
    def new(var api: Self.A, var clock: Self.C, var options: OptionTable, var config: ElasticConfig) -> Self:
        """A provider that calls `api`, reads time from `clock`, may use the
        instance types of `options` and obeys `config`."""
        return Self(api^, clock^, options^, config^)

    def __init__(out self, var api: Self.A, var clock: Self.C, var options: OptionTable, var config: ElasticConfig):
        self._state = ArcPointer[_Shared[Self.A, Self.C]](_Shared[Self.A, Self.C](api^, clock^, options^, config^))

    def launch_options(self, demand: Demand) raises ApiError -> List[Offer]:
        """Where `demand` can launch, best first: empty when no offer fits or
        none has capacity, which is a capacity refusal.

        Raises `ApiError` when the instance types cannot be had."""
        ref state = self._state[]
        var types = state.api.instance_types()
        var found = select_offers(state.options, types, state.config.region_codes)
        for fault in found.faults:
            warn(fault)
        return candidates(found.offers, demand)

    def ensure_firewall(self, region: String) raises PrepareError -> String:
        """The id of this scheduler's ruleset that lets nothing in, in
        `region`: found by the name `js-<scheduler>-noinbound`, or created with
        no rules when the region has none. Read again before every launch."""
        ref state = self._state[]
        return ensure_firewall(state.api, state.config, region)

    def ssh_key(self) raises PrepareError -> String:
        """The name of the one ssh key every launch holds (see `settle_key`),
        settled once and kept."""
        ref state = self._state[]
        if state.config.ssh_key:
            return state.config.ssh_key.value()
        state.key_lock.lock()
        var chosen = state.key.copy()
        var name = String()
        var failure = Optional[PrepareError]()
        try:
            name = settle_key(state.api, state.config, chosen)
        except why:
            failure = Optional[PrepareError](why^)
        state.key = chosen^
        state.key_lock.unlock()
        if failure:
            raise failure.take()
        return name^

    def sweep(self, booked: List[AcquireId]) raises ApiError -> Sweep:
        """Lists what this scheduler has launched or half-launched and reports
        it. Report only: nothing is terminated. `booked` are the acquire ids
        somebody waits for.

        Raises `ApiError` when the list cannot be had whole."""
        ref state = self._state[]
        var found = account.sweep(state.api, state.owner, booked)
        for suspect in found.suspects:
            log_error("an instance carries some of this scheduler's marks, not all: " + String(suspect.id))
        return found^

    def _launch_request(self, request: AcquireRequest, zone: String) raises LabelError -> LaunchRequest:
        """The launch for `request` in `zone`, tagged and named. The key, the
        ruleset and the user data are put in when the launch is to be sent
        (`_prepare`): a dry run builds this much and calls nothing."""
        ref state = self._state[]
        var tags = state.owner.tags(request.acquire, request.pool, request.labels)
        return LaunchRequest(
            region=zone,
            instance_type=request.offer.id,
            ssh_key=String(),
            name=request.name.as_str(),
            tags=tags^,
            user_data=Optional[Secret](),
            firewall_ruleset_ids=List[String](),
        )

    def _prepare(self, mut launch: LaunchRequest, request: AcquireRequest) -> Optional[Acquired]:
        """Completes `launch` for sending: the ssh key, the no-inbound ruleset
        of its region and the payload as user data (none when the payload is
        empty). Makes the account's ruleset or key when it has none, so it is
        not called in a dry run. The answer that stops the launch, if something
        does."""
        ref state = self._state[]
        var retry_ms = state.config.interval_ms
        try:
            launch.ssh_key = self.ssh_key()
        except why:
            return Optional[Acquired](why.answer(retry_ms))
        try:
            launch.firewall_ruleset_ids.append(self.ensure_firewall(launch.region))
        except why:
            return Optional[Acquired](why.answer(retry_ms))
        if request.payload.is_empty():
            launch.user_data = None
        else:
            launch.user_data = Optional[Secret](Secret(request.payload.expose()))
        return unprotected(launch)

    def _launch_locked(self, mut gate: Launching, request: AcquireRequest, launch: LaunchRequest) -> Acquired:
        """The guard and the launch, with the launch lock held."""
        ref state = self._state[]
        var rows = List[Instance]()
        try:
            rows = state.api.list_instances()
        except why:
            warn("no launch: the instances cannot be listed: " + String(why))
            return Acquired.Unknown()
        state.saw(rows)
        var now = state.clock.now_ns()
        var hold = _ns(state.config.hold_ms)
        var seen = state.probed_now()
        settle(state.api, state.owner, gate, rows, now, hold, seen)
        state.set_probed(seen)
        var live = List[Int]()
        var claims = List[Claim]()
        for i in range(len(rows)):
            var claim = state.owner.claim(rows[i])
            if claim != Claim.Foreign and rows[i].status != HostStatus.Terminated():
                live.append(i)
                claims.append(claim)
        var wanted = request.acquire.as_str()
        for k in range(len(live)):
            var row = rows[live[k]].copy()
            var acquire = Owner.acquire_of(row)
            if (
                claims[k] == Claim.Ours
                and acquire
                and acquire.value() == wanted
                and row.status != HostStatus.Terminating()
            ):
                return Acquired.Accepted(held_of(row), List[Extra]())
        var sent = gate.unknown_at(wanted)
        if sent:
            # An earlier launch of this acquire got no answer and no list shows
            # it yet: it may have landed. A second launch would be a second
            # instance under the same acquire id, and one `max_machines` does not
            # count.
            var wait = saturating_sub(saturating_add(sent.value(), hold), now)
            warn("no launch: an earlier launch of this acquire is unresolved")
            return Acquired.Deferred(_ms_up(wait))
        for launched in gate.answered:
            if launched.primary and launched.held.acquire == wanted:
                # The launch of this acquire was answered and no list shows the
                # instance yet (the caller may have crashed before it recorded
                # the answer): give the answer again rather than launch a second
                # instance.
                warn("an earlier launch of this acquire is not listed yet; answering again: " + String(launched.id))
                return Acquired.Accepted(launched.held.copy(), List[Extra]())
        var half = 0
        for k in range(len(claims)):
            if claims[k] == Claim.Suspect:
                half += 1
        if half > 0:
            log_error("no launch: instances carry some of this scheduler's marks, not all")
            return _refuse(RefusalCode.Denied, Reason.HalfMarked(half))
        # An answered instance a list shows as a suspect is in `live` already.
        var unlisted = 0
        for launched in gate.answered:
            var listed = False
            for k in range(len(live)):
                if rows[live[k]].id == launched.id:
                    listed = True
            if not listed:
                unlisted += 1
        var held = len(live) + len(gate.unknown) + unlisted
        var max_machines = state.config.max_machines
        if held >= max_machines:
            warn("no launch: max_machines is reached: " + String(held) + " of " + String(max_machines))
            return _refuse(RefusalCode.Denied, Reason.AtMaxMachines(held, max_machines))
        if gate.last_launch:
            var due = saturating_add(gate.last_launch.value(), _ns(state.config.interval_ms))
            if now < due:
                return Acquired.Deferred(_ms_up(due - now))
        gate.last_launch = Optional[UInt64](now)
        gate.mark_unknown(wanted, now)
        gate.sent += 1
        gate.note_attempt(wanted, gate.sent)
        info(
            "launching one instance: type "
            + launch.instance_type
            + " in "
            + launch.region
            + " named "
            + launch.name
        )
        var ids = List[InstanceId]()
        try:
            ids = state.api.launch(launch)
        except why:
            var answer = failed(why)
            if answer.is_refused():
                gate.clear_unknown(wanted)
            warn("the launch failed: " + String(why))
            return answer^
        if len(ids) == 0:
            warn("the launch answered success with no instance")
            return Acquired.Unknown()
        gate.clear_unknown(wanted)
        var first = Held(
            id=ids[0].host_ref(),
            acquire=String(wanted),
            name=Optional[String](launch.name),
            offer=launch.instance_type.copy(),
            zone=Optional[String](launch.region),
            status=HostStatus.Booting(),
            ends_unix_seconds=Optional[UInt64](),
        )
        var due = saturating_add(now, hold)
        gate.answered.append(Answered(first.copy(), ids[0].copy(), True, due))
        # Every id the launch returned counts from the answer on, the extras too.
        for i in range(1, len(ids)):
            var other = first.copy()
            other.id = ids[i].host_ref()
            gate.answered.append(Answered(other^, ids[i].copy(), False, due))
        var extras = List[Extra]()
        for i in range(1, len(ids)):
            log_error("a launch started more than one instance; releasing the extra: " + String(ids[i]))
            # A 404 right after a launch may be a read that lags the write, so
            # for an extra it is not evidence of "gone".
            var released = state.release_id(ids[i].host_ref())
            if released.is_gone():
                released = Released.Unknown()
            extras.append(Extra(ids[i].host_ref(), released^))
        return Acquired.Accepted(first^, extras^)

    # --- CapacityProvider ----------------------------------------------------

    def id(self) -> ProviderId:
        """The provider's name: `lambdalabs`."""
        return ProviderId(_checked=String(PROVIDER_NAME))

    def can_launch(self) -> Bool:
        """Always `True`."""
        return True

    def capabilities(self) -> ProviderCaps:
        """Linux, the architectures of the instance types Lambda documents, and
        the canonical GPU model the crate's catalog table gives each instance
        type of the option table (the allow list): the table `catalog` takes
        each offer's accelerator from.

        An architecture Lambda does not document reaches the catalog as its own
        text; once a catalog has carried it, it is in the capabilities too, so
        every offer the catalog has returned is inside them. No call is made."""
        ref state = self._state[]
        var caps = capabilities(state.options)
        state.records_lock.lock()
        var carried = state.records.arches()
        state.records_lock.unlock()
        var arch = caps.arch()
        for each in carried:
            arch.append(each)
        return ProviderCaps.new(caps.os(), arch, caps.accelerators(), caps.whole_host, caps.host_ports)

    def catalog(self) -> ReadyCatalog:
        """The API call is made when `catalog` is called and the answer is an
        already complete future; a call that fails answers an error."""
        ref state = self._state[]
        var types = List[InstanceTypeOffer]()
        try:
            types = state.api.instance_types()
        except why:
            return ReadyCatalog.failed(ProviderError(String(why)))
        var found = select_offers(state.options, types, state.config.region_codes)
        for fault in found.faults:
            warn(fault)
        state.records_lock.lock()
        state.records.offered(found.offers)
        state.records_lock.unlock()
        return ReadyCatalog.offers(found.offers.copy())

    def capacity(self) -> Capacity:
        """From what the provider last listed, launched, released and read by
        id; `can_add` is what `max_machines` leaves once the launch guard's
        count is taken off it (ours and not terminated, the suspects, the
        launches with no answer and the extras)."""
        ref state = self._state[]
        state.records_lock.lock()
        var found = state.records.capacity(state.config.max_machines)
        state.records_lock.unlock()
        return found^

    def checks(self) -> List[CheckResult]:
        """The live checks: the `types` rows, the ssh key and the firewall,
        asked with list calls only."""
        ref state = self._state[]
        return live_checks(state.api, state.config, state.options)

    def host_prep(self, offer: Offer) -> List[BootStep]:
        """The boot steps of a host of `offer`."""
        ref state = self._state[]
        return steps(state.config.scratch_size_gib, offer.disk_bytes)

    def payload_limit(self) -> Int:
        """`PAYLOAD_LIMIT`."""
        return PAYLOAD_LIMIT

    # `request.lifetime_ms` is not read: Lambda has no run-duration limit, and
    # `shutdown -h` on the instance leaves billing on. So on Lambda nothing bounds
    # the cost if the scheduler is dead; only `max_age` with a live scheduler
    # does. The server-dead bound needs a provider whose cloud enforces the
    # lifetime.
    def acquire(self, request: AcquireRequest) -> Acquired:
        """Launches one instance for `request`, or finds the one an earlier
        acquire of its id launched: the guards, then the preparation, then the
        launch under the launch lock."""
        ref state = self._state[]
        if not state.config.enabled:
            return _refuse(RefusalCode.Denied, Reason.Disabled())
        if not request.offer.zone or not state.options.get(request.offer.id):
            return _refuse(RefusalCode.Shape, Reason.NotAllowed())
        var zone = request.offer.zone.value()
        if not state.owner.owns_name(request.name):
            return _refuse(RefusalCode.Shape, Reason.Name())
        var size = request.payload.byte_length()
        var limit = self.payload_limit()
        if size > limit:
            return _refuse(RefusalCode.Shape, Reason.PayloadTooLarge(size, limit))
        if state.config.region_codes:
            var inside = False
            for region in state.config.region_codes.value():
                if region == zone:
                    inside = True
            if not inside:
                return _refuse(RefusalCode.Shape, Reason.NotAllowed())
        var launch = LaunchRequest(
            region=String(),
            instance_type=String(),
            ssh_key=String(),
            name=String(),
            tags=List[Tag](),
            user_data=Optional[Secret](),
            firewall_ruleset_ids=List[String](),
        )
        try:
            launch = self._launch_request(request, zone)
        except why:
            return _refuse(RefusalCode.Shape, Reason.Label(String(why)))
        if state.config.mode == Mode.DryRun:
            # Once at info level, then quietly: a pool asks again every tick.
            var text = "dry run: a launch would be sent: type " + launch.instance_type + " in " + launch.region + " named " + launch.name
            if state.first_dry_run():
                info(text + " with " + String(len(launch.tags)) + " tags")
            else:
                debug(text)
            return _refuse(RefusalCode.Denied, Reason.DryRun())
        var stopped = self._prepare(launch, request)
        if stopped:
            return stopped.take()
        state.launch_lock.lock()
        var gate = Launching()
        swap(gate, state.gate)
        var answer = self._launch_locked(gate, request, launch)
        state.remember(gate, answer)
        swap(gate, state.gate)
        state.launch_lock.unlock()
        return answer^

    def list(self) raises ProviderError -> List[Held]:
        """The instances that are wholly ours, with their states. A list that
        cannot be had is an error, never an empty list."""
        ref state = self._state[]
        var rows = List[Instance]()
        try:
            rows = state.api.list_instances()
        except why:
            raise ProviderError(String(why))
        state.saw(rows)
        var ours = List[Held]()
        for row in rows:
            if state.owner.claim(row) == Claim.Ours:
                ours.append(held_of(row))
        return ours^

    def release(self, id: HostRef) -> Released:
        """Terminates one instance, if it is ours, and reads it back. A
        reference that is no instance id is `Refused(Foreign)` and the API is
        asked nothing."""
        ref state = self._state[]
        var released = state.release_id(id)
        state.records_lock.lock()
        state.records.released(id, released)
        state.records_lock.unlock()
        return released^

    def unresolved(self) -> List[AcquireId]:
        """The acquire ids of launches that got no answer and may have
        landed."""
        ref state = self._state[]
        state.launch_lock.lock()
        var ids = List[AcquireId]()
        for entry in state.gate.unknown:
            try:
                ids.append(AcquireId.new(entry.acquire))
            except:
                pass
        state.launch_lock.unlock()
        return ids^

    def observe(self, id: HostRef) -> Observed:
        """A reference that is no id of the API is not read and is `Unknown`; a
        404 is `Absent` only once a list has worked."""
        ref state = self._state[]
        var instance = Optional[InstanceId]()
        try:
            instance = Optional[InstanceId](InstanceId.new(id.as_str()))
        except:
            return Observed.Unknown()
        var observed = Observed.Unknown()
        try:
            observed = Observed.Present(state.api.get_instance(instance.value()).status.copy())
        except why:
            if state.trust_absent(why):
                observed = Observed.Absent()
        state.records_lock.lock()
        state.records.observed(id, observed)
        state.records_lock.unlock()
        return observed^

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        """The instance launched, or listed, under the hello's name, which must
        be one this scheduler derives: with the hello's instance id when it
        carries one, else the one such instance that is not ending (none when
        several are)."""
        ref state = self._state[]
        var name = HostName.parse(state.config.scheduler, hello.name)
        if not name:
            return None
        state.records_lock.lock()
        var found = state.records.verify(name.value(), hello.instance_id)
        state.records_lock.unlock()
        return found^
