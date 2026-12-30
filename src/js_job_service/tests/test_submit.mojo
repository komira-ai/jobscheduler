# =============================================================================
# test_submit.mojo: the submit call (js_job_service.submit, through the
# service).
#
# The port of the service-level cases of crates/js-lease-server/src/job_api/
# submit_tests.rs (`a_retry_after_a_lost_answer_makes_one_job`, `a_retry_is_
# answered_in_whatever_state_the_job_is_now`, `same_id_different_job_is_a_
# conflict`, `resubmit_same_spec_after_end_returns_existing_job`, `resubmit_
# different_contents_after_end_conflicts`, `priority_alone_does_not_make_a_
# conflict`, `an_id_is_held_until_the_retention_end_and_reusable_after`, `a_
# failed_commit_answers_500_and_changes_nothing`, `wall_limit_missing_zero_
# negative_or_above_the_ceiling_is_refused`, `a_job_nothing_could_serve_is_
# refused_and_nothing_is_recorded`, `a_host_isolation_job_is_admitted_only_
# when_a_host_reports_host_jobs` (as far as the admission source's answer),
# `a_tag_only_image_is_refused`, `a_port_refusal_names_the_entry`, `the_answer_
# shows_the_job_as_recorded`), of submit_class_tests.rs, of submit_reads_tests.rs
# (`a_retry_of_a_held_job_whose_admission_now_refuses_is_answered_with_the_job`,
# `a_new_job_admission_refuses_is_refused_and_records_nothing`) and of the
# callback status of a submitted job.
#
# Differences from the Rust tests: the job service is called on its typed
# methods, as the gRPC and the JSON transports reach them (the gateway is the
# package js_gateway); a store that fails is `js_jobs_suite.interfere`'s; the
# admission source is `testing.Fixed`, not the registry's hosts (decision D-d),
# so a host that reports `host-jobs` is the source's answer; and the checks of
# the job itself (validate.mojo) have their own tests.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from connect import (
    GRPC_STATUS_ALREADY_EXISTS,
    GRPC_STATUS_FAILED_PRECONDITION,
    GRPC_STATUS_INTERNAL,
    GRPC_STATUS_INVALID_ARGUMENT,
    GRPC_STATUS_PERMISSION_DENIED,
    GRPC_STATUS_UNAUTHENTICATED,
    GRPC_STATUS_UNAVAILABLE,
    GRPC_STATUS_UNIMPLEMENTED,
)
from proto_codec import encode_proto

from js_config.clients import Clients, JobClass as ClientsJobClass, Role
from js_jobs import JobClass, JobId, JobState, NewJob
from js_jobs_suite.interfere import Interfere
from js_proto.job import (
    Constraints,
    Isolation as WireIsolation,
    Job,
    JobFile,
    JobSpec as WireSpec,
    NetworkLevel,
    Needs,
    PortForward,
    RefusalCode,
)
from js_proto.job import JobState as WireState
from js_proto.service import CancelJobRequest, SubmitJobRequest
from js_state import Fake, Flaw, StoreError

from js_job_service.caller import Caller
from js_job_service.log import CallLog
from js_job_service.status import CallStatus
from js_job_service.submit import SubmitCtx
from js_job_service.testing import (
    CEILING_NS,
    Fixed,
    Rig,
    START_NS,
    blank,
    bridge,
    ci,
    clients,
    expect,
    image,
    ops,
    other,
    submit_request,
    wire,
)

comptime Store_ = Interfere[Fake]


def _rig(answer: Bool = True) raises -> Rig[Store_]:
    var clock = ManualClock(START_NS)
    var store = ArcPointer[Store_](
        Store_(Fake.with_flaw(clock.copy(), Flaw.NONE))
    )
    return Rig[Store_](store^, clock^, Fixed(answer))


def _submit(rig: Rig[Store_], who: Optional[Caller], spec: WireSpec) raises -> Job:
    """The job a submit of `spec` answers."""
    var answer = rig.service.submit_job(who, submit_request(spec))
    return answer.job.value().copy()


def _refused(
    rig: Rig[Store_], who: Optional[Caller], spec: WireSpec
) -> Optional[CallStatus]:
    """The status a submit of `spec` fails with; none when it answers."""
    try:
        _ = rig.service.submit_job(who, submit_request(spec))
        return None
    except e:
        return Optional[CallStatus](e^)


