# =============================================================================
# test_callback.mojo: the completion callback of a job as the store keeps it:
# its forms and texts, the wait between tries, and how a claim, an answer and a
# boot move the row `callback/<job id>`.
#
# The ported tests of crates/js-jobs/src/callback_tests.rs, under their Rust
# names. Differences from the Rust code: times are `StoreTime` of nanoseconds;
# a claim's fields are asserted one by one where Rust compares a tuple; the
# SHA-256 of the key is also checked against its known first and last bytes.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from crypto import sha256
from js_state import StoreTime
from js_types import CallbackAnswer, FailureClass, JobId, SigningKey

from js_jobs._time import secs_ns
from js_jobs.callback import (
    CallbackKey,
    CallbackState,
    CallbackStatus,
    Held,
    JobCallback,
    LONGEST_CALLBACK_WAIT_NS,
    quoted,
)
from js_jobs.callback_record import CallbackRecord, wait_after_ns
from js_jobs.ids import InstanceId


def at(secs: UInt64) -> StoreTime:
    """The time `secs` seconds after the store clock's origin."""
    return StoreTime(secs_ns(secs))


def _key_of(fill: UInt8) raises -> SigningKey:
    return SigningKey.new(List[UInt8](length=32, fill=fill))


def key() raises -> SigningKey:
    """The key every test signs with."""
    return _key_of(UInt8(ord("k")))


def asked(deadline_seconds: Optional[UInt32]) raises -> JobCallback:
    """A callback to a URL with a reference in its path, tried for
    `deadline_seconds`."""
    return JobCallback(
        url="https://hooks.example/js-done/secret-ref?token=t",
        key=CallbackKey.Key(key()),
        deadline_seconds=deadline_seconds.copy(),
    )


def armed(deadline_seconds: Optional[UInt32]) raises -> CallbackRecord:
    """The armed row of `asked` for the job `job-1`."""
    return CallbackRecord.armed(
        JobId.parse("job-1"),
        asked(deadline_seconds),
        key(),
        String("d2ViaG9vaw"),
    )


def pending() raises -> CallbackRecord:
    """`armed`, due at 100 s with its deadline at 160 s."""
    var row = armed(Optional[UInt32](UInt32(60))).due(at(100), at(10_000))
    assert_true(Bool(row))
    return row.value().copy()


def _is_at(found: Optional[StoreTime], secs: UInt64) -> Bool:
    return Bool(found) and found.value() == at(secs)


def _is_none(found: Optional[StoreTime]) -> Bool:
    return not found


def _sixty() -> Optional[UInt32]:
    return Optional[UInt32](UInt32(60))


def _no_deadline() -> Optional[UInt32]:
    return Optional[UInt32]()


def test_a_claims_debug_shows_its_job_and_webhook_id_alone() raises:
    """The whole text of a claim whose URL carries a reference in its path and
    query is the job and the `webhook-id`, nothing of the URL or the key.
    Catches a derived text coming back, which prints the URL whole into a log
    line or a failed assertion."""
    var claimed = pending().claimed(InstanceId("server-a"), at(100))
    assert_true(Bool(claimed.claim))
    var claim = claimed.claim.value().copy()
    assert_equal(
        String(claim),
        String(
            'CallbackClaim { job: JobId("job-1"), webhook_id: "d2ViaG9vaw", .. }'
        ),
    )


def test_a_callbacks_debug_shows_its_deadline_alone() raises:
    """The whole text of a job's callback and of its key in both forms: the
    deadline alone, and the form's name.
    Catches a derived text, which would print the URL (and its reference) or
    the key's bytes into any log line that prints a job."""
    var callback = asked(_sixty())
    assert_equal(
        String(callback),
        String("JobCallback { deadline_seconds: Some(60), .. }"),
    )
    assert_equal(
        String(asked(_no_deadline())),
        String("JobCallback { deadline_seconds: None, .. }"),
    )
    assert_equal(String(callback.key), String("Key(..)"))
    assert_equal(
        String(CallbackKey.Digest(callback.key.digest())), String("Digest(..)")
    )


