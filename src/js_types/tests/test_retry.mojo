# =============================================================================
# test_retry.mojo: a job's retry policy and the decision it gives at the end of
# each attempt: which ends retry, how many attempts a policy allows, and the
# wait before the next one, doubled, capped and jittered by SHA-256 of the job
# id and the attempt.
#
# The ported tests of crates/js-types/src/retry.rs (`each_outcome_is_classed_
# as_the_table_says`, `a_jobs_own_failure_never_retries`, `an_unknown_refusal_
# code_is_the_hosts`, `a_job_fault_refusal_never_retries`, `an_exhausted_pool_
# bound_or_a_cancel_never_retries`, `zero_and_one_mean_one_attempt`, `the_last_
# attempt_ends_the_job`, `the_largest_max_attempts_is_accepted`, `backoff_
# doubles_to_its_cap_with_bounded_jitter`, `an_agent_refusal_keeps_its_code_
# and_a_retry_its_wait`, `the_initial_wait_is_the_policys_cut_to_an_hour`),
# then the waits of fixed jobs pinned to the Rust values, and the words of the
# variants. The list of the job's own fault codes is private to the module, so
# the tests hold their own copy and check each of its codes through `decide`.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_types import (
    AttemptEnd,
    Decision,
    JobId,
    RetryPolicy,
    decide,
)

comptime MS = UInt64(1_000_000)
comptime SEC = UInt64(1_000_000_000)


def _job(id: String) raises -> JobId:
    return JobId.parse(id)


def _refused(code: String) -> AttemptEnd:
    return AttemptEnd.AgentRefused(code)


def _some(ns: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](ns)


def _none() -> Optional[UInt64]:
    return Optional[UInt64]()


def _many() -> RetryPolicy:
    """A policy with attempts left at every attempt number below `u32::MAX`,
    and its waits at their defaults."""
    return RetryPolicy(UInt32.MAX, _none(), _none())


def _policy(
    max_attempts: UInt32, initial: Optional[UInt64], max: Optional[UInt64]
) -> RetryPolicy:
    return RetryPolicy(max_attempts, initial, max)


def _after(policy: RetryPolicy, attempt: UInt32, id: String) raises -> Decision:
    """What follows attempt `attempt` of the job `id` that lost its host."""
    return decide(policy, AttemptEnd.HostLost(), attempt, _job(id))


def _retry(wait_ns: UInt64) -> Decision:
    return Decision.Retry(wait_ns)


def _waits_within(decision: Decision, low: UInt64, high: UInt64) -> Bool:
    """Whether `decision` is a retry whose wait is at least `low` and below
    `high`."""
    return (
        decision.is_retry() and decision.wait_ns >= low and decision.wait_ns < high
    )


def _same(got: Decision, want: Decision, what: String) raises:
    assert_true(got == want, what)


def _is_retry(
    policy: RetryPolicy, end: AttemptEnd, attempt: UInt32, id: JobId
) -> Bool:
    return decide(policy, end, attempt, id).is_retry()


def _never_retries(end: AttemptEnd) raises:
    """`end` ends the job at each attempt number given, under a policy that
    retries a lost host at the same attempt: the end alone decides it."""
    var id = _job("job-1")
    var attempts: List[UInt32] = [UInt32(1), UInt32(2), UInt32(13), UInt32.MAX - 1]
    for i in range(len(attempts)):
        var attempt = attempts[i]
        assert_true(
            _is_retry(_many(), AttemptEnd.HostLost(), attempt, id),
            "the policy has attempts left at attempt " + String(attempt),
        )
        assert_true(
            decide(_many(), end, attempt, id) == Decision.End(),
            String(end) + " at attempt " + String(attempt),
        )


def _job_fault_codes() -> List[String]:
    """The refusal codes that name the job's own fault, sorted."""
    return [
        "bundle-denied",
        "bundle-digest-required",
        "bundle-index",
        "bundle-not-allowed",
        "bundle-registry-not-allowed",
        "image-digest-required",
        "image-not-allowed",
        "invalid-bundle",
        "invalid-env",
        "invalid-file",
        "invalid-image",
        "invalid-job",
        "invalid-mount",
        "invalid-program",
        "platform-mismatch",
        "provider-refused",
        "reserved-label",
        "wall-time-not-positive",
    ]


