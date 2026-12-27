# =============================================================================
# test_states.mojo: the codes, names and order of the small enums of the job
# tables, and the table of moves between job states.
#
# The ported cases of the codec's code tables (crates/js-jobs/src/codec.rs and
# codec/*_fields.rs: the byte each enum value is written as, and the byte that
# names no value) and `a_job_moves_only_along_the_table` of
# crates/js-jobs/src/record_tests.rs (the full product of states).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import StoreTime
from js_jobs.states import (
    AllocationStep,
    AttemptOutcome,
    DispatchKind,
    EndReason,
    Exclusion,
    Isolation,
    JobState,
    LostCause,
    NetworkPolicy,
    ResultReason,
    ScaleMark,
    SizedFrom,
    StartFailure,
    may_move,
)


def _failures() -> List[StartFailure]:
    return [
        StartFailure.NoCapacity,
        StartFailure.StartTimeout,
        StartFailure.ExclusiveNotReady,
        StartFailure.AgentRefused,
        StartFailure.InputUnavailable,
    ]


def _states() -> List[JobState]:
    var out: List[JobState] = [
        JobState.Queued,
        JobState.Placed,
        JobState.Starting,
        JobState.Running,
        JobState.Succeeded,
        JobState.Failed,
        JobState.Cancelled,
        JobState.Lost,
    ]
    var failures = _failures()
    for i in range(len(failures)):
        out.append(JobState.failed_to_start(failures[i]))
    return out^


def test_start_failures_have_their_codes_and_names() raises:
    """The five start failures are coded 0 to 4 in declaration order, read back
    from their codes, written as their Rust names, and 5 names none.
    Catches a start failure renumbered or renamed, which would move every
    stored `FailedToStart` state."""
    var names: List[String] = [
        "NoCapacity",
        "StartTimeout",
        "ExclusiveNotReady",
        "AgentRefused",
        "InputUnavailable",
    ]
    var all = _failures()
    for i in range(len(all)):
        assert_equal(Int(all[i].code()), i)
        assert_equal(String(all[i]), names[i])
        assert_true(StartFailure.from_code(UInt8(i)).value() == all[i])
        assert_equal(StartFailure.from_code(UInt8(i)).value().name(), names[i])
    assert_false(Bool(StartFailure.from_code(5)))
    assert_false(Bool(StartFailure.from_code(255)))
    assert_false(StartFailure.NoCapacity == StartFailure.StartTimeout)


def test_job_states_have_their_codes_and_names() raises:
    """The thirteen job states are coded 0 to 12 (the eight plain states, then
    `FailedToStart` of each failure), read back from their codes, and written as
    Rust's `Debug` text; 13 names no state.
    Catches a job state renumbered, a `FailedToStart` code that does not follow
    its failure, and a name that drops the failure."""
    var names: List[String] = [
        "Queued",
        "Placed",
        "Starting",
        "Running",
        "Succeeded",
        "Failed",
        "Cancelled",
        "Lost",
        "FailedToStart(NoCapacity)",
        "FailedToStart(StartTimeout)",
        "FailedToStart(ExclusiveNotReady)",
        "FailedToStart(AgentRefused)",
        "FailedToStart(InputUnavailable)",
    ]
    var all = _states()
    assert_equal(len(all), 13)
    for i in range(len(all)):
        assert_equal(Int(all[i].code()), i)
        assert_equal(String(all[i]), names[i])
        assert_true(JobState.from_code(UInt8(i)).value() == all[i])
    assert_false(Bool(JobState.from_code(13)))
    assert_false(Bool(JobState.from_code(255)))
    assert_false(JobState.Queued == JobState.Placed)
    assert_false(
        JobState.failed_to_start(StartFailure.NoCapacity)
        == JobState.failed_to_start(StartFailure.StartTimeout)
    )
    assert_false(Bool(JobState.Queued.failure()))
    assert_true(
        JobState.failed_to_start(StartFailure.AgentRefused).failure().value()
        == StartFailure.AgentRefused
    )


