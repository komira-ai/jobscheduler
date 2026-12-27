# =============================================================================
# test_queue.mojo: the bound of a job's events, the time its code last changed,
# and its attempts; and the one test of node.rs (a session digest shows no
# bytes), which has no file of its own.
#
# The port of crates/js-jobs/src/queue_tests.rs (all nine tests) and of the
# in-file test of crates/js-jobs/src/node.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import StoreTime
from js_types import HostId, JobEventKind, QueueCode, QueueNote

from js_jobs.node import SessionDigest
from js_jobs.queue import JobEvent, MAX_JOB_EVENTS, QueueTrail


def _at(millis: UInt64) -> StoreTime:
    return StoreTime(millis * 1_000_000)


def _note(
    code: QueueCode, detail: String, event: Optional[JobEventKind]
) -> QueueNote:
    return QueueNote(
        code=code,
        detail=detail,
        event=event,
        host=Optional[HostId](),
        attempt=False,
    )


def _refused(n: Int) -> QueueNote:
    var note = _note(
        QueueCode.FailingOver,
        "refusal " + String(n),
        Optional[JobEventKind](JobEventKind.FailingOver),
    )
    note.attempt = True
    return note^


def _no_event() -> Optional[JobEventKind]:
    return Optional[JobEventKind]()


def test_a_new_trail_shows_nothing() raises:
    """A trail nothing was recorded on shows nothing: no code, detail, time,
    attempt or event. Catches a default trail that shows a code, a time or a
    count."""
    var trail = QueueTrail()
    assert_true(trail.code() == QueueCode.Unspecified)
    assert_equal(trail.detail(), "")
    assert_false(Bool(trail.since()))
    assert_equal(trail.attempts(), 0)
    assert_equal(len(trail.events()), 0)
    assert_equal(trail.dropped_events(), 0)


def test_appending_past_the_bound_keeps_the_newest_in_order_and_counts_the_dropped() raises:
    """Appending past the bound keeps the newest events in order and counts each
    one dropped. Catches a trail that keeps the oldest, reorders the kept, or
    miscounts the dropped."""
    var trail = QueueTrail()
    var total = MAX_JOB_EVENTS + 5
    for n in range(total):
        assert_true(trail.apply(_refused(n), _at(UInt64(n))))
    var events = trail.events()
    assert_equal(len(events), MAX_JOB_EVENTS)
    for i in range(len(events)):
        assert_equal(events[i].detail, "refusal " + String(i + 5))
    assert_true(events[0].at == _at(5))
    assert_equal(trail.dropped_events(), 5)
    assert_equal(trail.attempts(), UInt32(total))


def test_appending_up_to_the_bound_drops_nothing() raises:
    """Up to the bound nothing is dropped. Catches a trail that drops one event
    too early."""
    var trail = QueueTrail()
    for n in range(MAX_JOB_EVENTS):
        _ = trail.apply(_refused(n), _at(UInt64(n)))
    assert_equal(len(trail.events()), MAX_JOB_EVENTS)
    assert_equal(trail.dropped_events(), 0)


def test_a_detail_only_change_leaves_since_unchanged() raises:
    """A change of detail alone leaves the time the code changed as it was,
    appends no event, and is still a change to write. Catches a detail change
    that moves `since`, appends an event or reports no change."""
    var trail = QueueTrail()
    var first = _note(
        QueueCode.WaitingForWholeHost,
        "host a is being emptied for the job",
        Optional[JobEventKind](JobEventKind.WaitingForWholeHost),
    )
    assert_true(trail.apply(first, _at(100)))
    var moved = _note(
        QueueCode.WaitingForWholeHost,
        "host b is being emptied for the job",
        _no_event(),
    )
    assert_true(trail.apply(moved, _at(900)))
    assert_true(trail.since().value() == _at(100))
    assert_equal(trail.detail(), "host b is being emptied for the job")
    assert_equal(len(trail.events()), 1)


def test_the_same_note_again_changes_nothing() raises:
    """A note that changes nothing (same code, same detail, no event, no
    attempt) says so, so the caller writes nothing. Catches a repeat that is
    reported as a change, which would write the row again."""
    var trail = QueueTrail()
    var waiting = _note(
        QueueCode.WaitingForCapacity,
        "no open host can run the job",
        Optional[JobEventKind](JobEventKind.WaitingForCapacity),
    )
    assert_true(trail.apply(waiting, _at(1)))
    var again = _note(
        QueueCode.WaitingForCapacity, "no open host can run the job", _no_event()
    )
    var before = trail.copy()
    assert_false(trail.apply(again, _at(2)))
    assert_true(trail == before)


def test_a_code_change_moves_since_and_an_event_keeps_its_host() raises:
    """A change of code moves `since` to the time of the note, and an event
    keeps its host. Catches a code change that leaves `since`, and an event
    that loses its host."""
    var trail = QueueTrail()
    _ = trail.apply(_refused(0), _at(10))
    var host = HostId.new("h-1")
    var placed = QueueNote(
        code=QueueCode.Placed,
        detail="placed on host h-1",
        event=Optional[JobEventKind](JobEventKind.Placed),
        host=Optional[HostId](host.copy()),
        attempt=True,
    )
    assert_true(trail.apply(placed, _at(20)))
    assert_true(trail.code() == QueueCode.Placed)
    assert_true(trail.since().value() == _at(20))
    assert_equal(trail.attempts(), 2)
    var events = trail.events()
    var want = JobEvent(
        at=_at(20),
        kind=JobEventKind.Placed,
        detail="placed on host h-1",
        host=Optional[HostId](host.copy()),
    )
    assert_true(events[len(events) - 1] == want)


