# =============================================================================
# state.mojo: the shape every pure core shares: inputs in, effects out.
#
# The port of `js_types::sched::state` (crates/js-types/src/sched/state.rs).
#
# `StateMachine` is a trait whose `Input` is a `comptime` member. `Effect`
# keeps each variant's payload in its own public field (`record`, `start`,
# `answer`, `waiting`, `refusal`), an `Optional` that is set only in the
# variant of that name and is empty in the others. `Effect.write_to` writes
# the variant name only, as the payload types have no text form of their own.
# =============================================================================

from .work import Answer, ControlRecord, Refusal, StartLease, Waiting

comptime _COMMIT: UInt8 = 0
comptime _START: UInt8 = 1
comptime _ANSWER: UInt8 = 2
comptime _WAITING: UInt8 = 3
comptime _REFUSE: UInt8 = 4


struct Effect(Copyable, Movable, Equatable, Writable):
    """Something a `StateMachine` asks its caller to do.

    Variants arrive with the cores that emit them; today that is the scheduler
    (the scheduler core). Effects are carried out in list order.

    Exhaustive on purpose: a caller matches every variant, so a new effect is
    a compile error in each place that carries effects out, not an arm that
    logs and drops it."""

    var _tag: UInt8
    # The record of `Commit`; empty in the other variants.
    var record: Optional[ControlRecord]
    # The `Start` of `Start`; empty in the other variants.
    var start: Optional[StartLease]
    # The answer of `Answer`; empty in the other variants.
    var answer: Optional[Answer]
    # The waiting operation of `Waiting`; empty in the other variants.
    var waiting: Optional[Waiting]
    # The refusal of `Refuse`; empty in the other variants.
    var refusal: Optional[Refusal]

    def __init__(out self, tag: UInt8):
        self._tag = tag
        self.record = Optional[ControlRecord]()
        self.start = Optional[StartLease]()
        self.answer = Optional[Answer]()
        self.waiting = Optional[Waiting]()
        self.refusal = Optional[Refusal]()

    @staticmethod
    def Commit(var record: ControlRecord) -> Self:
        """Append the record to the control log, and feed it back to the
        machine once it is committed. Nothing that depends on the record
        happens before then."""
        var effect = Self(_COMMIT)
        effect.record = Optional[ControlRecord](record^)
        return effect^

    @staticmethod
    def Start(var start: StartLease) -> Self:
        """Send a `Start` for a committed lease to its worker."""
        var effect = Self(_START)
        effect.start = Optional[StartLease](start^)
        return effect^

    @staticmethod
    def Answer(var answer: Answer) -> Self:
        """Answer every waiter of a finished operation."""
        var effect = Self(_ANSWER)
        effect.answer = Optional[Answer](answer^)
        return effect^

    @staticmethod
    def Waiting(var waiting: Waiting) -> Self:
        """Tell an operation's waiters why it waits (or that it no longer
        waits for a worker that can run it)."""
        var effect = Self(_WAITING)
        effect.waiting = Optional[Waiting](waiting^)
        return effect^

    @staticmethod
    def Refuse(var refusal: Refusal) -> Self:
        """Answer every waiter of an operation the scheduler refused to run."""
        var effect = Self(_REFUSE)
        effect.refusal = Optional[Refusal](refusal^)
        return effect^

    def is_commit(self) -> Bool:
        """Whether this is `Commit`."""
        return self._tag == _COMMIT

    def is_start(self) -> Bool:
        """Whether this is `Start`."""
        return self._tag == _START

    def is_answer(self) -> Bool:
        """Whether this is `Answer`."""
        return self._tag == _ANSWER

    def is_waiting(self) -> Bool:
        """Whether this is `Waiting`."""
        return self._tag == _WAITING

    def is_refuse(self) -> Bool:
        """Whether this is `Refuse`."""
        return self._tag == _REFUSE

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _COMMIT:
            return self.record.value() == other.record.value()
        elif self._tag == _START:
            return self.start.value() == other.start.value()
        elif self._tag == _ANSWER:
            return self.answer.value() == other.answer.value()
        elif self._tag == _WAITING:
            return self.waiting.value() == other.waiting.value()
        return self.refusal.value() == other.refusal.value()

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name: `Commit`, `Start`, `Answer`, `Waiting` or
        `Refuse`."""
        if self._tag == _COMMIT:
            writer.write("Commit")
        elif self._tag == _START:
            writer.write("Start")
        elif self._tag == _ANSWER:
            writer.write("Answer")
        elif self._tag == _WAITING:
            writer.write("Waiting")
        else:
            writer.write("Refuse")


trait StateMachine:
    """A deterministic state machine.

    `apply` changes the state and returns the effects the change calls for. It
    does no I/O and reads no clock or random source: time arrives inside
    `Input` as a `FarmTime`. Applying the same inputs in the same order to
    equal states yields equal states and equal effects, which is what lets
    every replica apply committed log entries and lets a simulation seed
    replay exactly. Effects are carried out by the caller, never by the
    machine."""

    # One input: a committed command, a report, a tick carrying the farm time.
    comptime Input: Movable

    def apply(mut self, input: Self.Input) -> List[Effect]:
        """Applies `input` and returns the effects it calls for, in the order
        they should be carried out."""
        ...