def test_a_callback_is_compared_by_its_keys_digest() raises:
    """Two callbacks ask for the same when their URL, deadline and key's SHA-256
    agree, whichever form each key is in, and differ when any of the three does;
    and a digested callback holds the key's SHA-256 and nothing else changed.
    Catches a comparison of the key's form rather than its digest (a resubmit
    after the end would conflict) and one that leaves a field out (a resubmit
    with another URL would be the same job)."""
    var callback = asked(_sixty())
    var digested = callback.digested()
    var input = key().as_bytes()
    var expected = sha256(Span(input))
    var got = digested.key.digest().bytes()
    assert_equal(len(got), 32)
    for i in range(32):
        assert_equal(got[i], expected[i])
    assert_equal(got[0], UInt8(0x5E))
    assert_equal(got[1], UInt8(0x31))
    assert_equal(got[2], UInt8(0x8F))
    assert_equal(got[3], UInt8(0x8C))
    assert_equal(got[30], UInt8(0xE0))
    assert_equal(got[31], UInt8(0x1F))
    assert_equal(digested.url, callback.url)
    assert_equal(Int(digested.deadline_seconds.value()), 60)
    assert_true(digested.key.is_digest())
    assert_true(callback.key.is_key())
    assert_true(callback.same_as(digested) and digested.same_as(callback))
    assert_true(digested.digested() == digested)
    assert_false(callback.key == digested.key)
    var others = List[JobCallback]()
    others.append(
        JobCallback(
            url="https://hooks.example/js-done/other",
            key=callback.key.copy(),
            deadline_seconds=callback.deadline_seconds.copy(),
        )
    )
    others.append(
        JobCallback(
            url=callback.url,
            key=CallbackKey.Key(_key_of(UInt8(ord("o")))),
            deadline_seconds=callback.deadline_seconds.copy(),
        )
    )
    others.append(asked(_no_deadline()))
    for i in range(len(others)):
        assert_false(callback.same_as(others[i]), String(others[i]))


def test_the_wait_doubles_from_five_seconds_to_ten_minutes() raises:
    """The wait after each failed try is 5 s, doubling, capped at 10 minutes,
    also for the largest try count.
    Catches a wait that never doubles, a cap left out, and an exponent that
    overflows."""
    var want: List[UInt64] = [5, 5, 10, 20, 40, 80, 160, 320, 600, 600]
    for tries in range(10):
        assert_equal(wait_after_ns(UInt32(tries)), secs_ns(want[tries]), String(tries))
    assert_equal(wait_after_ns(UInt32.MAX), LONGEST_CALLBACK_WAIT_NS)


def test_an_armed_row_is_made_due_once() raises:
    """An armed row is made due at the end with its first try then and its
    deadline the end plus the one it asked for (a day when it asked for none),
    cut to the retention end; and a row that is not armed is not made due again.
    Catches a deadline counted from the submit, one not cut, and a second end
    that moves a delivery on."""
    var made = armed(_sixty()).due(at(100), at(10_000))
    assert_true(Bool(made))
    var due = made.value().copy()
    assert_true(due.state == CallbackState.Pending)
    assert_true(_is_at(due.next_try_at, 100))
    assert_true(_is_at(due.deadline_at, 160))
    assert_true(_is_at(due.due_at(), 100))
    var day = armed(_no_deadline()).due(at(100), at(1_000_000))
    assert_true(Bool(day))
    assert_true(_is_at(day.value().deadline_at, 86_500))
    var cut = armed(_no_deadline()).due(at(100), at(200))
    assert_true(Bool(cut))
    assert_true(_is_at(cut.value().deadline_at, 200))
    assert_false(Bool(due.due(at(300), at(10_000))))
    assert_true(_is_none(armed(_sixty()).due_at()))
    assert_false(armed(_sixty()).claimable(StoreTime(UInt64.MAX)))


