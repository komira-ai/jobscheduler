# =============================================================================
# test_queue_status.mojo: each outcome of a pass, from each code a job can
# show, and the note it records.
#
# The port of crates/js-sched/src/queue_status_tests.rs: the tests
# a_job_placed_nowhere_waits_for_capacity_with_an_event_on_the_change_only,
# nothing_free_records_nothing_on_a_job_that_pass_2_explains,
# a_sequence_of_outcomes_is_decided_in_order,
# a_whole_host_job_waits_for_a_whole_host_naming_its_mark,
# a_refused_acquire_is_an_attempt_with_an_event_every_time,
# a_quota_refusal_without_a_pass_over_names_no_end,
# a_shape_or_denied_refusal_records_nothing,
# a_launch_ends_failing_over_and_waits_for_the_machine,
# a_placement_is_an_attempt_with_its_host,
# a_requeue_waits_for_a_whole_host_with_its_host,
# a_held_refusal_waits_again_with_its_host,
# a_capacity_refusal_waits_again_with_its_host,
# a_bundle_pending_refusal_waits_again_with_its_host and
# an_input_refusal_waits_again_with_its_host.
#
# Differences from the Rust tests: the loop over outcomes passes a list to
# `notes`, and `note` answers an `Optional[QueueNote]` that the tests compare
# with `==` after wrapping the expected note.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Instant, RefusalCode
from js_sched.failover import PassUntil, PassedOver, Refused
from js_sched.queue_status import Outcome, note, notes
from js_types import HostId, JobEventKind, ProviderId, QueueCode, QueueNote, RequestId


def _host(name: String) raises -> HostId:
    return HostId.new(name)


def _refused(code: RefusalCode, zone: Optional[String]) raises -> Refused:
    var provider = ProviderId.new("cloud")
    var passed_over = Optional[PassUntil]()
    if code == RefusalCode.Quota:
        var key = PassedOver(provider.copy(), "big", Optional[String]("r"))
        passed_over = Optional[PassUntil](PassUntil(key^, Instant.from_millis(5_000).saturating_add(1_000)))
    return Refused(
        provider^,
        "big",
        zone.copy(),
        code,
        passed_over^,
        Optional[RequestId](RequestId.new("job-1")),
    )


def _waiting(detail: String, event: Optional[JobEventKind]) -> QueueNote:
    return QueueNote(
        code=QueueCode.WaitingForCapacity,
        detail=detail,
        event=event.copy(),
        host=None,
        attempt=False,
    )


def _same(got: Optional[QueueNote], want: QueueNote) raises:
    assert_true(Bool(got))
    assert_true(got.value() == want)


def _event(kind: JobEventKind) -> Optional[JobEventKind]:
    return Optional[JobEventKind](kind)


def test_a_job_placed_nowhere_waits_for_capacity_with_an_event_on_the_change_only() raises:
    """A job placed nowhere waits for room, with an event only when it did not wait for room already, and a detail that
    says whether any open host could run it."""
    var room = "no open host that can run the job has room for it now"
    var first = note(Outcome.Waiting(True), QueueCode.Unspecified)
    _same(first, _waiting(room, _event(JobEventKind.WaitingForCapacity)))
    var again = note(Outcome.Waiting(True), QueueCode.WaitingForCapacity)
    _same(again, _waiting(room, Optional[JobEventKind]()))
    var none = note(Outcome.Waiting(False), QueueCode.WaitingForCapacity)
    _same(none, _waiting("no open host can run the job", Optional[JobEventKind]()))