def _is_refusal(failed: Optional[CallStatus], code: Int, grpc: UInt8) raises:
    """The status is the refusal `code`, with its gRPC code `grpc`."""
    assert_true(Bool(failed), "the submit was refused")
    assert_equal(failed.value().code, grpc)
    assert_true(Bool(failed.value().refusal), "the status carries a refusal")
    assert_equal(failed.value().refusal.value().code.value, code)


def _conflict(failed: Optional[CallStatus]) raises:
    _is_refusal(
        failed, RefusalCode.REFUSAL_CODE_JOB_ID_CONFLICT, GRPC_STATUS_ALREADY_EXISTS
    )
    assert_equal(failed.value().message, "the job id names a different job")


def _bytes(job: Job) raises -> List[UInt8]:
    return encode_proto(job)


def _conflicted() raises -> WireSpec:
    """The job `x` every conflict case changes one field of: a network level, a
    port, an environment variable, a label and a file beside `wire`'s fields."""
    var spec = wire("x")
    spec.env[String("MODE")] = String("fast")
    spec.network = NetworkLevel(NetworkLevel.NETWORK_LEVEL_ALLOW_LIST)
    var port = blank[PortForward]()
    port.host_port = 8080
    port.container_port = 80
    spec.ports.append(port^)
    var file = blank[JobFile]()
    file.name = String("token")
    file.contents = String("a")
    spec.files.append(file^)
    spec.labels[String("team")] = String("build")
    return spec^


def _needs(cpu: UInt64, memory: UInt64) raises -> Optional[Needs]:
    var needs = blank[Needs]()
    needs.cpu_millis = cpu
    needs.memory_bytes = memory
    return Optional[Needs](needs^)


def test_a_retry_after_a_lost_answer_makes_one_job() raises:
    """A submit repeated after its answer was lost, with its id or with the id
    the first answer minted, is answered with the very job of the first (id,
    state, times), and the tables hold one row. Catches a retry that inserts a
    second row and a second answer that differs in id or state."""
    var _named_list: List[String] = ["build-1", ""]
    for named in _named_list:
        var rig = _rig()
        var lost = _submit(rig, ci(), wire(named))
        assert_equal(lost.state.value, WireState.JOB_STATE_QUEUED)
        if named.byte_length() > 0:
            assert_equal(lost.id, named)
        var again = _submit(rig, ci(), wire(lost.id))
        assert_equal(_bytes(again), _bytes(lost))
        assert_equal(rig.rows(), 1)


def test_a_retry_is_answered_in_whatever_state_the_job_is_now() raises:
    """A retry is answered from the job as it is now: cancelled once it was,
    never reset to queued, with one row. Catches a retry answered `queued`
    from the request and one that resets the job."""
    var rig = _rig()
    var spec = wire("job-r")
    _ = _submit(rig, ci(), spec)
    _ = rig.service.cancel_job(ci(), CancelJobRequest(job_id="job-r"))
    var job = _submit(rig, ci(), spec)
    assert_equal(job.state.value, WireState.JOB_STATE_CANCELLED)
    assert_equal(rig.rows(), 1)
    assert_equal(rig.admission.asked(), 1)


