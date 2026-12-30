# =============================================================================
# running.mojo: what the running agent program says of itself: which version
# it is, since when it runs, and the line it prints when it starts.
#
# The port of crates/js-agent/src/running.rs: `Running` (read once at the
# program's start; it is what the `GET /version` route of js_agent_core.health
# answers), `Previous` and `start_line`. The start is the clock's Unix time in
# whole seconds.
#
# Not ported: `announce`, `left_version` and `fits`, which read and remove the
# handover, version and drain-bound files of the lifecycle's handover, which no
# Mojo package has yet.
# =============================================================================

from clock import now_unix_ms


trait UnixClock(Movable):
    """A clock that tells the Unix time."""

    def unix_ms(self) -> Optional[UInt64]:
        """Milliseconds since the Unix epoch; none when the clock gives no
        Unix time."""
        ...


struct SystemUnixClock(UnixClock, Copyable, Movable):
    """The machine's clock."""

    def __init__(out self):
        """The machine's clock."""
        pass

    def unix_ms(self) -> Optional[UInt64]:
        """The machine's Unix time in milliseconds."""
        var ms = now_unix_ms()
        var unix = Optional[UInt64]()
        if ms >= 0:
            unix = UInt64(ms)
        return unix^


@fieldwise_init
struct Running(Copyable, Movable, Equatable):
    """Which version of the agent program runs, and since when."""

    var version: String
    """The version of the program."""
    var started_secs: Optional[UInt64]
    """When the program started, in whole seconds since the Unix epoch; none
    when its clock gave no Unix time."""

    @staticmethod
    def at_start[C: UnixClock](version: String, clock: C) -> Running:
        """The program `version` as it starts now, by `clock`'s Unix time."""
        var ms = clock.unix_ms()
        var secs = Optional[UInt64]()
        if ms:
            secs = ms.value() // 1000
        return Running(version.copy(), secs^)

    def body(self) -> String:
        """The text `GET /version` answers: `version <version>` and `started
        <seconds>` (`unknown` when the start is not known), each line ended by
        a newline."""
        var started = String("unknown")
        if self.started_secs:
            started = String(self.started_secs.value())
        return "version " + self.version + "\nstarted " + started + "\n"

    def __eq__(self, other: Self) -> Bool:
        var same = Bool(self.started_secs) == Bool(other.started_secs)
        if same and Bool(self.started_secs):
            same = self.started_secs.value() == other.started_secs.value()
        return self.version == other.version and same

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct Previous(Copyable, Movable):
    """How the process that starts came to be."""

    var _handed: Bool
    var _version: Optional[String]

    def __init__(out self, handed: Bool, var version: Optional[String]):
        self._handed = handed
        self._version = version^

    @staticmethod
    def fresh() -> Previous:
        """No process handed its runs over."""
        return Previous(False, None)

    @staticmethod
    def handed_over(version: Optional[String]) -> Previous:
        """The process before it handed its runs over, naming `version` or
        none."""
        return Previous(True, version.copy())


def start_line(version: String, pid: Int, previous: Previous) -> String:
    """The line a start prints: `js-agent: starting <version> pid <pid>
    (fresh)`, or `(handed over from <previous version>)`, or `(handed over
    from an agent that named no version)`."""
    var how = String("fresh")
    if previous._handed:
        how = "handed over from an agent that named no version"
        if previous._version:
            how = "handed over from " + previous._version.value()
    return "js-agent: starting " + version + " pid " + String(pid) + " (" + how + ")"