def test_each_outcome_is_classed_as_the_table_says() raises:
    """Each row of the table in section 3.3 of the design, one case per row,
    under a policy with attempts left: the five rows marked "retries" give a
    retry, and every other row ends the job. Catches a row classed the other
    way, such as a non-zero exit that retries or a start timeout that ends the
    job."""
    var rows: List[String] = [
        "exit code 0",
        "a non-zero exit",
        "stopped at the wall limit",
        "stopped for memory",
        "the kernel ended it for host memory (outside the policy)",
        "a host path or port failed while it ran",
        "lost",
        "the start timed out",
        "an input could not be read on the host",
        "refused with a code of the host",
        "refused with a code of the job",
        "the queue wait ran out",
        "max_replace prepares failed",
        "the client cancelled it",
    ]
    var ends = [
        AttemptEnd.Succeeded(),
        AttemptEnd.Exited(),
        AttemptEnd.WallLimit(),
        AttemptEnd.Memory(),
        AttemptEnd.HostMemory(),
        AttemptEnd.InputFailed(),
        AttemptEnd.HostLost(),
        AttemptEnd.StartTimeout(),
        AttemptEnd.InputUnavailable(),
        _refused("host-tainted"),
        _refused("invalid-job"),
        AttemptEnd.NoCapacity(),
        AttemptEnd.ExclusiveNotReady(),
        AttemptEnd.Cancelled(),
    ]
    var retries = [
        False, False, False, False, False, False, True, True,
        True, True, False, False, False, False,
    ]
    var id = _job("job-1")
    assert_equal(len(rows), len(ends))
    assert_equal(len(rows), len(retries))
    for i in range(len(rows)):
        assert_equal(
            _is_retry(_many(), ends[i], 1, id), retries[i], String(rows[i])
        )


def test_a_jobs_own_failure_never_retries() raises:
    """A non-zero exit, the wall limit, a memory stop and an input failure
    while the job ran end the job at the first attempt, later ones and the last
    but one, and so does a host-memory end, which the job service retries
    outside the policy. Catches the service retrying a job's own failure, and
    the policy retrying a host-memory end a second time on top of the
    service's own requeue."""
    _never_retries(AttemptEnd.Exited())
    _never_retries(AttemptEnd.WallLimit())
    _never_retries(AttemptEnd.Memory())
    _never_retries(AttemptEnd.InputFailed())
    _never_retries(AttemptEnd.Succeeded())
    _never_retries(AttemptEnd.HostMemory())


def test_an_unknown_refusal_code_is_the_hosts() raises:
    """A refusal code this crate does not know is the host's and retries: a
    code a later agent may add, the empty code, and near misses of a job-fault
    code (another case, a trailing space). Every host code of a start the
    agents send today retries. Catches an unknown code read as the job's fault,
    which would end a job a host's new fault refused."""
    var id = _job("job-1")
    var codes: List[String] = [
        "a-code-from-a-later-agent",
        "",
        "Invalid-Job",
        "invalid-job ",
        "host-tainted",
        "quota-unavailable",
        "input-not-allowed",
        "input-unavailable",
        "provider-failed",
        "network-above-ceiling",
        "port-above-ceiling",
        "ports-not-supported",
        "native-unsupported",
        "vm-unavailable",
        "image-unsupported-here",
        "run-unsupported",
        "rootfs-unsupported-here",
        "no-full-disk-access",
        "bundle-unsupported",
        "bundle-not-held",
        "bundle-no-space",
        "bundle-fetch-failed",
        "bundle-os-too-old",
        "bundle-xcode-mismatch",
        "xcode-not-held",
        "fuse-device-not-allowed",
        "fuse-jobs-not-allowed",
        "host-jobs-not-allowed",
    ]
    var faults = _job_fault_codes()
    for i in range(len(codes)):
        var code = String(codes[i])
        for k in range(len(faults)):
            assert_true(faults[k] != code, code + " is listed as a fault of the job")
        assert_true(
            _is_retry(_many(), _refused(code), 1, id),
            "the code " + code + " retries",
        )