def test_the_same_id_with_a_different_job_is_a_conflict() raises:
    """The same id with a job that differs in any one field (image, command,
    arguments, environment, CPU, memory, wall limit, label, network, port,
    file) is refused `job-id-conflict` (ALREADY_EXISTS with the refusal), the
    stored job is unchanged, and admission is not asked for a held id. Catches
    a field left out of the comparison."""
    var rig = _rig()
    _ = _submit(rig, ops(), _conflicted())
    var before = rig.job("x").value().copy()

    var changed = List[WireSpec]()
    var a = _conflicted()
    a.image = "team/app@sha256:" + String("b") * 64
    changed.append(a^)
    var b = _conflicted()
    b.command = String("walk")
    changed.append(b^)
    var c = _conflicted()
    c.args.append("--slow")
    changed.append(c^)
    var d = _conflicted()
    d.env[String("MODE")] = String("slow")
    changed.append(d^)
    var e = _conflicted()
    e.needs = _needs(1501, UInt64(1) << 30)
    changed.append(e^)
    var f = _conflicted()
    f.needs = _needs(1500, (UInt64(1) << 30) + 1)
    changed.append(f^)
    var g = _conflicted()
    g.wall_limit_seconds = Optional[UInt64](601)
    changed.append(g^)
    var h = _conflicted()
    h.labels[String("team")] = String("test")
    changed.append(h^)
    var i = _conflicted()
    i.network = NetworkLevel(NetworkLevel.NETWORK_LEVEL_OPEN)
    changed.append(i^)
    var j = _conflicted()
    j.ports[0].host_port = 8081
    changed.append(j^)
    var k = _conflicted()
    k.files[0].contents = String("b")
    changed.append(k^)
    for n in range(len(changed)):
        _conflict(_refused(rig, ops(), changed[n]))
    assert_true(rig.job("x").value() == before)
    assert_equal(rig.admission.asked(), 1)


def test_resubmitting_the_same_job_after_it_ended_answers_the_ended_job() raises:
    """Once the job `x` (with a file) has ended and its file's contents were
    replaced by their digest, the very same job submitted again is answered
    from the ended job, writes nothing, asks admission nothing and makes no
    second job. Catches a resubmit of an ended job compared byte for byte
    against the digests the store now holds, which refuses every retry of a job
    with files as a conflict."""
    var rig = _rig()
    _ = _submit(rig, ops(), _conflicted())
    var ended = rig.service.cancel_job(ops(), CancelJobRequest(job_id="x"))
    assert_equal(ended.job.value().state.value, WireState.JOB_STATE_CANCELLED)
    assert_equal(ended.job.value().spec.value().files[0].name, "token")
    assert_equal(
        ended.job.value().spec.value().files[0].contents,
        "",
        "the ended job's answer does not list its file's contents",
    )
    var stored = rig.job("x").value().copy()
    var answer = _submit(rig, ops(), _conflicted())
    assert_equal(_bytes(answer), _bytes(ended.job.value()))
    assert_true(rig.job("x").value() == stored)
    assert_equal(rig.rows(), 1)
    assert_equal(rig.admission.asked(), 1)


def test_resubmitting_a_changed_job_after_it_ended_conflicts() raises:
    """Once the job `x` (with a file) has ended, a submit under its id with
    that file's contents changed, with a file added, or with its file left
    out, is refused `job-id-conflict`, as a live job's differing spec is, and
    leaves the stored job as it was."""
    var rig = _rig()
    _ = _submit(rig, ops(), _conflicted())
    _ = rig.service.cancel_job(ops(), CancelJobRequest(job_id="x"))
    var before = rig.job("x").value().copy()
    var contents = _conflicted()
    contents.files[0].contents = String("b")
    _conflict(_refused(rig, ops(), contents))
    var added = _conflicted()
    var more = blank[JobFile]()
    more.name = String("more")
    more.contents = String("a")
    added.files.append(more^)
    _conflict(_refused(rig, ops(), added))
    var left_out = _conflicted()
    left_out.files = List[JobFile]()
    _conflict(_refused(rig, ops(), left_out))
    assert_true(rig.job("x").value() == before)
    assert_equal(rig.rows(), 1)


def test_priority_alone_does_not_make_a_conflict() raises:
    """The same id and job with another priority is answered from the job
    already made, with the stored priority, which is not overwritten. Catches
    a priority compared or written by a retry."""
    var rig = _rig()
    var first = wire("x")
    first.priority = 1
    var made = _submit(rig, ops(), first)
    var later = wire("x")
    later.priority = 9
    var answer = _submit(rig, ops(), later)
    assert_equal(_bytes(answer), _bytes(made))
    assert_equal(answer.spec.value().priority, 1)
    assert_equal(rig.job("x").value().priority, 1)
    assert_equal(rig.rows(), 1)