def test_a_state_has_ended_from_succeeded_on() raises:
    """`Succeeded`, `Failed`, `Cancelled`, `Lost` and every `FailedToStart` have
    ended; `Queued`, `Placed`, `Starting` and `Running` have not.
    Catches an end test that counts `Running` or misses a `FailedToStart`."""
    var all = _states()
    for i in range(len(all)):
        assert_equal(all[i].is_ended(), i >= 4, String(all[i]))
    assert_true(JobState.failed_to_start(StartFailure.NoCapacity).is_failed_to_start())
    assert_false(JobState.Lost.is_failed_to_start())


def _expected_move(src: JobState, dst: JobState) -> Bool:
    """The table of moves, written out by cases of the Rust match."""
    if dst == JobState.Cancelled or dst == JobState.Lost:
        return not src.is_ended()
    if src == JobState.Placed and dst == JobState.Starting:
        return True
    if src == JobState.Starting and dst == JobState.Running:
        return True
    if src == JobState.Running and (
        dst == JobState.Succeeded or dst == JobState.Failed
    ):
        return True
    if dst == JobState.failed_to_start(StartFailure.NoCapacity):
        return src == JobState.Queued
    if dst == JobState.failed_to_start(StartFailure.ExclusiveNotReady):
        return src == JobState.Placed
    if dst.is_failed_to_start():
        return src == JobState.Placed or src == JobState.Starting
    return False


def test_a_job_moves_only_along_the_table() raises:
    """Over every pair of the thirteen states, a move is allowed exactly where
    the table says: placed to starting, starting to running, running to
    succeeded or failed, queued to no capacity, placed or starting to a timeout,
    a refusal or an unavailable input, placed to not-ready, and any state that
    has not ended to cancelled or lost; nothing else, the same state and every
    move out of an ended state included.
    Catches a move the table does not allow, and one it does that is refused."""
    var all = _states()
    var allowed = 0
    for i in range(len(all)):
        for j in range(len(all)):
            var want = _expected_move(all[i], all[j])
            assert_equal(
                may_move(all[i], all[j]),
                want,
                String(all[i]) + " to " + String(all[j]),
            )
            if want:
                allowed += 1
    # 2 + 2 (running to the two ends) + 1 (queued) + 1 (placed, not ready) +
    # 6 (placed or starting, three failures each) + 8 (not ended, two targets).
    assert_equal(allowed, 2 + 2 + 1 + 1 + 6 + 8)
    assert_true(may_move(JobState.Running, JobState.Cancelled))
    assert_false(may_move(JobState.Queued, JobState.Placed))
    assert_false(may_move(JobState.Placed, JobState.Queued))
    assert_false(may_move(JobState.Succeeded, JobState.Running))
    assert_false(may_move(JobState.Lost, JobState.Cancelled))


def test_allocation_steps_have_their_codes_and_names() raises:
    """The three steps are coded 0 to 2, read back, and written as their Rust
    names; 3 names none.
    Catches a step renumbered or renamed."""
    var all: List[AllocationStep] = [
        AllocationStep.Booked,
        AllocationStep.Releasing,
        AllocationStep.Freed,
    ]
    var names: List[String] = ["Booked", "Releasing", "Freed"]
    for i in range(len(all)):
        assert_equal(Int(all[i].code()), i)
        assert_equal(String(all[i]), names[i])
        assert_true(AllocationStep.from_code(UInt8(i)).value() == all[i])
    assert_false(Bool(AllocationStep.from_code(3)))


def test_end_reasons_have_their_codes_and_names() raises:
    """The eight end reasons are coded 0 to 7 in declaration order, read back,
    and written as their Rust names; 8 names none.
    Catches an end reason renumbered or renamed."""
    var all: List[EndReason] = [
        EndReason.Exited,
        EndReason.WallLimit,
        EndReason.Memory,
        EndReason.Cancelled,
        EndReason.HostAbsent,
        EndReason.FailedPrepare,
        EndReason.StartTimeout,
        EndReason.Refused,
    ]
    var names: List[String] = [
        "Exited",
        "WallLimit",
        "Memory",
        "Cancelled",
        "HostAbsent",
        "FailedPrepare",
        "StartTimeout",
        "Refused",
    ]
    for i in range(len(all)):
        assert_equal(Int(all[i].code()), i)
        assert_equal(String(all[i]), names[i])
        assert_true(EndReason.from_code(UInt8(i)).value() == all[i])
    assert_false(Bool(EndReason.from_code(8)))