def test_a_claim_holds_the_row_or_expires_it() raises:
    """A claim is one more try at its time, held for 30 s by its instance, the
    claim naming the job, URL, key and `webhook-id`; held, the row is claimable
    again only at the claim's end. A claim at or past the deadline, and one of a
    row without a key, expire the row instead, erase its key and make no claim.
    Catches a claim that counts no try, one that holds the row for another time,
    and a call sent past its deadline."""
    var by = InstanceId("server-a")
    var made = pending().claimed(by, at(110))
    var held = made.record.copy()
    assert_true(Bool(made.claim))
    var claim = made.claim.value().copy()
    var row = pending()
    assert_true(claim.job == row.job)
    assert_equal(claim.url, row.url)
    assert_true(claim.key == key())
    assert_equal(claim.webhook_id, String("d2ViaG9vaw"))
    assert_equal(Int(held.tries), 1)
    assert_true(_is_at(held.last_try_at, 110))
    assert_true(_is_at(held.claim_until, 140))
    assert_true(held.holds(claim.held))
    assert_true(_is_at(held.due_at(), 140))
    assert_false(held.claimable(at(139)))
    assert_true(held.claimable(at(140)))
    var other = Held(by=InstanceId("server-b"), tries=1)
    assert_false(held.holds(other))
    var earlier = Held(by=InstanceId("server-a"), tries=0)
    assert_false(held.holds(earlier))
    assert_false(pending().holds(claim.held))

    var expired = pending().claimed(by, at(160))
    assert_false(Bool(expired.claim))
    assert_true(expired.record.state == CallbackState.Expired)
    assert_false(Bool(expired.record.key))
    assert_equal(Int(expired.record.tries), 0)
    assert_true(_is_none(expired.record.next_try_at))

    var keyless = pending()
    keyless.key = Optional[SigningKey]()
    var gone = keyless.copy().claimed(by, at(110))
    assert_true(gone.record.state == CallbackState.Expired)
    assert_false(Bool(gone.claim))


def test_each_answer_moves_the_row() raises:
    """A 2xx delivers at its time and a 410 abandons, each erasing the key and
    the claim; a failure keeps its class, frees the claim and is due again after
    the wait, cut to the deadline, and a failure at the deadline expires the
    row.
    Catches an answer that keeps the key after the delivery ended, a retry past
    the deadline, and a failure that keeps the claim (so no other instance could
    take the row)."""
    var by = InstanceId("server-a")
    var held = pending().claimed(by, at(100)).record.copy()
    var delivered = held.copy().answered(CallbackAnswer.Delivered(), at(101))
    assert_true(delivered.state == CallbackState.Delivered)
    assert_true(_is_at(delivered.delivered_at, 101))
    assert_false(Bool(delivered.key))
    assert_false(Bool(delivered.claimed_by))
    assert_true(_is_none(delivered.due_at()))
    var abandoned = held.copy().answered(CallbackAnswer.Abandoned(), at(101))
    assert_true(abandoned.state == CallbackState.Abandoned)
    assert_true(_is_none(abandoned.delivered_at))
    assert_false(Bool(abandoned.key))
    var failed = held.copy().answered(
        CallbackAnswer.Failed(FailureClass.RefusedAddress), at(101)
    )
    assert_true(failed.state == CallbackState.Pending)
    assert_true(_is_at(failed.next_try_at, 106))
    assert_true(failed.last_failure.value() == FailureClass.RefusedAddress)
    assert_false(Bool(failed.claimed_by))
    assert_true(_is_none(failed.claim_until))
    assert_true(Bool(failed.key))
    var cut = held.copy().answered(
        CallbackAnswer.Failed(FailureClass.Failed), at(158)
    )
    assert_true(_is_at(cut.next_try_at, 160))
    var late = held.copy().answered(
        CallbackAnswer.Failed(FailureClass.Failed), at(160)
    )
    assert_true(late.state == CallbackState.Expired)
    assert_false(Bool(late.key))
    assert_true(late.last_failure.value() == FailureClass.Failed)
    var undated = pending()
    undated.deadline_at = Optional[StoreTime]()
    var again = undated.copy().answered(
        CallbackAnswer.Failed(FailureClass.Failed), at(101)
    )
    assert_true(_is_at(again.next_try_at, 106))