def test_an_id_is_held_until_the_retention_end_and_reusable_after() raises:
    """An id is held until the retention sweep deletes its job: a different job
    under the id of a job that ended at T is `job-id-conflict` at T + 7 d - 1 s,
    and once the sweep has run at T + 7 d it is a new job, queued, with the new
    job's command. Catches an id reusable before the retention end, and one
    never reusable."""
    var rig = _rig()
    _ = _submit(rig, ops(), wire("x"))
    var ended = rig.service.cancel_job(ops(), CancelJobRequest(job_id="x"))
    assert_equal(ended.job.value().state.value, WireState.JOB_STATE_CANCELLED)
    var other_job = wire("x")
    other_job.command = String("walk")
    var window = rig.jobs[].retention().window_ns()
    var second = UInt64(1_000_000_000)
    rig.clock.advance_ns(window - second)
    _ = rig.jobs[].tick()
    _conflict(_refused(rig, ops(), other_job))
    rig.clock.advance_ns(second)
    _ = rig.jobs[].tick()
    var made = _submit(rig, ops(), other_job)
    assert_equal(made.state.value, WireState.JOB_STATE_QUEUED)
    assert_equal(made.spec.value().command, "walk")
    assert_equal(rig.rows(), 1)


def test_a_failed_commit_answers_internal_and_changes_nothing() raises:
    """A commit that fails answers INTERNAL with the message
    `state-write-failed`, with no row written, and a retry once the fault has
    cleared makes exactly one job, with an id and with a minted one; a failed
    read of the id answers the same and writes nothing. Catches a row written
    before the commit, and an answer of `internal`, which a gateway could not
    tell from a bug."""
    var rig = _rig()
    rig.store[].fail_next()
    expect(
        _refused(rig, ops(), wire("job-f")),
        GRPC_STATUS_INTERNAL,
        "state-write-failed",
    )
    assert_equal(rig.rows(), 0)
    var made = _submit(rig, ops(), wire("job-f"))
    assert_equal(made.id, "job-f")
    assert_equal(rig.rows(), 1)

    rig.store[].fail_next()
    expect(
        _refused(rig, ops(), wire("")), GRPC_STATUS_INTERNAL, "state-write-failed"
    )
    assert_equal(rig.rows(), 1)
    _ = _submit(rig, ops(), wire(""))
    assert_equal(rig.rows(), 2)

    rig.store[].fail_read_after(0)
    expect(
        _refused(rig, ops(), wire("job-g")),
        GRPC_STATUS_INTERNAL,
        "state-write-failed",
    )
    assert_equal(rig.rows(), 2)


def test_a_write_the_store_is_too_busy_for_answers_unavailable() raises:
    """A commit the store was too busy to take answers UNAVAILABLE with the
    message `state-write-failed`, which a caller may retry, and the log says
    the store was busy; nothing is written."""
    var rig = _rig()
    rig.service = rig.service^.with_log(CallLog.capturing())
    rig.store[].fail_with(StoreError.unavailable(String("no connection came free")))
    rig.store[].fail_next()
    expect(
        _refused(rig, ops(), wire("job-b")),
        GRPC_STATUS_UNAVAILABLE,
        "state-write-failed",
    )
    assert_equal(rig.rows(), 0)
    var said = rig.service.log.text()
    assert_true(
        "WARN a write of the job tables did not happen: the store is busy" in said
    )


def test_a_wall_limit_that_is_missing_zero_or_above_the_ceiling_is_refused() raises:
    """An absent or 0 wall limit is the refusal `wall-time-not-positive`, the
    ceiling plus a second `wall-time-above-ceiling`, each INVALID_ARGUMENT with
    the refusal; exactly the ceiling is accepted; and no refusal records
    anything or asks admission. Catches an off-by-one at the ceiling and an
    absent limit read as unlimited."""
    var rig = _rig()
    var ceiling = CEILING_NS // 1_000_000_000
    var absent = wire("job-w")
    absent.wall_limit_seconds = None
    var failed = _refused(rig, ops(), absent)
    _is_refusal(
        failed,
        RefusalCode.REFUSAL_CODE_WALL_TIME_NOT_POSITIVE,
        GRPC_STATUS_INVALID_ARGUMENT,
    )
    assert_equal(failed.value().message, "the job has no wall limit, or one of 0")
    var zero = wire("job-w")
    zero.wall_limit_seconds = Optional[UInt64](0)
    _is_refusal(
        _refused(rig, ops(), zero),
        RefusalCode.REFUSAL_CODE_WALL_TIME_NOT_POSITIVE,
        GRPC_STATUS_INVALID_ARGUMENT,
    )
    var above = wire("job-w")
    above.wall_limit_seconds = Optional[UInt64](ceiling + 1)
    var over = _refused(rig, ops(), above)
    _is_refusal(
        over,
        RefusalCode.REFUSAL_CODE_WALL_TIME_ABOVE_CEILING,
        GRPC_STATUS_INVALID_ARGUMENT,
    )
    assert_equal(
        over.value().message, "the job's wall limit is above the service's ceiling"
    )
    assert_equal(rig.rows(), 0)
    assert_equal(rig.admission.asked(), 0)
    var at = wire("at-ceiling")
    at.wall_limit_seconds = Optional[UInt64](ceiling)
    var made = _submit(rig, ops(), at)
    assert_equal(made.spec.value().wall_limit_seconds.value(), ceiling)
    assert_equal(rig.rows(), 1)
    assert_equal(rig.admission.asked(), 1)