def test_nothing_free_records_nothing_on_a_job_that_pass_2_explains() raises:
    """A reason pass 2 gave outlives pass 1's "nothing is free": a job backing off on quota or failing over records
    nothing when it is placed nowhere again, or when no whole host is free and none is being emptied for it; a host being
    emptied for it is recorded."""
    var explained = List[QueueCode]()
    explained.append(QueueCode.QuotaBackoff)
    explained.append(QueueCode.FailingOver)
    explained.append(QueueCode.WaitingForMachine)
    for current in explained:
        assert_false(Bool(note(Outcome.Waiting(True), current)))
        assert_false(Bool(note(Outcome.Waiting(False), current)))
        assert_false(Bool(note(Outcome.WholeHost(Optional[HostId]()), current)))
        var emptying = Outcome.WholeHost(Optional[HostId](_host("h-9")))
        var got = note(emptying, current)
        assert_true(Bool(got))
        assert_true(got.value().code == QueueCode.WaitingForWholeHost)
        assert_true(Bool(got.value().event))
        assert_true(got.value().event.value() == JobEventKind.WaitingForWholeHost)


def test_a_sequence_of_outcomes_is_decided_in_order() raises:
    """A sequence of outcomes in one pass is decided in order, each against the code the ones before it left: a refusal
    then pass 1's "no room" keeps failing over, a second refusal is a second attempt, and a placement ends it."""
    var outcomes = List[Outcome]()
    outcomes.append(Outcome.Waiting(False))
    outcomes.append(Outcome.Refused(_refused(RefusalCode.Capacity, Optional[String]())))
    outcomes.append(Outcome.Waiting(True))
    outcomes.append(Outcome.Refused(_refused(RefusalCode.Capacity, Optional[String]("r-b"))))
    outcomes.append(Outcome.Placed(_host("h-4")))
    var noted = notes(QueueCode.Unspecified, outcomes)
    assert_equal(len(noted), 4)
    assert_true(noted[0].code == QueueCode.WaitingForCapacity)
    assert_true(noted[0].event.value() == JobEventKind.WaitingForCapacity)
    assert_false(noted[0].attempt)
    assert_true(noted[1].code == QueueCode.FailingOver)
    assert_true(noted[1].event.value() == JobEventKind.FailingOver)
    assert_true(noted[1].attempt)
    assert_true(noted[2].code == QueueCode.FailingOver)
    assert_true(noted[2].event.value() == JobEventKind.FailingOver)
    assert_true(noted[2].attempt)
    assert_true(noted[3].code == QueueCode.Placed)
    assert_true(noted[3].event.value() == JobEventKind.Placed)
    assert_true(noted[3].attempt)
    var only = List[Outcome]()
    only.append(Outcome.Waiting(True))
    assert_equal(len(notes(QueueCode.FailingOver, only)), 0)


def test_a_whole_host_job_waits_for_a_whole_host_naming_its_mark() raises:
    """A whole-host job that was not committed waits for a whole host, naming the host being emptied for it when it has
    one; the event comes with the change of code only."""
    var marked = note(Outcome.WholeHost(Optional[HostId](_host("h-1"))), QueueCode.Unspecified)
    _same(
        marked,
        QueueNote(
            code=QueueCode.WaitingForWholeHost,
            detail="host h-1 is being emptied for the job",
            event=_event(JobEventKind.WaitingForWholeHost),
            host=None,
            attempt=False,
        ),
    )
    var unmarked = note(Outcome.WholeHost(Optional[HostId]()), QueueCode.WaitingForWholeHost)
    _same(
        unmarked,
        QueueNote(
            code=QueueCode.WaitingForWholeHost,
            detail="no whole host is free",
            event=Optional[JobEventKind](),
            host=None,
            attempt=False,
        ),
    )


def test_a_refused_acquire_is_an_attempt_with_an_event_every_time() raises:
    """A capacity refusal fails over, a quota refusal backs off: each is an attempt with its own event, also when the job
    already showed that code."""
    var capacity = note(
        Outcome.Refused(_refused(RefusalCode.Capacity, Optional[String]("r-a"))),
        QueueCode.FailingOver,
    )
    _same(
        capacity,
        QueueNote(
            code=QueueCode.FailingOver,
            detail="cloud refused offer big in zone r-a for capacity; the next zone, offer or provider is asked",
            event=_event(JobEventKind.FailingOver),
            host=None,
            attempt=True,
        ),
    )
    var quota = note(
        Outcome.Refused(_refused(RefusalCode.Quota, Optional[String]())),
        QueueCode.WaitingForCapacity,
    )
    _same(
        quota,
        QueueNote(
            code=QueueCode.QuotaBackoff,
            detail="cloud refused offer big for quota; it is passed over until 6000 ms",
            event=_event(JobEventKind.QuotaBackoff),
            host=None,
            attempt=True,
        ),
    )


