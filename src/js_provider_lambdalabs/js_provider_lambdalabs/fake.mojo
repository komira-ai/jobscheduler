# =============================================================================
# fake.mojo: `LambdaApi` over memory, for tests of code that calls the API: the
# same answers the real client gives, with failures scripted per call.
#
# The port of the part of `fake.rs` of the Rust crate js-provider-lambdalabs
# that the four calls of this slice use. Not here (step J30): the launch, the
# firewall rulesets, the ssh keys, `fail_next_call`, `lose_response`,
# `launch_creates`, `update_instance` and the records of a launch. The nine
# `Call`s are all here, so a count of a call this slice never makes reads 0.
#
# What differs from the Rust crate: a `FakeLambda` is a handle over one state
# (`ArcPointer`, guarded by a komira `SpinMutex`), and a copy of it is the same
# account: the caller keeps one while the code under test holds another.
# =============================================================================

from std.memory import ArcPointer

from js_elastic import HostStatus
from sync import SpinMutex

from .api import LambdaApi
from .error import ApiError, ErrorCode
from .model import Instance, InstanceId, InstanceTypeOffer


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
    # `launch` (step J30).
    comptime Launch = Call(_v=3)
    # `terminate`.
    comptime Terminate = Call(_v=4)
    # `list_firewall_rulesets` (step J30).
    comptime ListFirewallRulesets = Call(_v=5)
    # `create_firewall_ruleset` (step J30).
    comptime CreateFirewallRuleset = Call(_v=6)
    # `list_ssh_keys` (step J30).
    comptime ListSshKeys = Call(_v=7)
    # `create_ssh_key` (step J30).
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

    def __init__(out self):
        self.mutex = SpinMutex()
        self.offers = List[InstanceTypeOffer]()
        self.instances = List[Instance]()
        self.faults = List[List[Optional[ApiError]]]()
        for _ in range(_CALLS):
            self.faults.append(List[Optional[ApiError]]())
        self.effect = TerminateEffect.Terminating
        self.calls = List[Call]()


def _missing() -> ApiError:
    """What the API says of an instance it does not hold: 404 with
    `global/object-does-not-exist`."""
    return ApiError.Api(404, ErrorCode.ObjectDoesNotExist(), Optional[String]())


def _enter(mut state: _State, call: Call) -> Optional[ApiError]:
    """Records `call` and returns its scripted failure, if one is due."""
    state.calls.append(call)
    if len(state.faults[call._v]) == 0:
        return None
    return state.faults[call._v].pop(0)


def _find(state: _State, id: InstanceId) -> Int:
    """The place of the instance `id`, or -1."""
    for i in range(len(state.instances)):
        if state.instances[i].id == id:
            return i
    return -1


struct FakeLambda(LambdaApi, Copyable, Movable):
    """An account in memory. A read of an instance it does not hold fails as
    the real API does: 404 with `global/object-does-not-exist`; so does a
    terminate of one."""

    var _state: ArcPointer[_State]

    def __init__(out self):
        """An account with no instance types and no instances."""
        self._state = ArcPointer[_State](_State())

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
        state.mutex.unlock()
        if failure:
            raise failure.take()
        return ended^