def test_a_job_nothing_could_serve_is_refused_and_nothing_is_recorded() raises:
    """With admission answering that nothing could ever serve the job, a submit
    is refused `no-capable-host` (FAILED_PRECONDITION with the refusal) and
    nothing is recorded, and the id is not consumed: the same submit with an
    admission that answers yes makes the job. Catches admission skipped, a row
    written before it, and an id consumed by a refusal."""
    var rig = _rig(False)
    var failed = _refused(rig, ops(), wire("job-n"))
    _is_refusal(
        failed,
        RefusalCode.REFUSAL_CODE_NO_CAPABLE_HOST,
        GRPC_STATUS_FAILED_PRECONDITION,
    )
    assert_equal(failed.value().message, "no host and no catalog could ever serve the job")
    assert_equal(rig.rows(), 0)
    assert_equal(rig.admission.asked(), 1)
    var yes = _rig(True)
    var made = _submit(yes, ops(), wire("job-n"))
    assert_equal(made.id, "job-n")
    assert_equal(made.state.value, WireState.JOB_STATE_QUEUED)


def test_admission_is_asked_with_the_jobs_isolation() raises:
    """A job that asks for host isolation is asked of admission as one, and a
    contained job and one with unspecified isolation are not."""
    var rig = _rig()
    var host = wire("job-h")
    var constraints = blank[Constraints]()
    constraints.isolation = WireIsolation(WireIsolation.ISOLATION_HOST)
    host.constraints = Optional[Constraints](constraints^)
    _ = _submit(rig, ops(), host)
    assert_equal(rig.admission.asked_for_host(), 1)
    var contained = wire("job-c")
    var plain = blank[Constraints]()
    plain.isolation = WireIsolation(WireIsolation.ISOLATION_CONTAINED)
    contained.constraints = Optional[Constraints](plain^)
    _ = _submit(rig, ops(), contained)
    _ = _submit(rig, ops(), wire("job-u"))
    assert_equal(rig.admission.asked(), 3)
    assert_equal(rig.admission.asked_for_host(), 1)
    assert_equal(rig.rows(), 3)


def test_a_retry_of_a_held_job_is_answered_with_the_job_whatever_admission_says() raises:
    """A retry of a job already held is not asked of admission: with admission
    now refusing, the retry is answered with the job; and a new job it refuses
    is refused and records nothing."""
    var rig = _rig()
    var made = _submit(rig, ops(), wire("job-a"))
    rig.service.submit.value().admission = Fixed(False)
    var again = _submit(rig, ops(), wire("job-a"))
    assert_equal(_bytes(again), _bytes(made))
    var refused = _refused(rig, ops(), wire("job-b"))
    _is_refusal(
        refused,
        RefusalCode.REFUSAL_CODE_NO_CAPABLE_HOST,
        GRPC_STATUS_FAILED_PRECONDITION,
    )
    assert_equal(rig.rows(), 1)