def test_sized_from_is_coded_from_1_and_named_for_the_log() raises:
    """The four sources are coded 1 to 4, so 0 names none, written as their
    Rust names, and given to a placement's log as `class`, `fallback`, `cold`
    and `over-cap`.
    Catches a code that starts at 0 and a log name that is not the pinned
    text."""
    var all: List[SizedFrom] = [
        SizedFrom.Class,
        SizedFrom.Fallback,
        SizedFrom.Cold,
        SizedFrom.OverCap,
    ]
    var names: List[String] = ["Class", "Fallback", "Cold", "OverCap"]
    var logs: List[String] = ["class", "fallback", "cold", "over-cap"]
    for i in range(len(all)):
        assert_equal(Int(all[i].code()), i + 1)
        assert_equal(String(all[i]), names[i])
        assert_equal(all[i].as_str(), logs[i])
        assert_true(SizedFrom.from_code(UInt8(i + 1)).value() == all[i])
    assert_false(Bool(SizedFrom.from_code(0)))
    assert_false(Bool(SizedFrom.from_code(5)))


def test_isolation_scale_marks_and_network_policies_have_their_codes() raises:
    """`Contained` is 0 and `Host` 1; the marks `Draining` and `Releasing` are 1
    and 2 (0 names none); the policies are 0 to 2, and the first of them, Rust's
    `None`, is `Nothing` that writes `None`.
    Catches a mark coded from 0, a policy renumbered, and a first policy named
    for Mojo's keyword."""
    assert_equal(Int(Isolation.Contained.code()), 0)
    assert_equal(Int(Isolation.Host.code()), 1)
    assert_true(Isolation.from_code(1).value() == Isolation.Host)
    assert_true(Isolation.from_code(0).value() == Isolation.Contained)
    assert_false(Bool(Isolation.from_code(2)))
    assert_equal(String(Isolation.Contained), "Contained")
    assert_equal(String(Isolation.Host), "Host")

    assert_equal(Int(ScaleMark.Draining.code()), 1)
    assert_equal(Int(ScaleMark.Releasing.code()), 2)
    assert_true(ScaleMark.from_code(2).value() == ScaleMark.Releasing)
    assert_false(Bool(ScaleMark.from_code(0)))
    assert_false(Bool(ScaleMark.from_code(3)))
    assert_equal(String(ScaleMark.Draining), "Draining")
    assert_equal(String(ScaleMark.Releasing), "Releasing")

    assert_equal(Int(NetworkPolicy.Nothing.code()), 0)
    assert_equal(Int(NetworkPolicy.AllowList.code()), 1)
    assert_equal(Int(NetworkPolicy.Open.code()), 2)
    assert_true(NetworkPolicy.from_code(0).value() == NetworkPolicy.Nothing)
    assert_false(Bool(NetworkPolicy.from_code(3)))
    assert_equal(String(NetworkPolicy.Nothing), "None")
    assert_equal(String(NetworkPolicy.AllowList), "AllowList")
    assert_equal(String(NetworkPolicy.Open), "Open")


def test_dispatch_kinds_are_coded_1_and_2_and_start_comes_first() raises:
    """`Start` is 1 and `Stop` 2 (0 and 3 name none), written as their Rust
    names, and `Start` orders before `Stop`.
    Catches a kind coded from 0 and an order that puts a stop before a start."""
    assert_equal(Int(DispatchKind.Start.code()), 1)
    assert_equal(Int(DispatchKind.Stop.code()), 2)
    assert_true(DispatchKind.from_code(1).value() == DispatchKind.Start)
    assert_true(DispatchKind.from_code(2).value() == DispatchKind.Stop)
    assert_false(Bool(DispatchKind.from_code(0)))
    assert_false(Bool(DispatchKind.from_code(3)))
    assert_equal(String(DispatchKind.Start), "Start")
    assert_equal(String(DispatchKind.Stop), "Stop")
    assert_true(DispatchKind.Start < DispatchKind.Stop)
    assert_false(DispatchKind.Stop < DispatchKind.Start)
    assert_true(DispatchKind.Start <= DispatchKind.Start)
    assert_true(DispatchKind.Stop > DispatchKind.Start)


