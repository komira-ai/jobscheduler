# =============================================================================
# provider_launch.mojo: the launch side of the provider: the walk over the
# pages of a list, the read of one instance, the release of one, and the
# launch guard that sends the insert and reads what came of it.
#
# The port of the functions of `provider.rs` of the Rust crate js-provider-gce
# that the acquire and the release use (`walk`, `find`, `release_instance`,
# `failed_operation`, `name_taken`, `launch_locked`, `scheduling`).
#
# What differs from the Rust crate: the functions take the shared state of the
# provider (`ProviderState`) and, for the launch, the table of inserts with no
# answer swapped out of it, so the table is held by the launch lock alone. A
# wait the provider answers is in milliseconds rounded up. A run duration is in
# whole seconds, rounded up.
# =============================================================================

from clock import Clock

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    Claim,
    Extra,
    Held,
    HostStatus,
    Observed,
    Reason,
    Refusal,
    RefusalCode,
    Released,
)

from .api import GceApi
from .error import ApiError
from .identity import IdentityVerifier
from .launch import (
    HostMaintenance,
    InsertRequest,
    Instance,
    InstanceId,
    InstanceKey,
    InstanceRef,
    Label,
    ListFilter,
    Operation,
    ProvisioningModel,
    Scheduling,
    TerminationAction,
    host_ref,
)
from .log import LogField, LogLevel
from .model import Zone
from .own import Owner
from .provider_state import ProviderState, Unknown, field, fields_of, held_of
from .refusal import launch_answer

comptime _NS_PER_MS: UInt64 = 1_000_000

comptime FOUND_ROW: Int = 0
"""A read found the instance."""
comptime FOUND_GONE: Int = 1
"""The cloud said it does not know the instance."""
comptime FOUND_UNKNOWN: Int = 2
"""A read got no answer."""


def refuse(code: RefusalCode, var reason: Reason) -> Acquired:
    """The answer that refuses with `code` for `reason`."""
    return Acquired.Refused(Refusal(code=code, reason=reason^))


def ns_of(ms: UInt64) -> UInt64:
    """`ms` milliseconds in nanoseconds, at most `UInt64.MAX`."""
    if ms > UInt64.MAX // _NS_PER_MS:
        return UInt64.MAX
    return ms * _NS_PER_MS


def ms_up(ns: UInt64) -> UInt64:
    """`ns` nanoseconds in milliseconds, rounded up."""
    var sum = ns + (_NS_PER_MS - 1) if ns <= UInt64.MAX - (_NS_PER_MS - 1) else UInt64.MAX
    return sum // _NS_PER_MS


struct Found(Movable):
    """What a read of one instance found."""

    # `FOUND_ROW`, `FOUND_GONE` or `FOUND_UNKNOWN`.
    var kind: Int
    # The instance, in the status the cloud shows, when `kind` is a row.
    var row: Optional[Instance]

    def __init__(out self, kind: Int, var row: Optional[Instance]):
        self.kind = kind
        self.row = row^

    def observed(self) -> Observed:
        """What the scheduler reads from this."""
        if self.kind == FOUND_ROW:
            return Observed.Present(self.row.value().status.status())
        if self.kind == FOUND_GONE:
            return Observed.Absent()
        return Observed.Unknown()


def walk[
    A: GceApi, K: Clock & Copyable, V: IdentityVerifier
](mut state: ProviderState[A, K, V], var labels: List[Label]) raises ApiError -> List[Instance]:
    """Every instance of the project that carries `labels`, page by page to the
    end.

    Raises the error of the first page that fails, and `ApiError.Incomplete`
    when a page names a scope it could not reach or the cloud answers the token
    it was just given."""
    var filter = ListFilter(state.config.project.copy(), labels^, Optional[String]())
    var all = List[Instance]()
    while True:
        var page = state.api.list_instances(filter)
        if page.unreachable:
            raise ApiError.Incomplete()
        all.extend(page.items.copy())
        if not page.next_page_token:
            return all^
        var next = page.next_page_token.value()
        if filter.page_token and filter.page_token.value() == next:
            raise ApiError.Incomplete()
        filter.page_token = Optional[String](next^)


def instance_ref[
    A: GceApi, K: Clock & Copyable, V: IdentityVerifier
](state: ProviderState[A, K, V], var zone: Zone, var instance: InstanceKey) -> InstanceRef:
    """The reference of `instance` in `zone` of the project."""
    return InstanceRef(state.config.project.copy(), zone^, instance^)


def find[
    A: GceApi, K: Clock & Copyable, V: IdentityVerifier
](mut state: ProviderState[A, K, V], reference: InstanceRef) -> Found:
    """Reads one instance."""
    try:
        return Found(FOUND_ROW, Optional[Instance](state.api.get_instance(reference)))
    except error:
        if error.is_not_found():
            return Found(FOUND_GONE, None)
        state.say(
            LogLevel.Warn,
            "the read of an instance failed",
            fields_of(field("error", String(error)), field("instance", reference.instance.as_str())),
        )
        return Found(FOUND_UNKNOWN, None)