def test_a_tag_only_image_is_refused() raises:
    """An image named by a tag alone is refused INVALID_ARGUMENT naming
    `spec.image`, and the same image pinned by digest is accepted. Catches a
    tag let through, which would run whatever the tag names when the job
    starts."""
    var rig = _rig()
    var tagged = wire("job-t")
    tagged.image = String("registry.example/app:latest")
    expect(
        _refused(rig, ops(), tagged), GRPC_STATUS_INVALID_ARGUMENT, "field: spec.image"
    )
    assert_equal(rig.rows(), 0)
    var pinned = wire("job-t")
    pinned.image = "registry.example/app:latest@sha256:" + String("c") * 64
    var made = _submit(rig, ops(), pinned)
    assert_equal(made.spec.value().image, pinned.image)


def test_a_port_refusal_names_the_entry() raises:
    """A port refusal names the entry and its field (`spec.ports[1].hostPort`
    for a host port given twice). Catches a refusal that names the list and not
    the port at fault."""
    var rig = _rig()
    var spec = wire("job-p")
    for _ in range(2):
        var port = blank[PortForward]()
        port.host_port = 8080
        port.container_port = 80
        spec.ports.append(port^)
    expect(
        _refused(rig, ops(), spec),
        GRPC_STATUS_INVALID_ARGUMENT,
        "field: spec.ports[1].hostPort",
    )


def test_a_submit_with_no_spec_is_refused_naming_it() raises:
    """A request with no job in it is refused `field: spec`."""
    var rig = _rig()
    var failed = Optional[CallStatus]()
    try:
        _ = rig.service.submit_job(ops(), SubmitJobRequest(spec=None))
    except e:
        failed = Optional[CallStatus](e^)
    expect(failed, GRPC_STATUS_INVALID_ARGUMENT, "field: spec")


def test_the_answer_shows_the_job_as_recorded() raises:
    """The answer of a submit shows the job as it was recorded: its id, its
    state (queued), no host, the client that submitted it, the spec as given,
    and the files without their contents."""
    var rig = _rig()
    var spec = _conflicted()
    spec.job_id = String("shown")
    var made = _submit(rig, ci(), spec)
    assert_equal(made.id, "shown")
    assert_equal(made.state.value, WireState.JOB_STATE_QUEUED)
    assert_equal(made.host_id, "")
    assert_equal(made.client.value(), "ci")
    assert_equal(made.spec.value().image, spec.image)
    assert_equal(made.spec.value().command, "run")
    assert_equal(made.spec.value().env[String("MODE")], "fast")
    assert_equal(made.spec.value().files[0].name, "token")
    assert_equal(made.spec.value().files[0].contents, "")
    assert_equal(made.spec.value().ports[0].host_port, UInt32(8080))
    assert_equal(made.attempt, UInt32(1))
    assert_true(made.callback_status is None)


def test_a_job_is_recorded_in_its_clients_class_and_no_request_raises_it() raises:
    """A job of the client `ci`, which the configuration puts in a class, is
    recorded in that class, for each class, and a job of the client `other`,
    which has none, is recorded in the default class even when its request
    names `release` in its labels. Catches a class not recorded, a class taken
    from the request (any bearer could then raise its jobs), and a client
    given another client's class."""
    var classes = List[ClientsJobClass]()
    classes.append(ClientsJobClass.PrCheck)
    classes.append(ClientsJobClass.Release)
    var expected = List[JobClass]()
    expected.append(JobClass.PrCheck)
    expected.append(JobClass.Release)
    for n in range(len(classes)):
        var rig = _rig()
        var set = clients()
        set.classify("ci", classes[n])
        rig.service.submit.value().classes = set^
        _ = _submit(rig, ci(), wire("ci-job"))
        assert_true(rig.job("ci-job").value().class_ == expected[n])
        var asking = wire("plain")
        asking.labels[String("class")] = String("release")
        asking.labels[String("qos")] = String("release")
        _ = _submit(rig, other(), asking)
        assert_true(rig.job("plain").value().class_ == JobClass.Default)


