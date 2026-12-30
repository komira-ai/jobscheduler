# =============================================================================
# js_job_service/testing.mojo -- what the tests of the job service build on
# =============================================================================
#
# Test support, as src/js_placer/js_placer/testing.mojo is for the placer: the
# job service over a store on a manual clock (`Rig`), an admission source with
# a fixed answer that counts how often it is asked (`Fixed`, the `Fixed` of
# job_api/writes_rig.rs), the clients of the tests (`clients`, one of each
# role, with a token each), a job as a client submits it (`wire`, the `wire` of
# writes_rig.rs), and a message of any kind with every field at its default
# (`blank`). Nothing here reads the machine's clock, opens a socket or a file.
# =============================================================================

from std.memory import ArcPointer

from atomic_alias import AtomicI64
from clock import ManualClock
from proto_codec import Serializable, decode_proto

from js_config.clients import Client, ClientClass, Clients, Role
from js_config.secret import Token
from js_jobs import IdSource, Isolation, JobId, JobRecord, JobStore, RandomIds
from js_proto.job import JobSpec as WireSpec
from js_proto.job import Needs
from js_proto.service import SubmitJobRequest
from js_state import Store
from js_types import Requirements

from js_job_service.caller import Caller
from js_job_service.gate import Gate
from js_job_service.service import JobService
from js_job_service.status import CallStatus
from js_job_service.submit import Admission, SubmitCtx

comptime START_NS: UInt64 = 1_800_000_000_000_000_000
"""The time the store's clock reads when a rig is made: 1.8e9 s."""

comptime CEILING_NS: UInt64 = 3_600_000_000_000
"""The ceiling the tests' service holds a wall limit to: one hour."""

comptime TOKEN_OPS = "ops-token-0123456789-abcdefghijklmnopqrs"
"""The token of the operator `ops`."""
comptime TOKEN_CI = "ci-token-0123456789-abcdefghijklmnopqrst"
"""The token of the client `ci`."""
comptime TOKEN_OTHER = "other-token-0123456789-abcdefghijklmnopq"
"""The token of the client `other`."""
comptime TOKEN_BRIDGE = "bridge-token-0123456789-abcdefghijklmnop"
"""The token of the reader `bridge`."""


def blank[T: Serializable]() raises -> T:
    """A message of kind `T` with every field at its default."""
    return decode_proto[T](List[UInt8]())


def token_of(text: String) -> Token:
    """The token whose bytes are `text`."""
    return Token(List[UInt8](text.as_bytes()))


def client_of(name: String, role: Role, text: String) -> Client:
    """The client `name` of `role` whose token is `text`."""
    return Client(
        name.copy(),
        role,
        "--client-token " + name,
        None,
        token_of(text),
    )


def clients() -> Clients:
    """The clients of the tests: the operator `ops`, the clients `ci` and
    `other`, and the reader `bridge`, each with a token of its own
    (`TOKEN_OPS`, `TOKEN_CI`, `TOKEN_OTHER`, `TOKEN_BRIDGE`)."""
    var each = List[Client]()
    each.append(client_of("ops", Role.Operator, TOKEN_OPS))
    each.append(client_of("ci", Role.Client, TOKEN_CI))
    each.append(client_of("other", Role.Client, TOKEN_OTHER))
    each.append(client_of("bridge", Role.Reader, TOKEN_BRIDGE))
    return Clients(each^, List[ClientClass](), List[String]())


def caller(name: String, role: Role) -> Optional[Caller]:
    """The caller `name` of `role`, as a bearer check admits one."""
    return Optional[Caller](Caller(name.copy(), role))


def ops() -> Optional[Caller]:
    """The operator `ops`."""
    return caller("ops", Role.Operator)


def ci() -> Optional[Caller]:
    """The client `ci`."""
    return caller("ci", Role.Client)


def other() -> Optional[Caller]:
    """The client `other`."""
    return caller("other", Role.Client)


def bridge() -> Optional[Caller]:
    """The reader `bridge`."""
    return caller("bridge", Role.Reader)


def image() -> String:
    """The image every submitted job runs, pinned by digest."""
    return "team/app@sha256:" + String("a") * 64