def test_result_reasons_outcomes_and_lost_causes_have_their_codes() raises:
    """The six result reasons are coded 0 to 5, the five attempt outcomes 0 to
    4, and `HostSilent` 0; each is read back, written as its Rust name, and the
    byte after the last names none.
    Catches a reason or an outcome renumbered or renamed."""
    var reasons: List[ResultReason] = [
        ResultReason.Exit,
        ResultReason.WallLimit,
        ResultReason.Memory,
        ResultReason.Cancelled,
        ResultReason.InputFailed,
        ResultReason.HostMemory,
    ]
    var reason_names: List[String] = [
        "Exit",
        "WallLimit",
        "Memory",
        "Cancelled",
        "InputFailed",
        "HostMemory",
    ]
    for i in range(len(reasons)):
        assert_equal(Int(reasons[i].code()), i)
        assert_equal(String(reasons[i]), reason_names[i])
        assert_true(ResultReason.from_code(UInt8(i)).value() == reasons[i])
    assert_false(Bool(ResultReason.from_code(6)))

    var outcomes: List[AttemptOutcome] = [
        AttemptOutcome.Succeeded,
        AttemptOutcome.Failed,
        AttemptOutcome.HostLost,
        AttemptOutcome.StartFailed,
        AttemptOutcome.Cancelled,
    ]
    var outcome_names: List[String] = [
        "Succeeded",
        "Failed",
        "HostLost",
        "StartFailed",
        "Cancelled",
    ]
    for i in range(len(outcomes)):
        assert_equal(Int(outcomes[i].code()), i)
        assert_equal(String(outcomes[i]), outcome_names[i])
        assert_true(AttemptOutcome.from_code(UInt8(i)).value() == outcomes[i])
    assert_false(Bool(AttemptOutcome.from_code(5)))

    assert_equal(Int(LostCause.HostSilent.code()), 0)
    assert_true(LostCause.from_code(0).value() == LostCause.HostSilent)
    assert_false(Bool(LostCause.from_code(1)))
    assert_equal(String(LostCause.HostSilent), "HostSilent")


def test_exclusions_keep_their_kind_and_their_end() raises:
    """A back-off, an exclusion until a time and an exclusion for life are coded
    0, 1 and 2; the first two keep their end, the last has none; two are equal
    only with the same kind and end (the end of `ForLife` is not compared); they
    write Rust's `Debug` text.
    Catches a back-off taken for a hard exclusion, an end dropped, and a
    `ForLife` that depends on the placeholder end."""
    var t = StoreTime(5)
    var later = StoreTime(6)
    var backoff = Exclusion.backoff(t)
    var until = Exclusion.until(t)
    var life = Exclusion.for_life()
    assert_equal(Int(backoff.code()), 0)
    assert_equal(Int(until.code()), 1)
    assert_equal(Int(life.code()), 2)
    assert_true(backoff.is_backoff())
    assert_true(until.is_until())
    assert_true(life.is_for_life())
    assert_false(until.is_backoff())
    assert_true(backoff.ends().value() == t)
    assert_true(until.ends().value() == t)
    assert_false(Bool(life.ends()))
    assert_false(backoff == until)
    assert_true(backoff == Exclusion.backoff(t))
    assert_false(backoff == Exclusion.backoff(later))
    assert_false(until == Exclusion.until(later))
    assert_true(life == Exclusion.for_life())
    assert_false(life == until)
    assert_equal(String(backoff), "Backoff(StoreTime(5ns))")
    assert_equal(String(until), "Until(StoreTime(5ns))")
    assert_equal(String(life), "ForLife")


def main() raises:
    test_start_failures_have_their_codes_and_names()
    test_job_states_have_their_codes_and_names()
    test_a_state_has_ended_from_succeeded_on()
    test_a_job_moves_only_along_the_table()
    test_allocation_steps_have_their_codes_and_names()
    test_end_reasons_have_their_codes_and_names()
    test_sized_from_is_coded_from_1_and_named_for_the_log()
    test_isolation_scale_marks_and_network_policies_have_their_codes()
    test_dispatch_kinds_are_coded_1_and_2_and_start_comes_first()
    test_result_reasons_outcomes_and_lost_causes_have_their_codes()
    test_exclusions_keep_their_kind_and_their_end()
    print("test_states: PASS")