def test_a_clients_priority_is_ignored_so_it_cannot_outrank_its_class() raises:
    """A client's job is recorded at priority 0 whatever priority its request
    asks for, so it cannot outrank the class the configuration gives it: `ci`,
    of the class `pr-check`, asks for priority 5, is recorded at 0, and a
    release job recorded after it is ahead of it in the queue; while the
    operator keeps the priority it sets."""
    var rig = _rig()
    var set = clients()
    set.classify("ci", ClientsJobClass.PrCheck)
    rig.service.submit.value().classes = set^
    var raised = wire("ci-raised")
    raised.priority = 5
    _ = _submit(rig, ci(), raised)
    assert_equal(rig.job("ci-raised").value().priority, Int32(0))
    var release = NewJob(
        id=Optional[JobId](JobId.parse("release")),
        spec=rig.job("ci-raised").value().spec.copy(),
        priority=0,
        client=None,
    )
    _ = rig.jobs[].insert_queued_classed(release, JobClass.Release, None)
    var queue = rig.jobs[].queued()
    assert_equal(len(queue), 2)
    assert_equal(queue[0].id.as_str(), "release")
    assert_equal(queue[1].id.as_str(), "ci-raised")
    var operator_job = wire("operator-job")
    operator_job.priority = 2
    _ = _submit(rig, ops(), operator_job)
    assert_equal(rig.job("operator-job").value().priority, Int32(2))


def test_a_job_with_an_id_another_client_holds_is_a_conflict_for_a_client() raises:
    """A retry of another client's id conflicts for a client, whatever the job,
    so it never reads a job it does not own; an operator's retry of any
    client's job is answered with that job."""
    var rig = _rig()
    var made = _submit(rig, ci(), wire("held"))
    _conflict(_refused(rig, other(), wire("held")))
    var by_operator = _submit(rig, ops(), wire("held"))
    assert_equal(_bytes(by_operator), _bytes(made))
    var same_client = _submit(rig, ci(), wire("held"))
    assert_equal(_bytes(same_client), _bytes(made))
    assert_equal(rig.rows(), 1)


def test_a_reader_is_refused_a_submit_before_anything_is_read() raises:
    """A reader's submit is PERMISSION_DENIED `read-only` and a call no bearer
    check admitted UNAUTHENTICATED, and neither reaches admission or the
    tables."""
    var rig = _rig()
    expect(_refused(rig, bridge(), wire("x")), GRPC_STATUS_PERMISSION_DENIED, "read-only")
    expect(_refused(rig, None, wire("x")), GRPC_STATUS_UNAUTHENTICATED, "")
    assert_equal(rig.admission.asked(), 0)
    assert_equal(rig.rows(), 0)


def test_a_service_with_no_submit_context_answers_unimplemented() raises:
    """A service that was given no submit context answers every submit
    UNIMPLEMENTED `unimplemented`, as Rust's default context does."""
    var rig = _rig()
    rig.service.submit = None
    expect(
        _refused(rig, ops(), wire("x")), GRPC_STATUS_UNIMPLEMENTED, "unimplemented"
    )
    assert_equal(rig.rows(), 0)


def main() raises:
    test_a_retry_after_a_lost_answer_makes_one_job()
    test_a_retry_is_answered_in_whatever_state_the_job_is_now()
    test_the_same_id_with_a_different_job_is_a_conflict()
    test_resubmitting_the_same_job_after_it_ended_answers_the_ended_job()
    test_resubmitting_a_changed_job_after_it_ended_conflicts()
    test_priority_alone_does_not_make_a_conflict()
    test_an_id_is_held_until_the_retention_end_and_reusable_after()
    test_a_failed_commit_answers_internal_and_changes_nothing()
    test_a_write_the_store_is_too_busy_for_answers_unavailable()
    test_a_wall_limit_that_is_missing_zero_or_above_the_ceiling_is_refused()
    test_a_job_nothing_could_serve_is_refused_and_nothing_is_recorded()
    test_admission_is_asked_with_the_jobs_isolation()
    test_a_retry_of_a_held_job_is_answered_with_the_job_whatever_admission_says()
    test_a_tag_only_image_is_refused()
    test_a_port_refusal_names_the_entry()
    test_a_submit_with_no_spec_is_refused_naming_it()
    test_the_answer_shows_the_job_as_recorded()
    test_a_job_is_recorded_in_its_clients_class_and_no_request_raises_it()
    test_a_clients_priority_is_ignored_so_it_cannot_outrank_its_class()
    test_a_job_with_an_id_another_client_holds_is_a_conflict_for_a_client()
    test_a_reader_is_refused_a_submit_before_anything_is_read()
    test_a_service_with_no_submit_context_answers_unimplemented()
    print("test_submit: PASS")
