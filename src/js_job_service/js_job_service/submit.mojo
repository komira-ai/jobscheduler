# =============================================================================
# js_job_service/submit.mojo -- the submit call: `SubmitJob`
# =============================================================================
#
# The port of crates/js-lease-server/src/job_api/submit.rs (design section
# 5.3, steps 1 to 4). A caller of the role `reader` never reaches it: the
# service refuses its submit PERMISSION_DENIED `read-only` before any step
# below. The checks of a submitted job are in validate.mojo. The group's own
# state is `SubmitCtx`: the ceiling on a job's wall limit, where admission asks
# whether anything could ever serve a job, the rule a callback's address
# literal is judged by, and the priority class of each client. A service built
# with no `SubmitCtx` answers UNIMPLEMENTED.
#
# Steps, in this order:
#
#   1. Validate (`validate.job`): the job is checked field by field, with no
#      I/O, and the first fault is the answer: INVALID_ARGUMENT naming the
#      field, never repeating a value of the request, or the refusals
#      `wall-time-not-positive` and `wall-time-above-ceiling`. Every check runs
#      before the job's id is looked up.
#   2. Idempotency. For a job with an id, the tables are read first. An existing
#      job with the same id and the same job is the answer, as it is now, in
#      whatever state; a different job is the refusal `job-id-conflict`
#      (ALREADY_EXISTS). A caller of the role `client` is answered
#      `job-id-conflict` for an id another client's job holds, whatever the job.
#   3. Admission, only for a job that would be created: `Admission.
#      can_ever_serve` asks whether a host, or a catalog of a provider that
#      launches, could ever serve the job; a job nothing could serve is the
#      refusal `no-capable-host` (FAILED_PRECONDITION) and nothing is recorded.
#   4. Commit before the answer. The job is inserted as queued in one
#      transaction of the store, with the name of the client the bearer check
#      named and that client's priority class from the configuration, and the
#      request's strict priority only for an `operator`; only after it returns
#      is the answer built, from the record it returns, with its callback's
#      status when it has one. A store that fails is INTERNAL
#      `state-write-failed`, and one too busy to take the call is UNAVAILABLE
#      with the same message.
#
# Differences from the Rust code:
#
#   - Step 5 (the poke of the placement poller and the placer's note of the
#     inserted job) is not ported: there is no agent side yet (decision D-f).
#     The client's class comes from the `js_config.clients.Clients` the context
#     holds, mapped by name to a `js_jobs.JobClass`.
#   - The ceiling is nanoseconds (`ceiling_ns`), as the validation takes it.
#   - There is no phase timing: the meter comes with J32.
#   - `Admission` has no production implementation in this step: the registry's
#     comes with J27 and J29 (decision D-d).
# =============================================================================

from clock import Clock
from js_callback import AddressRule
from js_config.clients import Client, ClientClass, Clients, Role
from js_jobs import (
    ClientName,
    IdSource,
    Isolation,
    JobClass,
    JobRecord,
    NewJob,
)
from js_proto.job import CallbackStatus as ProtoCallbackStatus
from js_proto.job import Job, RefusalCode
from js_proto.service import SubmitJobRequest, SubmitJobResponse
from js_state import Store
from js_types import Requirements

from js_job_service.caller import Caller
from js_job_service.status import CallStatus
from js_job_service.tables import Tables, id_conflict
from js_job_service.validate import job as validate_job
from js_job_service.validate_fault import Valid
from js_job_service.view import callback_status as view_callback_status
from js_job_service.view import job as view_job

comptime DEFAULT_MAX_JOB_WALL_NS: UInt64 = 30 * 24 * 3600 * 1_000_000_000
"""The ceiling on a job's wall limit when `--max-job-wall` is not given: 30
days."""


trait Admission(Copyable, Movable, Deinitable):
    """Whether anything could ever serve a job (design section 5.6, step 2)."""

    def can_ever_serve(self, wanted: Requirements, isolation: Isolation) -> Bool:
        """False only when no host and no catalog could ever serve `wanted`: a
        busy or silent host counts, a tainted one too (its taint ends), a
        departing one does not, and a catalog not yet read may offer. A job
        that asks for host `isolation` can only be served by a host that
        reported it runs host jobs; a catalog is never offered it."""
        ...