def test_a_quota_refusal_without_a_pass_over_names_no_end() raises:
    """A quota refusal recorded without what it passes over says no end."""
    var refused = _refused(RefusalCode.Quota, Optional[String]("z"))
    refused.passed_over = Optional[PassUntil]()
    var quota = note(Outcome.Refused(refused^), QueueCode.Unspecified)
    assert_true(Bool(quota))
    assert_equal(quota.value().detail, "cloud refused offer big in zone z for quota")


def test_a_shape_or_denied_refusal_records_nothing() raises:
    """A refusal for shape or a denied acquire is no state of the world: it records nothing."""
    var codes = List[RefusalCode]()
    codes.append(RefusalCode.Shape)
    codes.append(RefusalCode.Denied)
    for code in codes:
        var got = note(Outcome.Refused(_refused(code, Optional[String]())), QueueCode.Unspecified)
        assert_false(Bool(got))


def test_a_launch_ends_failing_over_and_waits_for_the_machine() raises:
    """A machine launched for the job takes it out of failing over: it waits for the machine, named, with an event for
    the change; and pass 1's "no room" does not take its place."""
    assert_false(Bool(note(Outcome.Waiting(True), QueueCode.WaitingForMachine)))
    var launched = note(Outcome.Launched("m-7"), QueueCode.FailingOver)
    _same(
        launched,
        QueueNote(
            code=QueueCode.WaitingForMachine,
            detail="machine m-7 was launched for the job; it waits for the machine to join",
            event=_event(JobEventKind.WaitingForMachine),
            host=None,
            attempt=False,
        ),
    )


def test_a_placement_is_an_attempt_with_its_host() raises:
    """A placement is an attempt with a placed event naming its host, from any code."""
    var codes = List[QueueCode]()
    codes.append(QueueCode.Unspecified)
    codes.append(QueueCode.Placed)
    codes.append(QueueCode.QuotaBackoff)
    for current in codes:
        var placed = note(Outcome.Placed(_host("h-2")), current)
        _same(
            placed,
            QueueNote(
                code=QueueCode.Placed,
                detail="placed on host h-2",
                event=_event(JobEventKind.Placed),
                host=Optional[HostId](_host("h-2")),
                attempt=True,
            ),
        )


def test_a_requeue_waits_for_a_whole_host_with_its_host() raises:
    """A failed whole-host prepare sends the job back to wait for a whole host, with a requeue event naming the host; it
    is no attempt of its own."""
    var requeued = note(Outcome.Requeued(_host("h-3")), QueueCode.Placed)
    _same(
        requeued,
        QueueNote(
            code=QueueCode.WaitingForWholeHost,
            detail="the whole-host prepare on host h-3 failed; the job is queued again",
            event=_event(JobEventKind.Requeued),
            host=Optional[HostId](_host("h-3")),
            attempt=False,
        ),
    )


def _requeued_note(code: QueueCode, detail: String, host: String) raises -> QueueNote:
    return QueueNote(
        code=code,
        detail=detail,
        event=_event(JobEventKind.Requeued),
        host=Optional[HostId](_host(host)),
        attempt=False,
    )


def test_a_held_refusal_waits_again_with_its_host() raises:
    """A start a held host refused sends the job back to wait as it waited before it was placed: for room when it books a
    share of a host, for a whole host when it books one, with a `REQUEUED` event naming the host; it is no attempt of its
    own. Catches a held refusal noted as a failed whole-host prepare, or as an attempt."""
    var detail = "host h-4 is held for maintenance and refused the start; the job is queued again"
    var held = Outcome.HeldRequeued(_host("h-4"), False)
    _same(note(held, QueueCode.Placed), _requeued_note(QueueCode.WaitingForCapacity, detail, "h-4"))
    var whole = Outcome.HeldRequeued(_host("h-4"), True)
    _same(note(whole, QueueCode.Placed), _requeued_note(QueueCode.WaitingForWholeHost, detail, "h-4"))


