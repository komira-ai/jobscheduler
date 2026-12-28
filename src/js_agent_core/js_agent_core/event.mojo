# =============================================================================
# event.mojo: what the lifecycle reports of what it did, one event per thing.
#
# The port of crates/js-agent/src/lifecycle/event.rs and finding.rs's
# `Finding`. The worker turns each event into a log line (`describe`); the
# agent-suite harness reads the refusals, the cleanup steps and the findings
# from them.
#
# Differences from Rust: one struct with a kind byte stands for the Rust enum,
# each variant's fields being the ones its constructor sets. `Started` carries
# no start timeline and `ResultReady` no booking (the timelines and the sizing
# telemetry come with the session, step J15); `Cleaned` carries no timeline
# either. `UnknownToServer` is not here: this step does not read a reply's
# `unknown_jobs`.
# =============================================================================

from js_wire import JobUsage, StopReason, Taint


struct EventKind(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Which thing an `Event` reports."""

    var _v: UInt8

    comptime Adopted = EventKind(_v=0)
    """A container of an earlier process was taken over."""
    comptime Started = EventKind(_v=1)
    """A run's container was created and started."""
    comptime Refused = EventKind(_v=2)
    """A start was refused when it was admitted; its result says why."""
    comptime Skipped = EventKind(_v=3)
    """A start was not taken: its fence is retired, or the listing is full."""
    comptime Invalid = EventKind(_v=4)
    """A command of a reply failed the wire's check and was dropped."""
    comptime ResultReady = EventKind(_v=5)
    """A run ended and its result is held to send."""
    comptime ContainerRemoved = EventKind(_v=6)
    """A run's container is gone."""
    comptime ScratchRemoved = EventKind(_v=7)
    """A run's scratch directory is gone."""
    comptime ChecksPassed = EventKind(_v=8)
    """The post-job checks after a run passed."""
    comptime Tainted = EventKind(_v=9)
    """The host became tainted."""
    comptime StopReasoned = EventKind(_v=10)
    """The server said why it stopped a job."""
    comptime SlotFreed = EventKind(_v=11)
    """A run's slot is free for another run."""
    comptime Cleaned = EventKind(_v=12)
    """A run's cleanup finished."""
    comptime Finding = EventKind(_v=13)
    """Something for a person to look at."""

    def __init__(out self, *, _v: UInt8):
        """The kind of the given byte."""
        self._v = _v

    def name(self) -> StaticString:
        """The variant's Rust name, as the log lines spell it."""
        if self._v == 0:
            return "Adopted"
        elif self._v == 1:
            return "Started"
        elif self._v == 2:
            return "Refused"
        elif self._v == 3:
            return "Skipped"
        elif self._v == 4:
            return "Invalid"
        elif self._v == 5:
            return "ResultReady"
        elif self._v == 6:
            return "ContainerRemoved"
        elif self._v == 7:
            return "ScratchRemoved"
        elif self._v == 8:
            return "ChecksPassed"
        elif self._v == 9:
            return "Tainted"
        elif self._v == 10:
            return "StopReasoned"
        elif self._v == 11:
            return "SlotFreed"
        elif self._v == 12:
            return "Cleaned"
        return "Finding"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name."""
        writer.write(self.name())


comptime SKIP_FENCE_RETIRED: StaticString = "fence-retired"
"""Why a start was skipped: the job with its allocation is retired."""
comptime SKIP_FULL: StaticString = "full"
"""Why a start was skipped: a heartbeat could not list one more job."""


struct Event(Copyable, Movable, Writable):
    """One thing the lifecycle did. `kind` says which; the fields its
    constructor sets are the variant's, the others are empty."""

    var kind: EventKind
    # The run the event is about; empty for a run-less `Finding`, `Invalid`
    # and `Tainted`.
    var run_id: String
    # `Refused`: the refusal code; `Invalid`: the wire code; `Finding`: the
    # finding code; `Skipped`: `SKIP_FENCE_RETIRED` or `SKIP_FULL`.
    var code: String
    # `Refused`: why; `Finding`: the message; `Tainted`: the detail, if any.
    var why: String
    # `Invalid`: where the command sits in the reply.
    var index: Int
    # `ResultReady`: what the job used, when the runtime could read it.
    var usage: Optional[JobUsage]
    # `Tainted`: the taint.
    var taint: Optional[Taint]
    # `StopReasoned`: the server's reason.
    var reason: Optional[StopReason]

    def __init__(out self, kind: EventKind, var run_id: String):
        """An event of `kind` about `run_id`, every other field empty."""
        self.kind = kind
        self.run_id = run_id^
        self.code = String()
        self.why = String()
        self.index = 0
        self.usage = None
        self.taint = None
        self.reason = None

    @staticmethod
    def adopted(var run_id: String) -> Self:
        """A container of an earlier process was taken over."""
        return Self(EventKind.Adopted, run_id^)

    @staticmethod
    def started(var run_id: String) -> Self:
        """A run's container was created and started."""
        return Self(EventKind.Started, run_id^)

    @staticmethod
    def refused(var run_id: String, var code: String, var why: String) -> Self:
        """A start was refused with `code`, for the reason `why`."""
        var event = Self(EventKind.Refused, run_id^)
        event.code = code^
        event.why = why^
        return event^

    @staticmethod
    def skipped(var run_id: String, why: StaticString) -> Self:
        """A start was not taken, for `why` (`SKIP_FENCE_RETIRED` or
        `SKIP_FULL`)."""
        var event = Self(EventKind.Skipped, run_id^)
        event.code = String(why)
        return event^

    @staticmethod
    def invalid(index: Int, var code: String) -> Self:
        """The command at `index` failed the wire's check with `code`."""
        var event = Self(EventKind.Invalid, String())
        event.index = index
        event.code = code^
        return event^

    @staticmethod
    def result_ready(var run_id: String, usage: Optional[JobUsage]) -> Self:
        """A run ended; its result carries `usage` when it is known."""
        var event = Self(EventKind.ResultReady, run_id^)
        event.usage = usage
        return event^

    @staticmethod
    def container_removed(var run_id: String) -> Self:
        """A run's container is gone."""
        return Self(EventKind.ContainerRemoved, run_id^)

    @staticmethod
    def scratch_removed(var run_id: String) -> Self:
        """A run's scratch directory is gone."""
        return Self(EventKind.ScratchRemoved, run_id^)

    @staticmethod
    def checks_passed(var run_id: String) -> Self:
        """The post-job checks after a run passed."""
        return Self(EventKind.ChecksPassed, run_id^)

    @staticmethod
    def slot_freed(var run_id: String) -> Self:
        """A run's slot is free."""
        return Self(EventKind.SlotFreed, run_id^)

    @staticmethod
    def cleaned(var run_id: String) -> Self:
        """A run's cleanup finished."""
        return Self(EventKind.Cleaned, run_id^)

    @staticmethod
    def tainted(var taint: Taint, detail: Optional[String]) -> Self:
        """The host became tainted with `taint`; `detail` says more."""
        var event = Self(EventKind.Tainted, String())
        event.taint = taint^
        if detail:
            event.why = detail.value().copy()
        return event^

    @staticmethod
    def stop_reasoned(var run_id: String, reason: StopReason) -> Self:
        """The server stopped `run_id` for `reason`."""
        var event = Self(EventKind.StopReasoned, run_id^)
        event.reason = reason
        return event^

    @staticmethod
    def finding(var run_id: String, var code: String, var message: String) -> Self:
        """A finding `code` with `message`, about `run_id` (empty for one
        about the host)."""
        var event = Self(EventKind.Finding, run_id^)
        event.code = code^
        event.why = message^
        return event^

    def describe(self) -> String:
        """The event as one log line: `job: <Kind> <fields>`, or the taint
        line `tainted: <reason> (check <c>, run <r>): <detail>`."""
        if self.kind == EventKind.Tainted:
            var line = String("tainted: ")
            if self.taint:
                var taint = self.taint.value().copy()
                line += taint.reason
                if Bool(taint.check) or Bool(taint.run_id):
                    line += " (check "
                    line += taint.check.value() if taint.check else String("-")
                    line += ", run "
                    line += taint.run_id.value() if taint.run_id else String("-")
                    line += ")"
            if self.why.byte_length() > 0:
                line += ": " + _one_line(self.why)
            return line^
        var line = String("job: ") + String(self.kind.name())
        if self.kind == EventKind.Invalid:
            line += " index=" + String(self.index) + " code=" + self.code
            return line^
        if self.run_id.byte_length() > 0:
            line += " run=" + self.run_id
        if self.code.byte_length() > 0:
            line += " code=" + self.code
        if self.why.byte_length() > 0:
            line += ": " + _one_line(self.why)
        return line^

    def write_to(self, mut writer: Some[Writer]):
        """Writes `describe`."""
        writer.write(self.describe())


def _one_line(text: String) -> String:
    """`text` with every control character written as a space."""
    var out = List[UInt8](capacity=text.byte_length())
    for b in text.as_bytes():
        if b < 0x20 or b == 0x7F:
            out.append(0x20)
        else:
            out.append(b)
    return String(unsafe_from_utf8=Span(out))


def run_ids_of(events: List[Event], kind: EventKind) -> List[String]:
    """The run ids of the events of `kind`, in order."""
    var ids = List[String]()
    for event in events:
        if event.kind == kind:
            ids.append(event.run_id.copy())
    return ids^