def release_instance[
    A: GceApi, K: Clock & Copyable, V: IdentityVerifier
](mut state: ProviderState[A, K, V], var zone: Zone, var id: InstanceId) -> Released:
    """Deletes one instance, if it is ours, and reads it back."""
    var reference = instance_ref(state, zone^, InstanceKey.Id(id^))
    var before = find(state, reference)
    if before.kind == FOUND_GONE:
        return Released.Gone()
    if before.kind == FOUND_UNKNOWN:
        return Released.Unknown()
    var claim = state.owner.claim(before.row.value())
    if claim != Claim.Ours:
        return Released.Refused(claim)
    # Labels can change between this read and the delete below. The window is
    # one request wide and is accepted.
    try:
        _ = state.api.delete_instance(reference)
    except error:
        state.say(
            LogLevel.Warn,
            "the delete failed",
            fields_of(field("error", String(error)), field("instance", reference.instance.as_str())),
        )
        return Released.Unknown()
    var after = find(state, reference)
    if after.kind == FOUND_ROW:
        return Released.Terminating(after.row.value().status.status())
    if after.kind == FOUND_GONE:
        return Released.Gone()
    return Released.Unknown()


def failed_operation[
    A: GceApi, K: Clock & Copyable, V: IdentityVerifier
](mut state: ProviderState[A, K, V], mut unknown: Unknown, wanted: String, operation: Operation) -> Acquired:
    """The answer of an insert whose operation finished with an error: the
    first of its codes that is a refusal, else unknown. A refusal ends the
    acquire's hold."""
    var answer = Acquired.Unknown()
    var codes = String()
    for i in range(len(operation.error_codes)):
        var code = operation.error_codes[i].as_str()
        codes += code if i == 0 else String(", ", code)
        if answer.is_refused():
            continue
        var found = launch_answer(ApiError.answered(code))
        if found.is_refused():
            answer = found^
    if answer.is_refused():
        unknown.remove(wanted)
    state.say(LogLevel.Warn, "the insert's operation finished with an error", fields_of(field("codes", codes)))
    return answer^


def name_taken[
    A: GceApi, K: Clock & Copyable, V: IdentityVerifier
](mut state: ProviderState[A, K, V], mut unknown: Unknown, wanted: String, insert: InsertRequest) -> Acquired:
    """The answer of an insert the cloud refused because the name is taken:
    the instance of that name, read by name, when it is ours; refused when it
    carries only some of our marks; unknown when it cannot be read."""
    var reference = instance_ref(state, insert.zone.copy(), InstanceKey.Name(insert.name.copy()))
    var read = find(state, reference)
    if read.kind != FOUND_ROW:
        state.say(
            LogLevel.Warn,
            "the instance cannot be read; the name of the insert is taken",
            List[LogField](),
        )
        return Acquired.Unknown()
    var row = read.row.take()
    var claim = state.owner.claim(row)
    var held = held_of(row)
    var rows = List[Tuple[Claim, Held]]()
    rows.append((claim, held.copy()))
    state.note_seen(rows^)
    unknown.remove(wanted)
    if claim == Claim.Ours:
        return Acquired.Accepted(held^, List[Extra]())
    state.say(
        LogLevel.Error,
        "no launch: the instance of this name carries some of this scheduler's marks, not all",
        List[LogField](),
    )
    return refuse(RefusalCode.Denied, Reason.HalfMarked(1))