def wire(id: String) raises -> WireSpec:
    """A job `id` (empty: none) as a client submits it: `run --fast` from
    `image()`, with 1.5 cores and 1 GiB, for at most ten minutes, and nothing
    else."""
    var spec = blank[WireSpec]()
    spec.job_id = id.copy()
    spec.image = image()
    spec.command = "run"
    spec.args.append("--fast")
    var needs = blank[Needs]()
    needs.cpu_millis = 1500
    needs.memory_bytes = UInt64(1) << 30
    spec.needs = Optional[Needs](needs^)
    spec.wall_limit_seconds = Optional[UInt64](600)
    return spec^


def submit_request(spec: WireSpec) -> SubmitJobRequest:
    """The request that submits `spec`."""
    return SubmitJobRequest(spec=Optional[WireSpec](spec.copy()))


def expect(
    failed: Optional[CallStatus], code: UInt8, message: String
) raises:
    """Asserts that a call failed with the gRPC `code` and the text `message`."""
    if not failed:
        raise Error("the call did not fail; expected [" + String(code) + "] " + message)
    ref status = failed.value()
    if status.code != code or status.message != message:
        raise Error(
            "the call failed with "
            + String(status)
            + "; expected ["
            + String(code)
            + "] "
            + message
        )


struct Fixed(Admission, Copyable, Movable):
    """An admission source that answers `true` (something could serve every
    job) or `false` (nothing could), and counts how often it was asked and
    with which isolation. Its copies share the count."""

    var answer: Bool
    var _asked: ArcPointer[AtomicI64]
    var _host: ArcPointer[AtomicI64]

    def __init__(out self, answer: Bool):
        """A source that always answers `answer`."""
        self.answer = answer
        self._asked = ArcPointer[AtomicI64](AtomicI64(Int64(0)))
        self._host = ArcPointer[AtomicI64](AtomicI64(Int64(0)))

    def can_ever_serve(self, wanted: Requirements, isolation: Isolation) -> Bool:
        _ = self._asked[].fetch_add(Int64(1))
        if isolation == Isolation.Host:
            _ = self._host[].fetch_add(Int64(1))
        return self.answer

    def asked(self) -> Int:
        """How often it was asked."""
        return Int(self._asked[].load())

    def asked_for_host(self) -> Int:
        """How often it was asked for a job of host isolation."""
        return Int(self._host[].load())


struct Rig[S: Store](Movable):
    """The job service over job tables on a store `S`, a store clock the test
    moves, and a submit context served with `CEILING_NS` and `Fixed`."""

    var service: JobService[Self.S, RandomIds, Fixed, ManualClock]
    """The service under test."""
    var jobs: ArcPointer[JobStore[Self.S, RandomIds]]
    """The job tables the service reads and writes."""
    var store: ArcPointer[Self.S]
    """The store under the tables."""
    var clock: ManualClock
    """The store's clock (a copy shares its time)."""
    var admission: Fixed
    """The admission source the submit context holds."""

    def __init__(
        out self,
        var store: ArcPointer[Self.S],
        var clock: ManualClock,
        var admission: Fixed,
    ) raises:
        """The service over a fresh job store on `store`, whose clock is
        `clock`'s time, admitting through `admission`, its clients classed by
        `clients()`."""
        var opened = Optional[JobStore[Self.S, RandomIds]]()
        try:
            opened = Optional[JobStore[Self.S, RandomIds]](
                JobStore[Self.S, RandomIds].new(store.copy(), RandomIds())
            )
        except e:
            raise Error("the job tables open: " + String(e))
        var jobs = ArcPointer[JobStore[Self.S, RandomIds]](opened.take())
        var ctx = SubmitCtx[Fixed](CEILING_NS, admission.copy())
        self.service = JobService[Self.S, RandomIds, Fixed, ManualClock](
            jobs, ManualClock(), Optional[SubmitCtx[Fixed]](ctx^)
        )
        self.jobs = jobs^
        self.store = store^
        self.clock = clock^
        self.admission = admission^

    def with_places(mut self, size: Int, wait_ns: UInt64):
        """Gives the service a gate of `size` places whose calls wait `wait_ns`
        for one."""
        self.service.tables.gate = Gate(size, wait_ns)

    def rows(self) raises -> Int:
        """How many jobs the tables hold."""
        var page = self.jobs[].list_jobs(None, None, 1000)
        return len(page.jobs)

    def job(self, id: String) raises -> Optional[JobRecord]:
        """The record of the job `id`, if the tables hold one."""
        return self.jobs[].get_job(JobId.parse(id))
