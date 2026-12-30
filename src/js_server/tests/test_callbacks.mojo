# =============================================================================
# test_callbacks.mojo: one try of one due callback (js_server.callbacks:
# `pass_with`, `Delivery`, `CallbackSend`, `CallbackCounts`).
#
# Step J31 of docs/design/mojo-jobscheduler.md. The port of
# crates/js-lease-server/src/callbacks_tests.rs, which runs the delivery
# against a loopback HTTPS receiver; here the send is a fake that conforms to
# `CallbackSend`, answers what the test scripts and records what it was
# handed, so no test reaches a network. The job tables are a `JobStore` over
# the in-memory `Fake` wrapped in js_jobs_suite's `Interfere` (which fails the
# store when told), on a manual clock. Every try runs on the test's thread.
#
# Ported, case for case:
#   * `a_due_callback_is_sent_once_signed_and_recorded_delivered`: nothing due
#     claims nothing and calls nobody; after the job's end one send, handed
#     the job's URL, the key, the `webhook-id` and a timestamp that is the
#     claim's instant in seconds; the answer recorded (delivered, one try,
#     delivered at the answer's instant, after the claim's), counted; the next
#     pass finds nothing;
#   * `a_failure_waits_its_turn_and_a_410_abandons`: a failed answer leaves it
#     pending with the failure kept, due again 5 s after the answer (none
#     after 4 s, one after 5 s), then an abandoned answer ends it; each
#     counted under its result;
#   * `an_address_the_rule_refuses_is_never_called`: its recording and
#     counting half (a refused-address answer is recorded as that class and
#     counted under it); the rule's own refusal of an address is js_callback's
#     test;
#   * `a_url_this_build_refuses_is_not_sent`: the send is never called, the
#     try is a failure, counted;
#   * `an_answer_whose_claim_lapsed_records_nothing`;
#   * `a_store_that_fails_loses_no_callback`: no clock, no claim; an answer the
#     store fails to write is not counted and the callback is delivered after
#     its claim lapses (30 s).
# Added: a failed claim claims none; the webhook-timestamp is the claim's
# instant even when the send takes seconds; `pass_with` itself.
#
# Not ported, with the reason: the request's bytes (the POST line, the
# Standard Webhooks headers, the signature over the id and the timestamp, the
# `host` header) and the loopback TLS receiver are js_callback's tests of its
# `Sender`; the log lines the Rust tests read through a tracing subscriber
# (the job and result alone, never the URL's path or the key) have no
# subscriber in this port yet, so they are not asserted; the metrics recorder
# is `CallbackCounts` here.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_callback import CallbackUrl
from js_jobs.callback import (
    CallbackClaim,
    CallbackKey,
    CallbackState,
    CallbackStatus,
    JobCallback,
)
from js_jobs.ids import InstanceId, RandomIds
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob
from js_jobs_suite import Interfere, full_spec, signing_key
from js_state import Fake, Flaw, StoreTime
from js_types import CallbackAnswer, FailureClass, JobId, SigningKey

from js_server.callbacks import (
    CallbackCounts,
    CallbackSend,
    Delivery,
    pass_with,
)

comptime _SEC: UInt64 = 1_000_000_000
comptime _START_NS: UInt64 = 1_000_000 * _SEC
comptime _Store = Interfere[Fake]
comptime _Jobs = JobStore[_Store, RandomIds]

# What a send does besides answering, the first time it is called.
comptime _NOTHING = 0
comptime _LAPSE = 1
comptime _FAIL_STORE = 2
comptime _TAKES_SECONDS = 3