def test_a_job_fault_refusal_never_retries() raises:
    """A refusal with each code naming the job's own fault ends the job, under
    a policy with attempts left; the codes the design names and the host's two
    other bundle trust-policy codes are among them, and no code is listed
    twice. Catches a bad job retried on host after host until its attempts run
    out."""
    var faults = _job_fault_codes()
    var named: List[String] = [
        "invalid-job",
        "invalid-file",
        "invalid-image",
        "image-not-allowed",
        "bundle-not-allowed",
        "bundle-denied",
        "bundle-registry-not-allowed",
        "provider-refused",
    ]
    for i in range(len(named)):
        var found = False
        for k in range(len(faults)):
            if faults[k] == String(named[i]):
                found = True
        assert_true(found, String(named[i]) + " is the job's")
    for i in range(1, len(faults)):
        assert_true(faults[i - 1] < faults[i], "sorted, no code twice")
    for i in range(len(faults)):
        _never_retries(_refused(faults[i]))


def test_an_exhausted_pool_bound_or_a_cancel_never_retries() raises:
    """`NoCapacity`, `ExclusiveNotReady` and a cancel end the job, under a
    policy that retries a lost host at the same attempt. Catches a retry that
    outlives the pool's bound on waiting or the whole-host bound, and a cancel
    that does not win."""
    _never_retries(AttemptEnd.NoCapacity())
    _never_retries(AttemptEnd.ExclusiveNotReady())
    _never_retries(AttemptEnd.Cancelled())


def test_zero_and_one_mean_one_attempt() raises:
    """A `max_attempts` of 0 or 1 ends the job after its first attempt (named
    1, or 0 as an older record names it) for every end that retries, and 2
    retries it. Catches 0 read as "no limit", or 1 read as one retry."""
    var id = _job("job-1")
    var retrying = [
        AttemptEnd.HostLost(),
        AttemptEnd.StartTimeout(),
        AttemptEnd.InputUnavailable(),
        _refused("host-tainted"),
    ]
    for i in range(len(retrying)):
        for max_attempts in range(2):
            for attempt in range(2):
                assert_true(
                    decide(
                        _policy(UInt32(max_attempts), _none(), _none()),
                        retrying[i],
                        UInt32(attempt),
                        id,
                    )
                    == Decision.End(),
                    "max_attempts "
                    + String(max_attempts)
                    + ", attempt "
                    + String(attempt),
                )
        for attempt in range(2):
            assert_true(
                _is_retry(
                    _policy(2, _none(), _none()),
                    retrying[i],
                    UInt32(attempt),
                    id,
                ),
                "max_attempts 2, attempt " + String(attempt),
            )


def test_the_last_attempt_ends_the_job() raises:
    """Under a `max_attempts` of 3 attempts 1 and 2 retry and attempt 3 ends
    the job, as does an attempt past it. Catches an off-by-one that gives one
    attempt too many or too few."""
    var id = _job("job-1")
    var three = _policy(3, _none(), _none())
    for attempt in range(1, 3):
        assert_true(
            _is_retry(three, AttemptEnd.StartTimeout(), UInt32(attempt), id),
            "attempt " + String(attempt),
        )
    var ending: List[UInt32] = [UInt32(3), UInt32(4), UInt32.MAX]
    for i in range(len(ending)):
        assert_true(
            decide(three, AttemptEnd.StartTimeout(), ending[i], id)
            == Decision.End(),
            "attempt " + String(ending[i]),
        )


def test_the_largest_max_attempts_is_accepted() raises:
    """A `max_attempts` of `u32::MAX` is taken as given: the last but one
    attempt retries, with a wait within the ceiling, and attempt `u32::MAX`
    ends the job. Catches a ceiling the server does not set, and an overflow at
    the largest attempt number."""
    var id = _job("job-1")
    _same(
        decide(_many(), AttemptEnd.HostLost(), UInt32.MAX - 1, id),
        _retry(300 * SEC),
        "the default longest wait",
    )
    _same(
        decide(_many(), AttemptEnd.HostLost(), UInt32.MAX, id),
        Decision.End(),
        "the last attempt ends",
    )