def test_attempts_and_dropped_events_saturate() raises:
    """The counts saturate rather than wrap. Catches an attempts or dropped
    count that wraps at the largest value."""
    var trail = QueueTrail.of_row(
        QueueCode.FailingOver,
        String(),
        Optional[StoreTime](_at(0)),
        UInt32.MAX,
        List[JobEvent](),
        UInt32.MAX,
    )
    for n in range(MAX_JOB_EVENTS + 1):
        _ = trail.apply(_refused(n), _at(1))
    assert_equal(trail.attempts(), UInt32.MAX)
    assert_equal(trail.dropped_events(), UInt32.MAX)


def test_a_trail_over_the_bound_is_trimmed_at_the_next_append() raises:
    """A trail read with more events than the bound (a later build's) is
    trimmed to the newest at the next append, each one dropped counted. Catches
    a trim that drops only the one event appended."""
    var events = List[JobEvent]()
    for n in range(MAX_JOB_EVENTS + 3):
        events.append(
            JobEvent(
                at=_at(UInt64(n)),
                kind=JobEventKind.FailingOver,
                detail="old " + String(n),
                host=Optional[HostId](),
            )
        )
    var trail = QueueTrail.of_row(
        QueueCode.FailingOver,
        String(),
        Optional[StoreTime](_at(0)),
        0,
        events^,
        1,
    )
    _ = trail.apply(_refused(99), _at(500))
    var kept = trail.events()
    assert_equal(len(kept), MAX_JOB_EVENTS)
    assert_equal(trail.dropped_events(), 5)
    assert_equal(kept[0].detail, "old 4")
    assert_equal(kept[len(kept) - 1].detail, "refusal 99")


def test_changed_by_tells_whether_notes_would_change_the_trail() raises:
    """A trail tells whether notes would change it without changing it: a repeat
    of its own status would not, a new detail, an event or an attempt would.
    Catches a check that applies the notes to the trail itself, or one that
    reports a repeat as a change."""
    var trail = QueueTrail()
    var first = _note(
        QueueCode.WaitingForCapacity,
        "room",
        Optional[JobEventKind](JobEventKind.WaitingForCapacity),
    )
    assert_true(trail.changed_by([first.copy()]))
    _ = trail.apply(first, _at(7))
    var before = trail.copy()
    var same = _note(QueueCode.WaitingForCapacity, "room", _no_event())
    assert_false(trail.changed_by([same.copy()]))
    assert_false(trail.changed_by(List[QueueNote]()))
    var other = _note(QueueCode.WaitingForCapacity, "other", _no_event())
    assert_true(trail.changed_by([same.copy(), other^]))
    assert_true(trail.changed_by([_refused(1)]))
    assert_true(trail == before)


def test_apply_all_compares_the_trail_before_and_after() raises:
    """Applying several notes says whether the trail ended other than it was: a
    note undone by the next one is no change, and nothing to apply is none.
    Catches an `apply_all` that reports a change when a note was undone."""
    var trail = QueueTrail()
    var first = _note(
        QueueCode.WaitingForCapacity,
        "room",
        Optional[JobEventKind](JobEventKind.WaitingForCapacity),
    )
    assert_true(trail.apply_all([first.copy()], _at(1)))
    var other = _note(QueueCode.WaitingForCapacity, "other", _no_event())
    var back = _note(QueueCode.WaitingForCapacity, "room", _no_event())
    assert_false(trail.apply_all([other^, back^], _at(2)))
    assert_false(trail.apply_all(List[QueueNote](), _at(3)))


def test_a_session_digest_shows_no_bytes() raises:
    """A session digest writes `SessionDigest(..)` and keeps its bytes. Catches
    a digest whose bytes a log of the record would show."""
    var bytes = List[UInt8]()
    for _ in range(32):
        bytes.append(0xAB)
    var digest = SessionDigest.new(bytes.copy())
    assert_equal(String(digest), "SessionDigest(..)")
    assert_true(digest.as_bytes() == bytes)


def main() raises:
    test_a_new_trail_shows_nothing()
    test_appending_past_the_bound_keeps_the_newest_in_order_and_counts_the_dropped()
    test_appending_up_to_the_bound_drops_nothing()
    test_a_detail_only_change_leaves_since_unchanged()
    test_the_same_note_again_changes_nothing()
    test_a_code_change_moves_since_and_an_event_keeps_its_host()
    test_attempts_and_dropped_events_saturate()
    test_a_trail_over_the_bound_is_trimmed_at_the_next_append()
    test_changed_by_tells_whether_notes_would_change_the_trail()
    test_apply_all_compares_the_trail_before_and_after()
    test_a_session_digest_shows_no_bytes()
    print("test_queue: PASS")
