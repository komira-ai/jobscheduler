# =============================================================================
# test_queue.mojo: `QueueCode`, `JobEventKind` and `QueueNote`, why a queued
# job waits and what one outcome of a pass records on it.
#
# crates/js-types/src/queue.rs holds no test; these cases show its text,
# its order, its defaults and the comparison of a note.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import HostId, JobEventKind, QueueCode, QueueNote


def _codes() -> List[QueueCode]:
    var out = List[QueueCode]()
    out.append(QueueCode.Unspecified)
    out.append(QueueCode.WaitingForCapacity)
    out.append(QueueCode.WaitingForWholeHost)
    out.append(QueueCode.QuotaBackoff)
    out.append(QueueCode.FailingOver)
    out.append(QueueCode.Placed)
    out.append(QueueCode.WaitingForMachine)
    out.append(QueueCode.WaitingForRetry)
    return out^


def _kinds() -> List[JobEventKind]:
    var out = List[JobEventKind]()
    out.append(JobEventKind.Unspecified)
    out.append(JobEventKind.WaitingForCapacity)
    out.append(JobEventKind.WaitingForWholeHost)
    out.append(JobEventKind.QuotaBackoff)
    out.append(JobEventKind.FailingOver)
    out.append(JobEventKind.Placed)
    out.append(JobEventKind.Requeued)
    out.append(JobEventKind.WaitingForMachine)
    out.append(JobEventKind.RetryScheduled)
    return out^


def test_a_queue_code_writes_its_variant_name() raises:
    var names = List[String]()
    names.append("Unspecified")
    names.append("WaitingForCapacity")
    names.append("WaitingForWholeHost")
    names.append("QuotaBackoff")
    names.append("FailingOver")
    names.append("Placed")
    names.append("WaitingForMachine")
    names.append("WaitingForRetry")
    var codes = _codes()
    assert_equal(len(codes), len(names))
    for i in range(len(codes)):
        assert_equal(String(codes[i]), names[i])


def test_a_job_event_kind_writes_its_variant_name() raises:
    var names = List[String]()
    names.append("Unspecified")
    names.append("WaitingForCapacity")
    names.append("WaitingForWholeHost")
    names.append("QuotaBackoff")
    names.append("FailingOver")
    names.append("Placed")
    names.append("Requeued")
    names.append("WaitingForMachine")
    names.append("RetryScheduled")
    var kinds = _kinds()
    assert_equal(len(kinds), len(names))
    for i in range(len(kinds)):
        assert_equal(String(kinds[i]), names[i])


def test_what_is_not_recorded_reads_as_unspecified() raises:
    assert_true(QueueCode.default() == QueueCode.Unspecified)
    assert_true(JobEventKind.default() == JobEventKind.Unspecified)


def test_the_values_are_ordered_as_declared() raises:
    var codes = _codes()
    for i in range(len(codes)):
        for j in range(len(codes)):
            assert_equal(codes[i] < codes[j], i < j)
            assert_equal(codes[i] == codes[j], i == j)
    var kinds = _kinds()
    for i in range(len(kinds)):
        for j in range(len(kinds)):
            assert_equal(kinds[i] < kinds[j], i < j)
            assert_equal(kinds[i] == kinds[j], i == j)


def _note() raises -> QueueNote:
    return QueueNote(
        code=QueueCode.Placed,
        detail=String("placed on gpu-01"),
        event=Optional[JobEventKind](JobEventKind.Placed),
        host=Optional[HostId](HostId.new("gpu-01")),
        attempt=True,
    )


def test_a_note_carries_what_an_outcome_records() raises:
    var note = _note()
    assert_true(note.code == QueueCode.Placed)
    assert_equal(note.detail, "placed on gpu-01")
    assert_true(note.event.value() == JobEventKind.Placed)
    assert_equal(note.host.value().as_str(), "gpu-01")
    assert_true(note.attempt)


def test_a_note_may_name_no_event_and_no_host() raises:
    var note = QueueNote(
        code=QueueCode.WaitingForCapacity,
        detail=String("no room"),
        event=None,
        host=None,
        attempt=False,
    )
    assert_false(Bool(note.event))
    assert_false(Bool(note.host))
    assert_false(note.attempt)


def test_notes_compare_by_every_field() raises:
    assert_true(_note() == _note())
    var a = _note()
    a.code = QueueCode.FailingOver
    assert_false(a == _note())
    var b = _note()
    b.detail = String("else")
    assert_false(b == _note())
    var c = _note()
    c.event = None
    assert_false(c == _note())
    var d = _note()
    d.host = None
    assert_false(d == _note())
    var e = _note()
    e.attempt = False
    assert_false(e == _note())
    var f = _note()
    f.host = Optional[HostId](HostId.new("gpu-02"))
    assert_false(f == _note())
    var g = _note()
    g.event = Optional[JobEventKind](JobEventKind.Requeued)
    assert_false(g == _note())
    assert_true(_note().copy() == _note())


def main() raises:
    test_a_queue_code_writes_its_variant_name()
    test_a_job_event_kind_writes_its_variant_name()
    test_what_is_not_recorded_reads_as_unspecified()
    test_the_values_are_ordered_as_declared()
    test_a_note_carries_what_an_outcome_records()
    test_a_note_may_name_no_event_and_no_host()
    test_notes_compare_by_every_field()
    print("test_queue: PASS")