def test_backoff_doubles_to_its_cap_with_bounded_jitter() raises:
    """The backoff of section 3.4: the wait doubles with each attempt from the
    initial wait, with a jitter of at least 0 and under a tenth; the doubling
    stops after 12; the defaults are 10 s and the larger of 300 s and the
    initial wait; both waits are cut to an hour; the longest wait caps the
    jitter too; an initial wait of 0 waits 0; and one job's attempt waits the
    same every time, pinned to SHA-256 of the id and the attempt's 4 big-endian
    bytes. Catches a wait that grows otherwise, an exponent that overflows, a
    default or ceiling that is not the design's, and a jitter that is drawn at
    random or scaled past a tenth."""
    # Doubling, with the jitter in [0, 0.1) of each base.
    var roomy = _policy(UInt32.MAX, _some(MS), _some(3600 * SEC))
    for attempt in range(1, 13):
        var base = MS * (UInt64(1) << UInt64(attempt - 1))
        var got = _after(roomy, UInt32(attempt), "job-1")
        assert_true(
            _waits_within(got, base, base + base // 10),
            "attempt " + String(attempt) + ": " + String(got.wait_ns),
        )
    # The exponent stops at 12: attempts 13 and later wait about 4.096 s.
    var late: List[UInt32] = [UInt32(13), UInt32(14), UInt32(1000), UInt32.MAX - 1]
    for i in range(len(late)):
        var got = _after(roomy, late[i], "job-1")
        assert_true(
            _waits_within(got, 4096 * MS, 4096 * MS + 4096 * MS // 10),
            "attempt " + String(late[i]) + ": " + String(got.wait_ns),
        )

    # Defaults: 10 s, then a longest wait of 300 s. The first three are pinned.
    var defaults = _many()
    _same(_after(defaults, 1, "job-1"), _retry(10_879_015_696), "job-1 at 1")
    _same(_after(defaults, 2, "job-1"), _retry(20_491_825_561), "job-1 at 2")
    _same(_after(defaults, 1, "job-2"), _retry(10_353_226_127), "job-2 at 1")
    _same(
        _after(defaults, 6, "job-1"),
        _retry(300 * SEC),
        "320 s and more is cut",
    )
    # The default longest wait follows an initial wait above 300 s, and caps
    # its jitter.
    var long = _policy(9, _some(400 * SEC), _none())
    _same(_after(long, 1, "job-1"), _retry(400 * SEC), "above 300 s")
    # Both waits are cut to an hour.
    var over = _policy(9, _some(7200 * SEC), _none())
    _same(_after(over, 1, "job-1"), _retry(3600 * SEC), "initial cut")
    var high_cap = _policy(9, _some(1000 * SEC), _some(10_000 * SEC))
    _same(_after(high_cap, 3, "job-1"), _retry(3600 * SEC), "cap cut")
    var both_over = _policy(9, _some(7200 * SEC), _some(7200 * SEC))
    _same(_after(both_over, 1, "job-1"), _retry(3600 * SEC), "both cut")
    # The largest waits the API can carry are cut before any arithmetic, at
    # every attempt.
    var largest = _some(UInt64(UInt32.MAX) * SEC)
    var attempts: List[UInt32] = [UInt32(1), UInt32(13), UInt32.MAX - 1]
    for i in range(len(attempts)):
        var huge = _policy(UInt32.MAX, largest, _none())
        _same(_after(huge, attempts[i], "job-1"), _retry(3600 * SEC), "huge")
        var huge_both = _policy(UInt32.MAX, largest, largest)
        _same(
            _after(huge_both, attempts[i], "job-1"),
            _retry(3600 * SEC),
            "huge both",
        )
    # A longest wait below the initial one (refused at submit) still bounds
    # the wait.
    var low_cap = _policy(9, _none(), _some(5 * SEC))
    _same(_after(low_cap, 1, "job-1"), _retry(5 * SEC), "low cap")
    # An initial wait of 0 waits 0.
    var zero = _policy(9, _some(0), _none())
    _same(_after(zero, 5, "job-1"), _retry(0), "zero")

    # The same job and attempt wait the same; another job or attempt has its
    # own jitter.
    _same(
        _after(defaults, 3, "job-7"),
        _after(defaults, 3, "job-7"),
        "the same job waits the same",
    )
    assert_true(
        _after(defaults, 1, "job-1") != _after(defaults, 1, "job-2"),
        "another job has its own jitter",
    )
    # The attempt is 4 fixed bytes, so `job-1` with attempt 12 and `job-11`
    # with attempt 2 draw different jitters: the jitter is the wait over its
    # base, less 1.
    var a = _after(roomy, 12, "job-1").wait_ns
    var b = _after(roomy, 2, "job-11").wait_ns
    var jitter_a = Float64(a - 2048 * MS) / Float64(2048 * MS)
    var jitter_b = Float64(b - 2 * MS) / Float64(2 * MS)
    assert_true(jitter_a != jitter_b, "the attempt is fixed width")

    # Over many jobs, the jitter spans its range and never reaches a tenth.
    var all_within = True
    var some_small = False
    var some_large = False
    for n in range(1000):
        var got = _after(defaults, 1, "job-" + String(n))
        if not _waits_within(got, 10 * SEC, 11 * SEC):
            all_within = False
        if _waits_within(got, 10 * SEC, 10_100 * MS):
            some_small = True
        if _waits_within(got, 10_900 * MS, 11 * SEC):
            some_large = True
    assert_true(all_within, "every jitter is in [0, a tenth)")
    assert_true(some_small, "some jitter is small")
    assert_true(some_large, "some jitter is near a tenth")


def test_the_jitter_of_fixed_jobs_equals_rust() raises:
    """The waits of fixed jobs under the default policy (10 s, longest 300 s),
    which are the Rust values: the jitter is the first 8 bytes, big-endian, of
    SHA-256 of the job id and the attempt's 4 big-endian bytes, over 10 times
    2^64. The three the Rust test pins are among them."""
    var defaults = _many()
    var jobs: List[String] = ["job-1", "job-1", "job-2", "job-1", "job-7", "job-1", "job-1"]
    var attempts: List[Int] = [1, 2, 1, 3, 3, 4, 5]
    var waits: List[UInt64] = [
        UInt64(10_879_015_696),
        20_491_825_561,
        10_353_226_127,
        40_068_366_972,
        42_905_859_957,
        84_169_766_314,
        170_876_700_434,
    ]
    for i in range(len(jobs)):
        _same(
            _after(defaults, UInt32(attempts[i]), String(jobs[i])),
            _retry(waits[i]),
            String(jobs[i]) + " at attempt " + String(attempts[i]),
        )


def test_an_agent_refusal_keeps_its_code_and_a_retry_its_wait() raises:
    """The two agent refusals are told apart by their code alone, and a retry
    names its wait. Catches a variant that drops the agent's code, which the
    classing needs to tell a fault of the host from one of the job."""
    var host = _refused("host-tainted")
    var job = _refused("invalid-job")
    assert_true(host != job)
    assert_true(host.copy() == host)
    assert_equal(host.code, "host-tainted")
    assert_equal(job.code, "invalid-job")
    var retry = Decision.Retry(10 * SEC)
    assert_true(retry != Decision.End())
    assert_true(retry != Decision.Retry(11 * SEC))
    assert_true(retry == Decision.Retry(10 * SEC))
    assert_equal(retry.wait_ns, 10 * SEC)


def test_the_initial_wait_is_the_policys_cut_to_an_hour() raises:
    """The effective initial wait is the policy's own, 10 seconds when it gives
    none, and an hour for one above an hour, whatever the longest wait says.
    Catches a submit check that compares a longest wait with a default other
    than the one `decide` waits, or with an initial wait `decide` cuts."""
    var none = _policy(3, _none(), _none())
    assert_equal(none.initial_wait(), 10 * SEC, "the default")
    assert_equal(
        _policy(3, _none(), _some(SEC)).initial_wait(),
        10 * SEC,
        "the longest wait plays no part",
    )
    assert_equal(_policy(3, _some(0), _none()).initial_wait(), 0, "none at all")
    assert_equal(
        _policy(3, _some(42 * SEC), _some(600 * SEC)).initial_wait(),
        42 * SEC,
        "as given",
    )
    assert_equal(
        _policy(3, _some(3600 * SEC), _none()).initial_wait(),
        3600 * SEC,
        "an hour",
    )
    assert_equal(
        _policy(3, _some(3601 * SEC), _none()).initial_wait(),
        3600 * SEC,
        "cut to an hour",
    )
    assert_equal(
        _policy(3, _some(UInt64(UInt32.MAX) * SEC), _none()).initial_wait(),
        3600 * SEC,
        "the largest a client can send",
    )


def test_a_wait_past_the_largest_duration_is_cut_to_an_hour_before_it_is_used() raises:
    """An initial wait of the largest number of nanoseconds a duration holds is
    cut to an hour like any other, at the first attempt and at the last that
    doubles it."""
    var policy = _policy(UInt32.MAX, _some(UInt64.MAX), _some(UInt64.MAX))
    assert_equal(policy.initial_wait(), 3600 * SEC)
    _same(_after(policy, 1, "job-1"), _retry(3600 * SEC), "first")
    _same(_after(policy, 13, "job-1"), _retry(3600 * SEC), "doubled 12 times")


def test_each_end_has_its_variant_test_and_its_words() raises:
    """Each variant of an end answers its own `is_` test and no other, and an
    end is written as its variant, an agent's refusal with its code."""
    var ends = [
        AttemptEnd.Succeeded(),
        AttemptEnd.Exited(),
        AttemptEnd.WallLimit(),
        AttemptEnd.Memory(),
        AttemptEnd.HostMemory(),
        AttemptEnd.InputFailed(),
        AttemptEnd.HostLost(),
        AttemptEnd.StartTimeout(),
        AttemptEnd.InputUnavailable(),
        _refused("host-tainted"),
        AttemptEnd.NoCapacity(),
        AttemptEnd.ExclusiveNotReady(),
        AttemptEnd.Cancelled(),
    ]
    var names: List[String] = [
        "Succeeded",
        "Exited",
        "WallLimit",
        "Memory",
        "HostMemory",
        "InputFailed",
        "HostLost",
        "StartTimeout",
        "InputUnavailable",
        'AgentRefused { code: "host-tainted" }',
        "NoCapacity",
        "ExclusiveNotReady",
        "Cancelled",
    ]
    for i in range(len(ends)):
        assert_equal(String(ends[i]), String(names[i]))
        for k in range(len(ends)):
            assert_equal(ends[i] == ends[k], i == k)
    assert_true(ends[0].is_succeeded())
    assert_true(ends[1].is_exited())
    assert_true(ends[2].is_wall_limit())
    assert_true(ends[3].is_memory())
    assert_true(ends[4].is_host_memory())
    assert_true(ends[5].is_input_failed())
    assert_true(ends[6].is_host_lost())
    assert_true(ends[7].is_start_timeout())
    assert_true(ends[8].is_input_unavailable())
    assert_true(ends[9].is_agent_refused())
    assert_true(ends[10].is_no_capacity())
    assert_true(ends[11].is_exclusive_not_ready())
    assert_true(ends[12].is_cancelled())
    assert_false(ends[0].is_exited())
    assert_false(ends[9].is_host_lost())


def test_a_decision_is_a_retry_or_an_end() raises:
    """A decision answers `is_retry` or `is_end`, one of them, and an end is
    written `End`."""
    var end = Decision.End()
    var retry = Decision.Retry(5)
    assert_true(end.is_end())
    assert_false(end.is_retry())
    assert_true(retry.is_retry())
    assert_false(retry.is_end())
    assert_equal(String(end), "End")


def test_a_policy_equals_its_copy_until_a_field_differs() raises:
    """A policy is equal to its copy and differs when its attempts, its
    initial wait or its longest wait differs."""
    var p = _policy(3, _some(SEC), _some(2 * SEC))
    assert_true(p == p)
    assert_false(p == _policy(4, _some(SEC), _some(2 * SEC)))
    assert_false(p == _policy(3, _some(2 * SEC), _some(2 * SEC)))
    assert_false(p == _policy(3, _some(SEC), _some(3 * SEC)))
    assert_false(p == _policy(3, _none(), _some(2 * SEC)))
    assert_false(p == _policy(3, _some(SEC), _none()))


def main() raises:
    test_each_outcome_is_classed_as_the_table_says()
    test_a_jobs_own_failure_never_retries()
    test_an_unknown_refusal_code_is_the_hosts()
    test_a_job_fault_refusal_never_retries()
    test_an_exhausted_pool_bound_or_a_cancel_never_retries()
    test_zero_and_one_mean_one_attempt()
    test_the_last_attempt_ends_the_job()
    test_the_largest_max_attempts_is_accepted()
    test_backoff_doubles_to_its_cap_with_bounded_jitter()
    test_the_jitter_of_fixed_jobs_equals_rust()
    test_an_agent_refusal_keeps_its_code_and_a_retry_its_wait()
    test_the_initial_wait_is_the_policys_cut_to_an_hour()
    test_a_wait_past_the_largest_duration_is_cut_to_an_hour_before_it_is_used()
    test_each_end_has_its_variant_test_and_its_words()
    test_a_decision_is_a_retry_or_an_end()
    test_a_policy_equals_its_copy_until_a_field_differs()
    print("test_retry: PASS")
