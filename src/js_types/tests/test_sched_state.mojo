# =============================================================================
# test_sched_state.mojo: the StateMachine trait can be implemented by a plain
# value and driven from a list of inputs; the same inputs replay to the same
# state.
#
# Ports the test of crates/js-types/src/sched/state.rs. The Rust `Input`
# associated type is the trait's `comptime Input`.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_types.sched import (
    Answer,
    ControlRecord,
    Effect,
    FarmTime,
    FencePolicy,
    LeaseId,
    LeaseKind,
    Outcome,
    OperationId,
    Refusal,
    RefusalRecord,
    Resources,
    StartLease,
    StateMachine,
    WaiterId,
    Waiting,
    WorkKey,
    WorkerId,
    Failure,
    FarmRun,
    MemoryRun,
)


struct Latest(Copyable, Movable, StateMachine):
    """A minimal machine: tracks the latest farm time it has seen."""

    comptime Input = FarmTime

    var time: FarmTime

    def __init__(out self):
        self.time = FarmTime.default()

    def apply(mut self, input: FarmTime) -> List[Effect]:
        if input > self.time:
            self.time = input
        return List[Effect]()


def _run() -> Tuple[Latest, Int]:
    """Drives a fresh machine with the inputs; returns it and the effect count."""
    var inputs: List[UInt64] = [5, 3, 9, 7]
    var m = Latest()
    var count = 0
    for ms in inputs:
        count += len(m.apply(FarmTime.from_millis(ms)))
    return (m^, count)


def test_same_inputs_replay_to_same_state() raises:
    var first = _run()
    assert_equal(first[0].time.as_millis(), UInt64(9))
    assert_equal(first[1], 0)
    var second = _run()
    assert_true(second[0].time == first[0].time)
    assert_equal(second[1], first[1])


def test_a_machine_that_has_seen_a_later_time_keeps_it() raises:
    var m = Latest()
    _ = m.apply(FarmTime.from_millis(10))
    _ = m.apply(FarmTime.from_millis(2))
    assert_equal(m.time.as_millis(), UInt64(10))


def _record() -> ControlRecord:
    return ControlRecord.Refusal(
        RefusalRecord(operation=OperationId(UInt64(3)), reason="r")
    )


def _start() -> StartLease:
    return StartLease(
        worker=WorkerId.new("w"),
        lease=LeaseId.new(UInt64(1), UInt64(2)),
        operation=OperationId(UInt64(3)),
        key=WorkKey.new("main", "abc/3"),
        kind=LeaseKind.Action,
        resources=Resources.new(UInt64(1000), UInt64(1073741824)),
        fence=FencePolicy.RunOn,
        device=Optional[String](),
    )


def _answer() -> Answer:
    return Answer(
        operation=OperationId(UInt64(3)),
        lease=LeaseId.new(UInt64(1), UInt64(2)),
        waiters=List[WaiterId](),
        outcome=Outcome.Failed(Failure.Timeout()),
        memory_runs=List[MemoryRun](),
        farm_runs=List[FarmRun](),
    )


def _waiting(reason: String) -> Waiting:
    return Waiting(
        operation=OperationId(UInt64(1)), reason=Optional[String](reason.copy())
    )


def _refusal(reason: String) -> Refusal:
    return Refusal(
        operation=OperationId(UInt64(1)),
        waiters=List[WaiterId](),
        reason=reason.copy(),
    )


def test_each_effect_is_its_own_variant() raises:
    var commit = Effect.Commit(_record())
    var start = Effect.Start(_start())
    var answer = Effect.Answer(_answer())
    var waiting = Effect.Waiting(_waiting("no gpu"))
    var refuse = Effect.Refuse(_refusal("no node"))
    assert_true(commit.is_commit())
    assert_true(start.is_start())
    assert_true(answer.is_answer())
    assert_true(waiting.is_waiting())
    assert_true(refuse.is_refuse())
    assert_false(commit.is_start())
    assert_false(start.is_answer())
    assert_false(answer.is_waiting())
    assert_false(waiting.is_refuse())
    assert_false(refuse.is_commit())
    assert_true(commit.record.value() == _record())
    assert_true(start.start.value() == _start())
    assert_true(answer.answer.value() == _answer())


def test_effects_equal_only_when_tag_and_payload_agree() raises:
    assert_true(Effect.Commit(_record()) == Effect.Commit(_record()))
    assert_true(Effect.Start(_start()) == Effect.Start(_start()))
    assert_true(Effect.Answer(_answer()) == Effect.Answer(_answer()))
    assert_true(
        Effect.Waiting(_waiting("a")) == Effect.Waiting(_waiting("a"))
    )
    assert_true(Effect.Waiting(_waiting("a")) != Effect.Waiting(_waiting("b")))
    assert_true(Effect.Refuse(_refusal("a")) == Effect.Refuse(_refusal("a")))
    assert_true(Effect.Refuse(_refusal("a")) != Effect.Refuse(_refusal("b")))
    assert_true(
        Effect.Commit(_record())
        != Effect.Commit(
            ControlRecord.Refusal(
                RefusalRecord(operation=OperationId(UInt64(4)), reason="r")
            )
        )
    )
    assert_true(Effect.Commit(_record()) != Effect.Start(_start()))
    assert_true(Effect.Waiting(_waiting("a")) != Effect.Refuse(_refusal("a")))


def test_each_effect_writes_its_variant_name() raises:
    assert_equal(String(Effect.Commit(_record())), "Commit")
    assert_equal(String(Effect.Start(_start())), "Start")
    assert_equal(String(Effect.Answer(_answer())), "Answer")
    assert_equal(String(Effect.Waiting(_waiting("a"))), "Waiting")
    assert_equal(String(Effect.Refuse(_refusal("a"))), "Refuse")


def main() raises:
    test_same_inputs_replay_to_same_state()
    test_a_machine_that_has_seen_a_later_time_keeps_it()
    test_each_effect_is_its_own_variant()
    test_effects_equal_only_when_tag_and_payload_agree()
    test_each_effect_writes_its_variant_name()
    print("test_sched_state: PASS")