def launch_locked[
    A: GceApi, K: Clock & Copyable, V: IdentityVerifier
](
    mut state: ProviderState[A, K, V], mut unknown: Unknown, request: AcquireRequest, insert: InsertRequest
) -> Acquired:
    """The launch of `insert` for `request`, under the launch lock held with
    `unknown` swapped out of the state: it answers the machine a read of the
    acquire shows, defers while an earlier launch of it is unresolved, refuses
    at the cap and half-marked instances, and otherwise sends the insert and
    reads its operation once."""
    var wanted = request.acquire.as_str()
    var rows = List[Instance]()
    var labels = state.selecting(Optional[AcquireId](request.acquire.copy()))
    try:
        rows = walk(state, labels^)
    except error:
        state.say(
            LogLevel.Warn,
            "no launch: the instances of this acquire cannot be listed",
            fields_of(field("error", String(error))),
        )
        return Acquired.Unknown()
    var now = state.clock.now_ns()
    var hold = ns_of(state.config.hold_ms)
    unknown.retain(now, hold)
    state.note_unresolved(state.unresolved_names(unknown))
    var claimed = state.claimed(rows)
    var half = 0
    var earlier = Optional[Held]()
    for entry in claimed:
        if entry[1].status == HostStatus.Terminated():
            continue
        if entry[0] == Claim.Suspect:
            half += 1
        elif entry[0] == Claim.Ours and not earlier:
            earlier = Optional[Held](entry[1].copy())
    state.note_seen(claimed^)
    if half > 0:
        state.say(
            LogLevel.Error,
            "no launch: instances of this acquire carry some of this scheduler's marks, not all",
            fields_of(field("count", String(half))),
        )
        return refuse(RefusalCode.Denied, Reason.HalfMarked(half))
    if earlier:
        unknown.remove(wanted)
        return Acquired.Accepted(earlier.take(), List[Extra]())
    var sent = unknown.get(wanted)
    if sent:
        # An earlier insert of this acquire got no answer and no read shows it
        # yet: it may have landed. A second insert would be a second instance
        # under the same acquire id, and one `max_machines` does not count.
        var due = sent.value() + hold if sent.value() <= UInt64.MAX - hold else UInt64.MAX
        var wait = due - now if due > now else UInt64(0)
        state.say(
            LogLevel.Warn,
            "no launch: an earlier launch of this acquire is unresolved",
            fields_of(field("wait_ms", String(ms_up(wait)))),
        )
        return Acquired.Deferred(ms_up(wait))
    state.records_lock.lock()
    var counted = state.records.counted()
    state.records_lock.unlock()
    var max_machines = state.config.max_machines
    if counted >= max_machines:
        state.say(
            LogLevel.Warn,
            "no launch: max_machines is reached",
            fields_of(field("held", String(counted)), field("max_machines", String(max_machines))),
        )
        return refuse(RefusalCode.Denied, Reason.AtMaxMachines(counted, max_machines))
    unknown.put(wanted, now)
    state.say(
        LogLevel.Info,
        "inserting one instance",
        fields_of(
            field("machine_type", insert.machine_type.as_str()),
            field("zone", insert.zone.as_str()),
            field("name", insert.name.as_str()),
            field("model", insert.scheduling.provisioning_model.name()),
        ),
    )
    var inserted = Optional[Operation]()
    try:
        inserted = Optional[Operation](state.api.insert_instance(insert))
    except error:
        if error.is_already_exists():
            return name_taken(state, unknown, wanted, insert)
        var answer = launch_answer(error)
        if answer.is_refused():
            unknown.remove(wanted)
        state.say(LogLevel.Warn, "the insert failed", fields_of(field("error", String(error))))
        return answer^
    var operation = inserted.take()
    if operation.failed():
        return failed_operation(state, unknown, wanted, operation)
    # The insert's answer says the operation was accepted, not that it went
    # through: its outcome is read once.
    var answered = Optional[Operation]()
    try:
        answered = Optional[Operation](state.api.get_operation(operation.reference))
    except error:
        state.say(
            LogLevel.Warn,
            "the insert's operation cannot be read",
            fields_of(field("error", String(error))),
        )
        return Acquired.Unknown()
    var read = answered.take()
    if read.failed():
        return failed_operation(state, unknown, wanted, read)
    var target = read.target_id.copy()
    if not target:
        target = operation.target_id.copy()
    if not target:
        state.say(LogLevel.Warn, "the insert's operation names no instance", List[LogField]())
        return Acquired.Unknown()
    unknown.remove(wanted)
    var held = Held(
        id=host_ref(insert.zone, target.value()),
        acquire=wanted,
        name=Optional[String](insert.name.as_str()),
        offer=request.offer.id,
        zone=Optional[String](insert.zone.as_str()),
        status=HostStatus.Booting(),
        ends_unix_seconds=Optional[UInt64](),
    )
    state.records_lock.lock()
    state.records.launched(held)
    state.records_lock.unlock()
    return Acquired.Accepted(held^, List[Extra]())


def scheduling(model: ProvisioningModel, lifetime_ms: Optional[UInt64]) -> Scheduling:
    """The `scheduling` of an instance of `model`: no restart and termination
    on host maintenance for every instance, since a restarted machine would
    boot the agent a second time; deletion when the cloud ends it, for Spot (so
    a preempted machine does not linger as `TERMINATED`) and whenever the pool
    bounds its `lifetime_ms`, which becomes the run duration, in whole seconds
    rounded up."""
    var ends = model == ProvisioningModel.Spot or Bool(lifetime_ms)
    var action = Optional[TerminationAction]()
    if ends:
        action = Optional[TerminationAction](TerminationAction.Delete)
    var seconds = Optional[UInt64]()
    if lifetime_ms:
        var ms = lifetime_ms.value()
        seconds = Optional[UInt64](ms // 1000 + (UInt64(1) if ms % 1000 > 0 else UInt64(0)))
    return Scheduling(model, HostMaintenance.Terminate, False, action, seconds)
