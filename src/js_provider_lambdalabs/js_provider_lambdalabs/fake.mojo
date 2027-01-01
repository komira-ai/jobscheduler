# =============================================================================
# fake.mojo: `LambdaApi` over memory, for tests of code that calls the API: the
# same answers the real client gives, with failures scripted per call.
#
# The port of `fake.rs` of the Rust crate js-provider-lambdalabs.
#
# What differs from the Rust crate: a `FakeLambda` is a handle over one state
# (`ArcPointer`, guarded by a komira `SpinMutex`), and a copy of it is the same
# account: the caller keeps one while the code under test holds another;
# `update_instance` takes the two edits tests make (status, public address)
# where Rust takes a closure.
# =============================================================================

from std.memory import ArcPointer

from js_elastic import HostStatus
from js_types._debug import debug_quoted
from sync import SpinMutex

from .api import LambdaApi
from .error import ApiError, ErrorCode
from .model import FirewallRuleset, Instance, InstanceId, InstanceTypeOffer, LaunchRequest, SshKey


@fieldwise_init
struct Call(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """One of the calls of the API."""

    var _v: Int

    # `instance_types`.
    comptime InstanceTypes = Call(_v=0)
    # `list_instances`.
    comptime ListInstances = Call(_v=1)
    # `get_instance`.
    comptime GetInstance = Call(_v=2)
    # `launch`.
    comptime Launch = Call(_v=3)
    # `terminate`.
    comptime Terminate = Call(_v=4)
    # `list_firewall_rulesets`.
    comptime ListFirewallRulesets = Call(_v=5)
    # `create_firewall_ruleset`.
    comptime CreateFirewallRuleset = Call(_v=6)
    # `list_ssh_keys`.
    comptime ListSshKeys = Call(_v=7)
    # `create_ssh_key`.
    comptime CreateSshKey = Call(_v=8)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        var names: List[String] = [
            "InstanceTypes",
            "ListInstances",
            "GetInstance",
            "Launch",
            "Terminate",
            "ListFirewallRulesets",
            "CreateFirewallRuleset",
            "ListSshKeys",
            "CreateSshKey",
        ]
        writer.write(names[self._v])


struct LaunchRecord(Copyable, Movable, Writable):
    """What one launch call asked for, as the account saw it. Its text form says
    that user data was sent and how long it was, never what it said; the text
    comes out only through `user_data`, for a test that checks what the machine
    receives."""

    # The region's code.
    var region: String
    # The instance type's name.
    var instance_type: String
    # The name of the ssh key.
    var ssh_key: String
    # The instance's name.
    var name: String
    # The ids of the firewall rulesets asked for.
    var firewall_ruleset_ids: List[String]
    var _user_data: Optional[String]

    def __init__(
        out self,
        var region: String,
        var instance_type: String,
        var ssh_key: String,
        var name: String,
        var firewall_ruleset_ids: List[String],
        var user_data: Optional[String],
    ):
        self.region = region^
        self.instance_type = instance_type^
        self.ssh_key = ssh_key^
        self.name = name^
        self.firewall_ruleset_ids = firewall_ruleset_ids^
        self._user_data = user_data^

    def user_data(self) -> Optional[String]:
        """The user data the launch carried, if any. Call it only to check
        delivery."""
        return self._user_data.copy()

    def write_to(self, mut writer: Some[Writer]):
        """Writes the record as Rust's `Debug` does, with the length of the user
        data in place of its text."""
        writer.write(
            "LaunchRecord { region: ",
            debug_quoted(self.region),
            ", instance_type: ",
            debug_quoted(self.instance_type),
            ", ssh_key: ",
            debug_quoted(self.ssh_key),
            ", name: ",
            debug_quoted(self.name),
            ", firewall_ruleset_ids: [",
        )
        for i in range(len(self.firewall_ruleset_ids)):
            if i > 0:
                writer.write(", ")
            writer.write(debug_quoted(self.firewall_ruleset_ids[i]))
        writer.write("], user_data_bytes: ")
        if self._user_data:
            writer.write("Some(", self._user_data.value().byte_length(), ")")
        else:
            writer.write("None")
        writer.write(" }")


@fieldwise_init
struct TerminateEffect(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What a terminate call does to the instance it is given."""

    var _v: Int

    # The instance becomes `terminating` and the answer lists it.
    comptime Terminating = TerminateEffect(_v=0)
    # The instance is gone at once (a later read answers 404) and the answer
    # lists it.
    comptime Removed = TerminateEffect(_v=1)
    # Nothing happens and the answer lists nothing, as a 200 with an empty
    # list.
    comptime Nothing = TerminateEffect(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self._v == 0:
            writer.write("Terminating")
        elif self._v == 1:
            writer.write("Removed")
        else:
            writer.write("Nothing")


comptime _CALLS: Int = 9


struct _State(Movable):
    """The account and what was scripted for it, shared by the handles."""

    var mutex: SpinMutex
    var offers: List[InstanceTypeOffer]
    var instances: List[Instance]
    # Per call, the outcomes scripted for its next calls, first first: an error
    # to raise, or none to let the call through.
    var faults: List[List[Optional[ApiError]]]
    var effect: TerminateEffect
    var calls: List[Call]
    # The failure of the next call of any kind, before the ones scripted per
    # call.
    var next: Optional[ApiError]
    # Per call, the errors of the next calls that take effect and then fail.
    var lost: List[List[ApiError]]
    var launch_counts: List[Int]
    var launched: Int
    var rulesets: List[FirewallRuleset]
    var ssh_keys: List[SshKey]
    var launches: List[LaunchRecord]
    var made: Int

    def __init__(out self):
        self.mutex = SpinMutex()
        self.offers = List[InstanceTypeOffer]()
        self.instances = List[Instance]()
        self.faults = List[List[Optional[ApiError]]]()
        for _ in range(_CALLS):
            self.faults.append(List[Optional[ApiError]]())
        self.effect = TerminateEffect.Terminating
        self.calls = List[Call]()
        self.next = Optional[ApiError]()
        self.lost = List[List[ApiError]]()
        for _ in range(_CALLS):
            self.lost.append(List[ApiError]())
        self.launch_counts = List[Int]()
        self.launched = 0
        self.rulesets = List[FirewallRuleset]()
        self.ssh_keys = List[SshKey]()
        self.launches = List[LaunchRecord]()
        self.made = 0


def _refusal(status: Int, var code: ErrorCode) -> ApiError:
    """An answer of the API that says no."""
    return ApiError.Api(status, code^, Optional[String]())


def _made_id(mut state: _State, prefix: String) -> String:
    """The next id the account makes, such as `ruleset0001`."""
    state.made += 1
    var digits = String(state.made)
    while digits.byte_length() < 4:
        var joined = "0" + digits
        digits = joined^
    return prefix + digits


def _missing() -> ApiError:
    """What the API says of an instance it does not hold: 404 with
    `global/object-does-not-exist`."""
    return ApiError.Api(404, ErrorCode.ObjectDoesNotExist(), Optional[String]())


def _enter(mut state: _State, call: Call) -> Optional[ApiError]:
    """Records `call` and returns its scripted failure, if one is due."""
    state.calls.append(call)
    if state.next:
        var error = state.next.take()
        return Optional[ApiError](error^)
    if len(state.faults[call._v]) == 0:
        return None
    return state.faults[call._v].pop(0)


def _find(state: _State, id: InstanceId) -> Int:
    """The place of the instance `id`, or -1."""
    for i in range(len(state.instances)):
        if state.instances[i].id == id:
            return i
    return -1


def _launch(mut state: _State, request: LaunchRequest, mut ids: List[InstanceId]) -> Optional[ApiError]:
    """The launch itself, under the lock: the checks of the API, the records
    and the instances; the error of a lost answer when one is due."""
    var known = False
    var available = False
    for offer in state.offers:
        if offer.name == request.instance_type:
            known = True
            available = offer.available_in(request.region)
            break
    if not known:
        return Optional[ApiError](_missing())
    if not available:
        return Optional[ApiError](_refusal(400, ErrorCode.InsufficientCapacity()))
    if request.name.byte_length() == 0 or request.name.byte_length() > 64:
        return Optional[ApiError](_refusal(400, ErrorCode.InvalidParameters()))
    for wanted in request.firewall_ruleset_ids:
        var found = False
        for ruleset in state.rulesets:
            if ruleset.id == wanted and ruleset.region == request.region:
                found = True
        if not found:
            return Optional[ApiError](_missing())
    var data = Optional[String]()
    if request.user_data:
        data = Optional[String](request.user_data.value().expose())
    state.launches.append(
        LaunchRecord(
            request.region,
            request.instance_type,
            request.ssh_key,
            request.name,
            request.firewall_ruleset_ids.copy(),
            data^,
        )
    )
    var count = 1
    if len(state.launch_counts) > 0:
        count = state.launch_counts.pop(0)
    for _ in range(count):
        state.launched += 1
        var digits = String(state.launched)
        while digits.byte_length() < 4:
            var joined = "0" + digits
            digits = joined^
        var id = InstanceId.made("fake" + digits)
        state.instances.append(
            Instance(
                id=id.copy(),
                name=Optional[String](request.name),
                status=HostStatus.Booting(),
                region=request.region,
                instance_type=request.instance_type,
                ip=Optional[String](),
                private_ip=Optional[String](),
                hostname=Optional[String](),
                first_healthy=Optional[Int64](),
                tags=request.tags.copy(),
            )
        )
        ids.append(id^)
    if len(state.lost[Call.Launch._v]) > 0:
        return Optional[ApiError](state.lost[Call.Launch._v].pop(0))
    return None


struct FakeLambda(LambdaApi, Copyable, Movable):
    """An account in memory. A read of an instance it does not hold fails as
    the real API does: 404 with `global/object-does-not-exist`; so does a
    terminate of one."""

    var _state: ArcPointer[_State]

    def __init__(out self):
        """An account with no instance types and no instances."""
        self._state = ArcPointer[_State](_State())

    def add_firewall_ruleset(self, name: String, region: String, rules: Int) -> String:
        """Adds a firewall ruleset named `name` in `region` holding `rules`
        rules, and returns its id."""
        ref state = self._state[]
        state.mutex.lock()
        var id = _made_id(state, "ruleset")
        state.rulesets.append(FirewallRuleset(id=id, name=name, region=region, rules=rules))
        state.mutex.unlock()
        return id^

    def set_firewall_rules(self, id: String, rules: Int):
        """Sets the number of rules the ruleset `id` holds, as if a rule were
        added to it (or removed) after it was made. An id the account does not
        hold changes nothing."""
        ref state = self._state[]
        state.mutex.lock()
        for i in range(len(state.rulesets)):
            if state.rulesets[i].id == id:
                state.rulesets[i].rules = rules
        state.mutex.unlock()

    def firewall_rulesets(self) -> List[FirewallRuleset]:
        """The firewall rulesets held now."""
        ref state = self._state[]
        state.mutex.lock()
        var held = state.rulesets.copy()
        state.mutex.unlock()
        return held^

    def add_ssh_key(self, name: String):
        """Adds an ssh key named `name`."""
        ref state = self._state[]
        state.mutex.lock()
        var id = _made_id(state, "key")
        state.ssh_keys.append(SshKey(id=id^, name=name))
        state.mutex.unlock()

    def ssh_keys(self) -> List[SshKey]:
        """The ssh keys held now."""
        ref state = self._state[]
        state.mutex.lock()
        var held = state.ssh_keys.copy()
        state.mutex.unlock()
        return held^

    def launches(self) -> List[LaunchRecord]:
        """The launch calls that took effect so far, in order, with what each
        asked for."""
        ref state = self._state[]
        state.mutex.lock()
        var held = state.launches.copy()
        state.mutex.unlock()
        return held^

    def launched(self) -> Int:
        """How many instances launch calls have started so far."""
        ref state = self._state[]
        state.mutex.lock()
        var n = state.launched
        state.mutex.unlock()
        return n

    def fail_next_call(self, var error: ApiError):
        """Makes the next call, of whatever kind, fail with `error` and take no
        effect, before any failure scripted for its kind (which then falls on
        the call after)."""
        ref state = self._state[]
        state.mutex.lock()
        state.next = Optional[ApiError](error^)
        state.mutex.unlock()

    def lose_response(self, call: Call, var error: ApiError):
        """Makes the next `call` (a launch or a terminate) that has no earlier
        such script take effect and then fail with `error`, as a call whose
        answer was lost does."""
        ref state = self._state[]
        state.mutex.lock()
        state.lost[call._v].append(error^)
        state.mutex.unlock()

    def launch_creates(self, count: Int):
        """Makes the next launch start `count` instances instead of one (none,
        or several)."""
        ref state = self._state[]
        state.mutex.lock()
        state.launch_counts.append(count)
        state.mutex.unlock()

    def update_instance(self, id: InstanceId, status: Optional[HostStatus], ip: Optional[String]):
        """Changes the status and the public address of the instance `id` in
        place, if the account holds it, as an edit made in the provider's
        console would; an edit that is none leaves the field as it is."""
        ref state = self._state[]
        state.mutex.lock()
        var at = _find(state, id)
        if at >= 0:
            if status:
                state.instances[at].status = status.value().copy()
            if ip:
                state.instances[at].ip = ip.copy()
        state.mutex.unlock()

    def set_offers(self, var offers: List[InstanceTypeOffer]):
        """Replaces the instance types the account offers."""
        ref state = self._state[]
        state.mutex.lock()
        state.offers = offers^
        state.mutex.unlock()

    def add_instance(self, var instance: Instance):
        """Adds an instance, after the ones already held."""
        ref state = self._state[]
        state.mutex.lock()
        state.instances.append(instance^)
        state.mutex.unlock()

    def fail_next(self, call: Call, var error: ApiError):
        """Makes the next `call` that has no earlier scripted outcome fail
        with `error`; outcomes are used in the order they were scripted."""
        ref state = self._state[]
        state.mutex.lock()
        state.faults[call._v].append(Optional[ApiError](error^))
        state.mutex.unlock()

    def pass_next(self, call: Call):
        """Lets the next `call` that has no earlier scripted outcome succeed,
        so that a failure scripted after it falls on the call after."""
        ref state = self._state[]
        state.mutex.lock()
        state.faults[call._v].append(Optional[ApiError]())
        state.mutex.unlock()

    def set_terminate_effect(self, effect: TerminateEffect):
        """Sets what terminate calls do from now on."""
        ref state = self._state[]
        state.mutex.lock()
        state.effect = effect
        state.mutex.unlock()

    def set_status(self, id: InstanceId, var status: HostStatus):
        """Sets the status of the instance `id`, if the account holds it."""
        ref state = self._state[]
        state.mutex.lock()
        var at = _find(state, id)
        if at >= 0:
            state.instances[at].status = status^
        state.mutex.unlock()

    def replace_instance(self, id: InstanceId, var instance: Instance):
        """Replaces the instance `id` with `instance`, in place, if the account
        holds it, as an edit made in the provider's console would."""
        ref state = self._state[]
        state.mutex.lock()
        var at = _find(state, id)
        if at >= 0:
            state.instances[at] = instance^
        state.mutex.unlock()

    def remove_instance(self, id: InstanceId):
        """Drops the instance `id`, so that a read of it answers 404."""
        ref state = self._state[]
        state.mutex.lock()
        var at = _find(state, id)
        if at >= 0:
            _ = state.instances.pop(at)
        state.mutex.unlock()

    def instances(self) -> List[Instance]:
        """The instances held now."""
        ref state = self._state[]
        state.mutex.lock()
        var held = state.instances.copy()
        state.mutex.unlock()
        return held^

    def count(self, call: Call) -> Int:
        """How many times `call` was made."""
        ref state = self._state[]
        state.mutex.lock()
        var n = 0
        for made in state.calls:
            if made == call:
                n += 1
        state.mutex.unlock()
        return n

    def calls(self) -> List[Call]:
        """The calls made so far, in order, failed ones included."""
        ref state = self._state[]
        state.mutex.lock()
        var made = state.calls.copy()
        state.mutex.unlock()
        return made^

    def read_instances(self) raises ApiError -> List[Instance]:
        """`list_instances`."""
        return self.list_instances()

    def read_instance_types(self) raises ApiError -> List[InstanceTypeOffer]:
        """`instance_types`."""
        return self.instance_types()

    def instance_types(self) raises ApiError -> List[InstanceTypeOffer]:
        """The offers, ordered by name."""
        ref state = self._state[]
        state.mutex.lock()
        var failure = _enter(state, Call.InstanceTypes)
        var ordered = List[InstanceTypeOffer]()
        for offer in state.offers:
            var at = len(ordered)
            while at > 0 and ordered[at - 1].name > offer.name:
                at -= 1
            ordered.insert(at, offer.copy())
        state.mutex.unlock()
        if failure:
            raise failure.take()
        return ordered^

    def list_instances(self) raises ApiError -> List[Instance]:
        """The instances, in the order they were added."""
        ref state = self._state[]
        state.mutex.lock()
        var failure = _enter(state, Call.ListInstances)
        var held = state.instances.copy()
        state.mutex.unlock()
        if failure:
            raise failure.take()
        return held^

    def get_instance(self, id: InstanceId) raises ApiError -> Instance:
        """The instance `id`, or the 404 of an instance the account does not
        hold."""
        ref state = self._state[]
        state.mutex.lock()
        var failure = _enter(state, Call.GetInstance)
        var at = _find(state, id)
        var found = Optional[Instance]()
        if at >= 0:
            found = Optional[Instance](state.instances[at].copy())
        state.mutex.unlock()
        if failure:
            raise failure.take()
        if not found:
            raise _missing()
        return found.take()

    def terminate(self, id: InstanceId) raises ApiError -> List[InstanceId]:
        """Terminates the instance `id` as the effect set says, and answers
        the ids it lists; an instance the account does not hold is the 404."""
        ref state = self._state[]
        state.mutex.lock()
        var failure = _enter(state, Call.Terminate)
        var ended = List[InstanceId]()
        var at = _find(state, id)
        if not failure:
            if at < 0:
                failure = Optional[ApiError](_missing())
            elif state.effect == TerminateEffect.Terminating:
                state.instances[at].status = HostStatus.Terminating()
                ended.append(id.copy())
            elif state.effect == TerminateEffect.Removed:
                _ = state.instances.pop(at)
                ended.append(id.copy())
            if not failure and state.effect != TerminateEffect.Nothing and len(state.lost[Call.Terminate._v]) > 0:
                failure = Optional[ApiError](state.lost[Call.Terminate._v].pop(0))
        state.mutex.unlock()
        if failure:
            raise failure.take()
        return ended^

    def launch(self, request: LaunchRequest) raises ApiError -> List[InstanceId]:
        """Starts the instances the account is told to, as the real API checks:
        a type it does not offer is the 404, a region without capacity is
        `insufficient-capacity`, a name that is empty or over 64 bytes is
        `invalid-parameters` and a ruleset the region does not hold is the
        404."""
        ref state = self._state[]
        state.mutex.lock()
        var failure = _enter(state, Call.Launch)
        var ids = List[InstanceId]()
        if not failure:
            failure = _launch(state, request, ids)
        state.mutex.unlock()
        if failure:
            raise failure.take()
        return ids^

    def list_firewall_rulesets(self) raises ApiError -> List[FirewallRuleset]:
        """The rulesets, in the order they were made."""
        ref state = self._state[]
        state.mutex.lock()
        var failure = _enter(state, Call.ListFirewallRulesets)
        var held = state.rulesets.copy()
        state.mutex.unlock()
        if failure:
            raise failure.take()
        return held^

    def create_firewall_ruleset(self, region: String, name: String) raises ApiError -> FirewallRuleset:
        """Makes a ruleset with no rules; a name taken in the region is 409 and
        one that is empty or over 64 bytes is 400."""
        ref state = self._state[]
        state.mutex.lock()
        var failure = _enter(state, Call.CreateFirewallRuleset)
        var made = Optional[FirewallRuleset]()
        if not failure:
            var taken = False
            for ruleset in state.rulesets:
                if ruleset.name == name and ruleset.region == region:
                    taken = True
            if taken or name.byte_length() == 0 or name.byte_length() > 64:
                failure = Optional[ApiError](_refusal(409 if taken else 400, ErrorCode.InvalidParameters()))
            else:
                var ruleset = FirewallRuleset(id=_made_id(state, "ruleset"), name=name, region=region, rules=0)
                state.rulesets.append(ruleset.copy())
                made = Optional[FirewallRuleset](ruleset^)
        state.mutex.unlock()
        if failure:
            raise failure.take()
        return made.take()

    def list_ssh_keys(self) raises ApiError -> List[SshKey]:
        """The keys, in the order they were made."""
        ref state = self._state[]
        state.mutex.lock()
        var failure = _enter(state, Call.ListSshKeys)
        var held = state.ssh_keys.copy()
        state.mutex.unlock()
        if failure:
            raise failure.take()
        return held^

    def create_ssh_key(self, name: String) raises ApiError -> SshKey:
        """Makes a key; a name that is empty, over 64 bytes or taken is 400."""
        ref state = self._state[]
        state.mutex.lock()
        var failure = _enter(state, Call.CreateSshKey)
        var made = Optional[SshKey]()
        if not failure:
            var taken = False
            for key in state.ssh_keys:
                if key.name == name:
                    taken = True
            if taken or name.byte_length() == 0 or name.byte_length() > 64:
                failure = Optional[ApiError](_refusal(400, ErrorCode.InvalidParameters()))
            else:
                var key = SshKey(id=_made_id(state, "key"), name=name)
                state.ssh_keys.append(key.copy())
                made = Optional[SshKey](key^)
        state.mutex.unlock()
        if failure:
            raise failure.take()
        return made.take()