struct _Rig(Movable):
    """The job tables on a manual clock, and the clock."""

    var clock: ManualClock
    var store: ArcPointer[_Store]
    var jobs: ArcPointer[_Jobs]

    def __init__(out self) raises:
        var clock = ManualClock()
        clock.advance_ns(_START_NS)
        var store = ArcPointer[_Store](
            _Store(Fake.with_flaw(clock, Flaw.NONE))
        )
        var jobs = ArcPointer[_Jobs](_Jobs.new(store.copy(), RandomIds()))
        self.clock = clock^
        self.store = store^
        self.jobs = jobs^

    def ended(self, id: String, url: String) raises -> JobId:
        """Records the job `id` with a callback to `url`, and ends it by a
        cancel, so its callback is due now."""
        var spec = full_spec()
        spec.callback = Optional[JobCallback](
            JobCallback(
                url=url.copy(),
                key=CallbackKey.Key(signing_key()),
                deadline_seconds=Optional[UInt32](3600),
            )
        )
        var made = self.jobs[].insert_queued(
            NewJob(
                id=Optional[JobId](JobId.parse(id)),
                spec=spec^,
                priority=0,
                client=None,
            )
        )
        var job = made.record.id.copy()
        _ = self.jobs[].request_cancel(job)
        return job^

    def status(self, id: JobId) raises -> CallbackStatus:
        """Where the callback of `id` stands."""
        var found = self.jobs[].callback_status(id)
        assert_true(Bool(found), "a callback")
        return found.take()

    def now(self) raises -> StoreTime:
        """The store's clock now."""
        return self.jobs[].now()


struct _Seen(Movable):
    """What a scripted send was handed, what it answers, and what it does."""

    var urls: List[String]
    var jobs: List[JobId]
    var webhook_ids: List[String]
    var timestamps: List[UInt64]
    var keys: List[SigningKey]
    var replies: List[CallbackAnswer]
    var action: Int
    var acted: Bool
    var took: Int
    var clock: ManualClock
    var store: ArcPointer[_Store]
    var jobs_store: ArcPointer[_Jobs]

    def __init__(
        out self,
        rig: _Rig,
        var replies: List[CallbackAnswer],
        action: Int,
    ):
        self.urls = List[String]()
        self.jobs = List[JobId]()
        self.webhook_ids = List[String]()
        self.timestamps = List[UInt64]()
        self.keys = List[SigningKey]()
        self.replies = replies^
        self.action = action
        self.acted = False
        self.took = 0
        self.clock = rig.clock.copy()
        self.store = rig.store.copy()
        self.jobs_store = rig.jobs.copy()


struct _Script(CallbackSend, Copyable, Movable):
    """A send that answers its replies in order (the last one again after
    them), keeps what it was handed, and, the first time, does `action`."""

    var seen: ArcPointer[_Seen]

    def __init__(
        out self, rig: _Rig, var replies: List[CallbackAnswer], action: Int = _NOTHING
    ):
        self.seen = ArcPointer[_Seen](_Seen(rig, replies^, action))

    def send(
        mut self, url: CallbackUrl, claim: CallbackClaim, timestamp: UInt64
    ) -> CallbackAnswer:
        var at = len(self.seen[].urls)
        self.seen[].urls.append(String(url.as_str()))
        self.seen[].jobs.append(claim.job.copy())
        self.seen[].webhook_ids.append(claim.webhook_id.copy())
        self.seen[].timestamps.append(timestamp)
        self.seen[].keys.append(claim.key.copy())
        if not self.seen[].acted:
            self.seen[].acted = True
            self._act()
        var last = len(self.seen[].replies) - 1
        return self.seen[].replies[min(at, last)].copy()

    def _act(mut self):
        var action = self.seen[].action
        if action == _LAPSE:
            self.seen[].clock.advance_ns(30 * _SEC)
            try:
                var now = self.seen[].jobs_store[].now()
                var claims = self.seen[].jobs_store[].claim_callbacks(
                    InstanceId("server-b"), now, 1
                )
                self.seen[].took = len(claims)
            except:
                self.seen[].took = -1
        elif action == _FAIL_STORE:
            self.seen[].store[].fail_next()
        elif action == _TAKES_SECONDS:
            self.seen[].clock.advance_ns(3 * _SEC)

    def sent(self) -> Int:
        return len(self.seen[].urls)


def _one(answer: CallbackAnswer) -> List[CallbackAnswer]:
    var out = List[CallbackAnswer]()
    out.append(answer.copy())
    return out^


