# =============================================================================
# sink.mojo: the alert, the sink trait and the recording sink.
#
# The port of crates/js-alert/src/sink.rs. What differs from the Rust crate:
#   - `AlertSink.send` takes `mut self` and raises `SinkError`; the Rust trait
#     is `&self` with `Send + Sync`. A sink that is shared between threads is a
#     handle (`FakeSink` is one: its copies share what it keeps).
#   - `SinkError` is a struct holding its message; `String(error)` is the Rust
#     `to_string()`.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex


struct Alert(Copyable, Equatable, Movable, Writable):
    """One thing an operator should read: `key` says which condition holds
    (the same key is the same alert), `text` says it in words."""

    var key: String
    """Which condition: the dedupe is by this."""
    var text: String
    """The words an operator reads."""

    def __init__(out self, key: String, text: String):
        """An alert of `key` that says `text`."""
        self.key = key.copy()
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        """Whether both the key and the text are equal."""
        return self.key == other.key and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        """Whether the key or the text differs."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Alert { key: .., text: .. }`."""
        writer.write("Alert { key: ", self.key, ", text: ", self.text, " }")


struct SinkError(Copyable, Equatable, Movable, Writable):
    """Why a sink did not take an alert. It writes its message and nothing
    else."""

    var message: String
    """The words of the refusal."""

    def __init__(out self, message: String):
        """An error that reads as `message`."""
        self.message = message.copy()

    def __eq__(self, other: Self) -> Bool:
        """Whether the messages are equal."""
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        """Whether the messages differ."""
        return self.message != other.message

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


trait AlertSink:
    """Where an alert goes. `send` returns once the alert is delivered, and
    raises `SinkError` when it was not: a failing sink is a refusal, and the
    alert is sent again after a wait."""

    def send(mut self, alert: Alert) raises SinkError:
        """Delivers `alert`, or raises why it was not."""
        ...


struct _FakeState(Movable):
    """What a `FakeSink` and its copies share, under a lock."""

    var mutex: SpinMutex
    var sent: List[Alert]
    var refuse: Int

    def __init__(out self):
        self.mutex = SpinMutex()
        self.sent = List[Alert]()
        self.refuse = 0


struct FakeSink(AlertSink, Copyable, Movable):
    """A sink that keeps what it is given, in order, and refuses on demand.
    It is a handle: a copy shares the alerts kept and the refusals still to
    give, so a test keeps one copy and hands another to the code under test."""

    var _state: ArcPointer[_FakeState]

    def __init__(out self):
        """A sink that has kept nothing and refuses nothing."""
        self._state = ArcPointer[_FakeState](_FakeState())

    def __init__(out self, *, copy: Self):
        """A handle on the same alerts and refusals."""
        self._state = copy._state

    def refuse_next(mut self, count: Int):
        """Makes the next `count` sends fail. The count is set, not added to:
        a second call replaces what was left of the first."""
        ref state = self._state[]
        state.mutex.lock()
        state.refuse = count
        state.mutex.unlock()

    def sent(self) -> List[Alert]:
        """The alerts delivered so far, in order."""
        ref state = self._state[]
        state.mutex.lock()
        var out = state.sent.copy()
        state.mutex.unlock()
        return out^

    def keys(self) -> List[String]:
        """The keys of the alerts delivered so far, in order."""
        var out = List[String]()
        for alert in self.sent():
            out.append(alert.key)
        return out^

    def send(mut self, alert: Alert) raises SinkError:
        """Keeps `alert`, or, while refusals are left, raises
        `the fake sink was told to refuse` and keeps nothing."""
        ref state = self._state[]
        state.mutex.lock()
        if state.refuse > 0:
            state.refuse -= 1
            state.mutex.unlock()
            raise SinkError("the fake sink was told to refuse")
        state.sent.append(alert.copy())
        state.mutex.unlock()