struct SubmitCtx[A: Admission](Copyable, Movable):
    """The state of the submit group: the ceiling, the admission source, the
    rule a callback's address is judged by, and the clients' classes."""

    var ceiling_ns: UInt64
    """The most a job's wall limit may be."""
    var admission: Self.A
    """Where admission is asked."""
    var callbacks: AddressRule
    """The address rule an address literal in a job's callback URL is judged by
    (step 1)."""
    var classes: Clients
    """The clients: each one's priority class is recorded on the jobs it
    submits (step 4); a client the configuration gives none submits jobs of the
    default class."""

    def __init__(out self, ceiling_ns: UInt64, var admission: Self.A):
        """The context of a served submit: jobs up to `ceiling_ns`, admitted by
        `admission`, a callback's address judged by the rule that knows no
        cluster address (`judging_callbacks_by` gives another), every client in
        the default class (`classing` gives the configuration's)."""
        self.ceiling_ns = ceiling_ns
        self.admission = admission^
        self.callbacks = AddressRule.default()
        self.classes = Clients(
            List[Client](), List[ClientClass](), List[String]()
        )

    def judging_callbacks_by(var self, var rule: AddressRule) -> Self:
        """This context, judging the address of a job's completion callback by
        `rule` (step 1)."""
        self.callbacks = rule^
        return self^

    def classing(var self, var clients: Clients) -> Self:
        """This context, recording each job of a client of `clients` in that
        client's class (step 4)."""
        self.classes = clients^
        return self^

    def class_of(self, name: String) -> JobClass:
        """The class of the client `name`: the configuration's, else the
        default."""
        var named = JobClass.parse(String(self.classes.class_of(name).name()))
        if named:
            return named.value()
        return JobClass()


def no_capable_host() -> CallStatus:
    """The answer to a job nothing could ever serve."""
    return CallStatus.refused(
        RefusalCode(RefusalCode.REFUSAL_CODE_NO_CAPABLE_HOST),
        String("no host and no catalog could ever serve the job"),
    )


def submit_job[
    S: Store, I: IdSource, K: Clock, A: Admission
](
    tables: Tables[S, I, K],
    ctx: Optional[SubmitCtx[A]],
    caller: Caller,
    request: SubmitJobRequest,
) raises CallStatus -> SubmitJobResponse:
    """`SubmitJob`: validate, look the id up, admit a new job, and commit it
    before answering. UNIMPLEMENTED when the service has no submit context."""
    if not ctx:
        raise CallStatus.unimplemented()
    ref served = ctx.value()
    var class_ = served.class_of(caller.name)
    var checked = Optional[Valid]()
    try:
        checked = Optional[Valid](
            validate_job(request.spec.copy(), served.ceiling_ns, served.callbacks)
        )
    except fault:
        raise fault.status()
    var valid = checked.take()
    var stored = Optional[JobRecord]()
    if valid.id:
        stored = tables.get_job(valid.id.value(), True)
    var isolation = valid.spec.constraints.isolation
    if not stored:
        if not served.admission.can_ever_serve(valid.wanted, isolation):
            raise no_capable_host()
    # The strict priority orders before the class, so only an operator may set
    # it: a client's request cannot outrank the class its configuration gives
    # it.
    var priority = Int32(0)
    if caller.role == Role.Operator:
        priority = valid.priority
    var new = NewJob(
        id=valid.id.copy(),
        spec=valid.spec.copy(),
        priority=priority,
        client=Optional[ClientName](ClientName(_checked=caller.name)),
    )
    var recorded = tables.insert(new, class_, stored)
    if not caller.owns(recorded.inserted.record):
        raise id_conflict()
    var shown = view_job(recorded.inserted.record)
    var status = recorded.statuses.get(recorded.inserted.record.id)
    if status:
        shown.callback_status = Optional[ProtoCallbackStatus](
            view_callback_status(status.value())
        )
    return SubmitJobResponse(job=Optional[Job](shown^))