def _two(first: CallbackAnswer, second: CallbackAnswer) -> List[CallbackAnswer]:
    var out = List[CallbackAnswer]()
    out.append(first.copy())
    out.append(second.copy())
    return out^


def _counted(
    counts: CallbackCounts,
    delivered: UInt64,
    abandoned: UInt64,
    failed: UInt64,
    refused: UInt64,
) raises:
    """Asserts the counts after `delivered`, `abandoned`, `failed` and
    `refused` answers."""
    assert_equal(counts.delivered(), delivered)
    assert_equal(counts.abandoned(), abandoned)
    assert_equal(counts.failed(), failed)
    assert_equal(counts.refused_address(), refused)


def _delivery(rig: _Rig, script: _Script) -> Delivery[_Store, RandomIds, _Script]:
    """Delivery from the rig's tables as `server-a`, sending with `script`."""
    return Delivery[_Store, RandomIds, _Script](
        rig.jobs.copy(), script.copy(), InstanceId("server-a")
    )


def test_a_due_callback_is_sent_once_and_recorded_delivered() raises:
    """Asserts a pass with nothing due claims nothing and calls nobody; that a
    pass after the job's end sends its callback once, handed its URL as
    written, its key, a `webhook-id` of 22 characters and the claim's instant
    in seconds; that the 2xx is recorded (delivered, one try, last try at the
    claim's instant, delivered at the answer's later instant) and counted
    under `delivered`; and that the next pass finds nothing. Catches a
    callback sent before its job ends, sent twice, stamped with another
    instant, an answer not recorded or not counted."""
    var rig = _Rig()
    var script = _Script(rig, _one(CallbackAnswer.Delivered()))
    var delivery = _delivery(rig, script)
    assert_false(delivery.pass_once(), "nothing is due")
    assert_equal(script.sent(), 0)
    var url = "https://hooks.test/js-done/ref-9?k=v"
    var id = rig.ended("dl-1", url)
    assert_true(rig.status(id).state == CallbackState.Pending)
    var sent_at = rig.now()
    assert_true(delivery.pass_once(), "the due callback")
    assert_equal(script.sent(), 1)
    assert_equal(script.seen[].urls[0], url)
    assert_true(script.seen[].jobs[0] == id)
    assert_equal(script.seen[].webhook_ids[0].byte_length(), 22)
    assert_equal(script.seen[].timestamps[0], sent_at.ns // _SEC)
    assert_true(script.seen[].keys[0] == signing_key())
    var done = rig.status(id)
    assert_true(done.state == CallbackState.Delivered)
    assert_equal(done.tries, UInt32(1))
    assert_equal(done.last_try_at.value().ns, sent_at.ns)
    assert_false(Bool(done.last_failure))
    assert_true(done.delivered_at.value().ns > sent_at.ns)
    assert_false(delivery.pass_once(), "nothing more is due")
    assert_equal(script.sent(), 1)
    _counted(delivery.counts(), 1, 0, 0, 0)


def test_the_timestamp_is_the_claims_instant_whatever_the_send_takes() raises:
    """Asserts a send that takes 3 s of the store's time is handed the
    claim's instant in seconds, and the answer is recorded at the later
    instant. Catches a timestamp read after the send."""
    var rig = _Rig()
    var script = _Script(rig, _one(CallbackAnswer.Delivered()), _TAKES_SECONDS)
    var delivery = _delivery(rig, script)
    var id = rig.ended("ts-1", "https://hooks.test/x")
    var sent_at = rig.now()
    assert_true(delivery.pass_once())
    assert_equal(script.seen[].timestamps[0], sent_at.ns // _SEC)
    var done = rig.status(id)
    assert_true(done.delivered_at.value().ns >= sent_at.ns + 3 * _SEC)
    assert_true(done.delivered_at.value().ns // _SEC > sent_at.ns // _SEC)


def test_a_failure_waits_its_turn_and_a_410_abandons() raises:
    """Asserts a failed answer is recorded (still pending, `failed` its last
    failure, last try at the claim's instant); that the next try waits the
    first wait (5 s from the answer: none after 4 s, one after 5 s); and that
    an abandoned answer then ends it; each counted under its result. Catches
    a failure tried again at once, an abandoned callback tried again, and a
    count under the wrong result."""
    var rig = _Rig()
    var replies = _two(
        CallbackAnswer.Failed(FailureClass.Failed), CallbackAnswer.Abandoned()
    )
    var script = _Script(rig, replies^)
    var delivery = _delivery(rig, script)
    var id = rig.ended("fl-1", "https://hooks.test/secret-path")
    var tried_at = rig.now()
    assert_true(delivery.pass_once())
    var failed = rig.status(id)
    assert_true(failed.state == CallbackState.Pending)
    assert_equal(failed.tries, UInt32(1))
    assert_true(failed.last_failure.value() == FailureClass.Failed)
    assert_equal(failed.last_try_at.value().ns, tried_at.ns)
    rig.clock.advance_ns(4 * _SEC)
    assert_false(delivery.pass_once(), "the first wait has not passed")
    rig.clock.advance_ns(1 * _SEC)
    assert_true(delivery.pass_once(), "the first wait has passed")
    assert_true(rig.status(id).state == CallbackState.Abandoned)
    assert_equal(script.sent(), 2)
    _counted(delivery.counts(), 0, 1, 1, 0)


def test_a_refused_address_is_recorded_with_its_class_and_counted() raises:
    """Asserts a send that answers `refused-address` is recorded as a pending
    callback whose last failure is that class, and counted under it, not as a
    plain failure; two callbacks, two counts. Catches a refusal recorded or
    counted as a plain failure."""
    var rig = _Rig()
    var script = _Script(rig, _one(CallbackAnswer.Failed(FailureClass.RefusedAddress)))
    var delivery = _delivery(rig, script)
    for name in ["rf-metadata", "rf-own"]:
        var id = rig.ended(String(name), "https://hooks.test/x")
        assert_true(delivery.pass_once(), name)
        var status = rig.status(id)
        assert_true(status.state == CallbackState.Pending, name)
        assert_true(status.last_failure.value() == FailureClass.RefusedAddress, name)
    _counted(delivery.counts(), 0, 0, 0, 2)


def test_a_url_this_build_refuses_is_not_sent() raises:
    """Asserts a callback whose URL this build's submit would refuse (plain
    http to a name, recorded past the submit; another scheme) is never handed
    to the send: the try is recorded as a failure of class `failed` and
    counted. Catches such a URL sent, and a refusal that is not a failed
    try."""
    var rig = _Rig()
    var script = _Script(rig, _one(CallbackAnswer.Delivered()))
    var delivery = _delivery(rig, script)
    var id = rig.ended("rf-url", "http://hooks.test/secret-path")
    assert_true(delivery.pass_once())
    var status = rig.status(id)
    assert_true(status.state == CallbackState.Pending)
    assert_equal(status.tries, UInt32(1))
    assert_true(status.last_failure.value() == FailureClass.Failed)
    assert_equal(script.sent(), 0)
    _counted(delivery.counts(), 0, 0, 1, 0)
    var other = rig.ended("rf-scheme", "ftp://hooks.test/x")
    assert_true(delivery.pass_once())
    assert_true(rig.status(other).last_failure.value() == FailureClass.Failed)
    assert_equal(script.sent(), 0)
    _counted(delivery.counts(), 0, 0, 2, 0)


def test_an_answer_whose_claim_lapsed_records_nothing() raises:
    """Asserts that when a try's claim lapses during the send and another
    server claims the callback, the first server's answer records nothing and
    counts nothing: the row stays the other server's, with its two tries
    counted. Catches an answer written over another server's claim."""
    var rig = _Rig()
    var script = _Script(rig, _one(CallbackAnswer.Delivered()), _LAPSE)
    var delivery = _delivery(rig, script)
    var id = rig.ended("lp-1", "https://hooks.test/x")
    assert_true(delivery.pass_once())
    assert_equal(script.seen[].took, 1)
    var status = rig.status(id)
    assert_true(status.state == CallbackState.Pending)
    assert_equal(status.tries, UInt32(2))
    _counted(delivery.counts(), 0, 0, 0, 0)


def test_a_store_that_fails_loses_no_callback() raises:
    """Asserts a pass whose store cannot read its clock claims nothing; that
    an answer the store fails to write is not counted and leaves the callback
    to be tried again once its claim lapses (held at 29 s, lapsed at 30 s),
    when it is delivered. Catches a failure that ends the delivery, and a
    delivery counted that the store never recorded."""
    var rig = _Rig()
    var script = _Script(rig, _one(CallbackAnswer.Delivered()), _FAIL_STORE)
    var delivery = _delivery(rig, script)
    var id = rig.ended("sf-1", "https://hooks.test/x")
    rig.store[].fail_clock(True)
    assert_false(delivery.pass_once(), "no clock, no claim")
    assert_equal(script.sent(), 0)
    rig.store[].fail_clock(False)
    assert_true(delivery.pass_once(), "the answer is not recorded")
    assert_true(rig.status(id).state == CallbackState.Pending)
    _counted(delivery.counts(), 0, 0, 0, 0)
    rig.clock.advance_ns(29 * _SEC)
    assert_false(delivery.pass_once(), "the claim holds")
    rig.clock.advance_ns(1 * _SEC)
    assert_true(delivery.pass_once(), "the claim lapsed")
    assert_true(rig.status(id).state == CallbackState.Delivered)
    assert_equal(script.sent(), 2)
    _counted(delivery.counts(), 1, 0, 0, 0)


def test_a_claim_the_store_fails_claims_none() raises:
    """Asserts a pass whose claim commit fails answers that it claimed none,
    calls nobody and counts nothing, and that the next pass claims the
    callback. Catches a store error taken for a claim."""
    var rig = _Rig()
    var script = _Script(rig, _one(CallbackAnswer.Delivered()))
    var delivery = _delivery(rig, script)
    var id = rig.ended("cf-1", "https://hooks.test/x")
    rig.store[].fail_next()
    assert_false(delivery.pass_once(), "the claim failed")
    assert_equal(script.sent(), 0)
    assert_true(rig.status(id).state == CallbackState.Pending)
    assert_equal(rig.status(id).tries, UInt32(0))
    _counted(delivery.counts(), 0, 0, 0, 0)
    assert_true(delivery.pass_once())
    assert_equal(script.sent(), 1)
    _counted(delivery.counts(), 1, 0, 0, 0)


def test_pass_with_takes_the_tables_the_counts_the_claimer_and_the_send() raises:
    """Asserts the function both the threads and the in-process seam call
    makes the same try: nothing due is False and calls nobody; a due callback
    is claimed as the given instance, sent through the given send, recorded
    and counted in the given counts. Catches a pass that works only through
    `Delivery`."""
    var rig = _Rig()
    var script = _Script(rig, _one(CallbackAnswer.Delivered()))
    var counts = CallbackCounts()
    var by = InstanceId("server-c")
    assert_false(pass_with(rig.jobs[], counts, by, script))
    assert_equal(script.sent(), 0)
    var id = rig.ended("pw-1", "https://hooks.test/x")
    assert_true(pass_with(rig.jobs[], counts, by, script))
    assert_equal(script.sent(), 1)
    assert_true(rig.status(id).state == CallbackState.Delivered)
    _counted(counts, 1, 0, 0, 0)
    assert_false(pass_with(rig.jobs[], counts, by, script))
    assert_equal(script.sent(), 1)


def main() raises:
    test_a_due_callback_is_sent_once_and_recorded_delivered()
    test_the_timestamp_is_the_claims_instant_whatever_the_send_takes()
    test_a_failure_waits_its_turn_and_a_410_abandons()
    test_a_refused_address_is_recorded_with_its_class_and_counted()
    test_a_url_this_build_refuses_is_not_sent()
    test_an_answer_whose_claim_lapsed_records_nothing()
    test_a_store_that_fails_loses_no_callback()
    test_a_claim_the_store_fails_claims_none()
    test_pass_with_takes_the_tables_the_counts_the_claimer_and_the_send()
    print("test_callbacks: PASS")