def test_a_capacity_refusal_waits_again_with_its_host() raises:
    """A start a host refused for capacity sends the job back to wait for room, whatever it books, with a `REQUEUED`
    event naming the host and the reason in the detail; it is no attempt of its own, and it is the same note whatever
    code the job showed. Catches a capacity refusal noted as a held host, as a failed whole-host prepare or as an
    attempt."""
    var capacity = Outcome.CapacityRequeued(_host("h-5"))
    var codes = List[QueueCode]()
    codes.append(QueueCode.Placed)
    codes.append(QueueCode.WaitingForCapacity)
    for current in codes:
        _same(
            note(capacity, current),
            _requeued_note(
                QueueCode.WaitingForCapacity,
                "host h-5 had no room for the job when its start reached it; the job is queued again",
                "h-5",
            ),
        )


def test_a_bundle_pending_refusal_waits_again_with_its_host() raises:
    """A start a host refused while it fetches the job's bundle sends the job back to wait as it waited before (for a
    whole host when it books one, else for room), with a `REQUEUED` event naming the host and the fetch in the detail; it
    is no attempt of its own, and it is the same note whatever code the job showed. Catches a bundle-pending refusal
    noted as a held host, as no room, or as an attempt, and a whole-host job told to wait for room."""
    var detail = "host h-6 is still fetching the job's bundle and refused the start; the job is queued again"
    for whole_host in [False, True]:
        var code = QueueCode.WaitingForCapacity
        if whole_host:
            code = QueueCode.WaitingForWholeHost
        var pending = Outcome.BundlePendingRequeued(_host("h-6"), whole_host)
        var codes = List[QueueCode]()
        codes.append(QueueCode.Placed)
        codes.append(code)
        for current in codes:
            _same(note(pending, current), _requeued_note(code, detail, "h-6"))


def test_an_input_refusal_waits_again_with_its_host() raises:
    """A start whose host's input provider did not mount a source of the job in time sends the job back to wait as it
    waited before (for a whole host when it books one, else for room), with a `REQUEUED` event naming the host and the
    provider's wait in the detail; it is no attempt of its own, and it is the same note whatever code the job showed.
    Catches an input requeue noted as a held host, as a bundle fetch or as an attempt, and a whole-host job told to wait
    for room."""
    var detail = "the input provider of host h-7 did not mount the job's input in time; the job is queued again"
    for whole_host in [False, True]:
        var code = QueueCode.WaitingForCapacity
        if whole_host:
            code = QueueCode.WaitingForWholeHost
        var waited = Outcome.InputRequeued(_host("h-7"), whole_host)
        var codes = List[QueueCode]()
        codes.append(QueueCode.Placed)
        codes.append(code)
        for current in codes:
            _same(note(waited, current), _requeued_note(code, detail, "h-7"))


def main() raises:
    test_a_job_placed_nowhere_waits_for_capacity_with_an_event_on_the_change_only()
    test_nothing_free_records_nothing_on_a_job_that_pass_2_explains()
    test_a_sequence_of_outcomes_is_decided_in_order()
    test_a_whole_host_job_waits_for_a_whole_host_naming_its_mark()
    test_a_refused_acquire_is_an_attempt_with_an_event_every_time()
    test_a_quota_refusal_without_a_pass_over_names_no_end()
    test_a_shape_or_denied_refusal_records_nothing()
    test_a_launch_ends_failing_over_and_waits_for_the_machine()
    test_a_placement_is_an_attempt_with_its_host()
    test_a_requeue_waits_for_a_whole_host_with_its_host()
    test_a_held_refusal_waits_again_with_its_host()
    test_a_capacity_refusal_waits_again_with_its_host()
    test_a_bundle_pending_refusal_waits_again_with_its_host()
    test_an_input_refusal_waits_again_with_its_host()
    print("test_queue_status: PASS")
