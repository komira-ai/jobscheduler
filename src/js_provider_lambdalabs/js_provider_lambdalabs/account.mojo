# =============================================================================
# account.mojo: the sweep of an account and the release of one instance.
#
# The port of the parts of `provider.rs` of the Rust crate
# js-provider-lambdalabs that the `Aborter` stands on: `LambdaProvider::sweep`,
# `release_instance`, `trust_absent` and the `probed` flag, as free functions
# (the provider itself is step J30).
# =============================================================================

from js_elastic import AcquireId, Claim, Held, HostRef, HostStatus, Released

from .api import LambdaApi, LambdaRead
from .error import ApiError
from .model import Instance, InstanceId
from .own import Owner, held_of


struct Sweep(Copyable, Movable):
    """What a sweep found, as `Held` machines."""

    # Ours, running, and nobody waits for them.
    var orphans: List[Held]
    # Ours, being terminated or preempted.
    var ending: List[Held]
    # Carrying some of our marks, not all.
    var suspects: List[Held]

    def __init__(out self):
        self.orphans = List[Held]()
        self.ending = List[Held]()
        self.suspects = List[Held]()


def sweep[A: LambdaRead](api: A, owner: Owner, booked: List[AcquireId]) raises ApiError -> Sweep:
    """Lists what this scheduler has launched or half-launched and reports it.
    Report only: nothing is terminated. `booked` are the acquire ids somebody
    waits for.

    Raises `ApiError` when the list cannot be had whole."""
    var found = Sweep()
    var rows = api.read_instances()
    for instance in rows:
        if instance.status == HostStatus.Terminated():
            continue
        var held = held_of(instance)
        var claim = owner.claim(instance)
        if claim == Claim.Foreign:
            continue
        if claim == Claim.Suspect:
            found.suspects.append(held^)
            continue
        if instance.status == HostStatus.Terminating() or instance.status == HostStatus.Preempted():
            found.ending.append(held^)
            continue
        var waited_for = False
        for acquire in booked:
            if acquire.as_str() == held.acquire:
                waited_for = True
        if not waited_for:
            found.orphans.append(held^)
    return found^


def trust_absent[A: LambdaRead](api: A, error: ApiError, mut probed: Bool) -> Bool:
    """Trusts a 404 on a read by id only after a list has worked: a key that
    cannot see instances must not read them as gone. `probed` remembers that
    one has."""
    if not error.is_absent():
        return False
    if probed:
        return True
    var worked = True
    try:
        _ = api.read_instances()
    except:
        worked = False
    probed = worked
    return worked


def release[A: LambdaApi](api: A, owner: Owner, mut probed: Bool, id: HostRef) -> Released:
    """Terminates one instance, if it is ours, and reads it back. A reference
    that is no instance id is `Refused(Foreign)` and the API is asked nothing;
    an instance that is not wholly ours is `Refused` with its claim and
    nothing is terminated; the instance read back as gone, as terminating, or
    not at all is `Gone`, `Terminating` or `Unknown`."""
    var wanted = Optional[InstanceId]()
    try:
        wanted = Optional[InstanceId](InstanceId.new(id.as_str()))
    except:
        return Released.Refused(Claim.Foreign)
    var instance_id = wanted.take()
    var first = Optional[Instance]()
    try:
        first = Optional[Instance](api.get_instance(instance_id))
    except error:
        if trust_absent(api, error, probed):
            return Released.Gone()
        return Released.Unknown()
    var claim = owner.claim(first.value())
    if claim != Claim.Ours:
        return Released.Refused(claim)
    # Tags can change between this read and the terminate below. The window is
    # one request wide and is accepted.
    var confirmed = False
    try:
        var ended = api.terminate(instance_id)
        for each in ended:
            if each == instance_id:
                confirmed = True
    except:
        # A failed terminate is judged by the read back.
        confirmed = False
    var after = Optional[Instance]()
    try:
        after = Optional[Instance](api.get_instance(instance_id))
    except error:
        if trust_absent(api, error, probed):
            return Released.Gone()
        return Released.Unknown()
    var status = after.value().status.copy()
    if status == HostStatus.Terminating() or status == HostStatus.Terminated() or confirmed:
        return Released.Terminating(status^)
    return Released.Unknown()