def test_a_boot_raises_only_a_pending_deadline_below_it() raises:
    """A boot puts a pending row's deadline below the floor at the floor; a later
    deadline, an armed row and a delivered one are left.
    Catches a raise that lowers a deadline, or that gives a row whose delivery
    ended a deadline again."""
    var made = pending().raised_at_boot(at(500))
    assert_true(Bool(made))
    var raised = made.value().copy()
    assert_true(_is_at(raised.deadline_at, 500))
    raised.deadline_at = pending().deadline_at.copy()
    assert_true(raised == pending())
    assert_false(Bool(pending().raised_at_boot(at(160))))
    assert_false(Bool(armed(_sixty()).raised_at_boot(at(500))))
    var delivered = pending().answered(CallbackAnswer.Delivered(), at(101))
    assert_false(Bool(delivered.raised_at_boot(at(500))))


def test_a_status_reads_the_row() raises:
    """A row's status is its state, tries, last try, last failure, delivery time
    and deadline.
    Catches a status that shows another field in place of one."""
    var held = pending().claimed(InstanceId("server-a"), at(110)).record.copy()
    var failed = held.copy().answered(
        CallbackAnswer.Failed(FailureClass.Failed), at(111)
    )
    var want = CallbackStatus(
        state=CallbackState.Pending,
        tries=1,
        last_try_at=Optional[StoreTime](at(110)),
        last_failure=Optional[FailureClass](FailureClass.Failed),
        delivered_at=Optional[StoreTime](),
        deadline_at=Optional[StoreTime](at(160)),
    )
    assert_true(failed.status() == want)


def test_the_callback_states_have_the_codes_the_row_writes() raises:
    """The five states are coded 0 to 4 in declaration order, read back by
    `from_code`, named as Rust names them, and a byte above 4 names none.
    Catches a renumbered state, which would read an old row as another state."""
    var names: List[String] = [
        "Armed",
        "Pending",
        "Delivered",
        "Expired",
        "Abandoned",
    ]
    for code in range(5):
        var state = CallbackState.from_code(UInt8(code))
        assert_true(Bool(state))
        assert_equal(Int(state.value().code()), code)
        assert_equal(String(state.value()), names[code])
    assert_false(Bool(CallbackState.from_code(5)))
    assert_false(Bool(CallbackState.from_code(UInt8.MAX)))


def test_quoted_escapes_a_string_as_rusts_debug_does() raises:
    """`quoted` writes a string in double quotes with `"`, `\\`, newline, return,
    tab and NUL escaped as Rust's `escape_debug` writes them, any other control
    byte as `\\u{..}` in lowercase hex without leading zeros, and every other byte
    as it is. Catches a NUL written as `\\u{0}`, a control byte written raw (a log
    line split by a callback URL), an escape left out, and text dropped beside
    an escape."""
    assert_equal(quoted(String("")), String('""'))
    assert_equal(quoted(String("plain é")), String('"plain é"'))
    var text = (
        String('a"b\\c\nd\re\tf')
        + chr(1)
        + "g"
        + chr(0x1F)
        + "h"
        + chr(0x7F)
        + "i"
        + chr(0)
        + "j"
    )
    assert_equal(
        quoted(text),
        String('"a\\"b\\\\c\\nd\\re\\tf\\u{1}g\\u{1f}h\\u{7f}i\\0j"'),
    )


def main() raises:
    test_a_claims_debug_shows_its_job_and_webhook_id_alone()
    test_a_callbacks_debug_shows_its_deadline_alone()
    test_a_callback_is_compared_by_its_keys_digest()
    test_the_wait_doubles_from_five_seconds_to_ten_minutes()
    test_an_armed_row_is_made_due_once()
    test_a_claim_holds_the_row_or_expires_it()
    test_each_answer_moves_the_row()
    test_a_boot_raises_only_a_pending_deadline_below_it()
    test_a_status_reads_the_row()
    test_the_callback_states_have_the_codes_the_row_writes()
    test_quoted_escapes_a_string_as_rusts_debug_does()
    print("test_callback: PASS")
