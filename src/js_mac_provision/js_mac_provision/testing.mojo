# =============================================================================
# testing.mojo: the fakes the tests of this package run against: a `pfctl` that answers like a healthy one and
# records what it was asked, and a source of file facts that answers what it was given.
#
# The port of `crates/js-mac-provision/src/testing.rs` (`Fake`), which Rust compiles for its own tests only. The
# Mojo tests are separate programs that import the package, so the fake is part of it, as `js_state`'s `Fake` is.
# Nothing in the package's own code uses it.
# =============================================================================

from std.pathlib import Path

from ._text import join
from .agent_flags import FactsSource, FileFacts
from .io_error import IoError
from .pfctl import Output, Pfctl
from .provision import RULES_FILE


struct FakePfctl(Copyable, Movable, Pfctl):
    """A `pfctl` that answers like a healthy one and records what it was asked: `calls` (each call's arguments
    joined by spaces) and `programs` (the program each call named)."""

    # The arguments of each call, joined by spaces, in order.
    var calls: List[String]
    # The program each call named, in order.
    var programs: List[String]
    # The token the next `-E` prints.
    var token: String
    # What the main ruleset prints.
    var main: String
    # What the anchor prints; empty echoes the rules file it was loaded from.
    var loaded: Optional[String]
    # What `-a <anchor> -s rules -vv` prints.
    var counters: String
    # Fails the call with this index (-1: none), by not starting (`fail_not_started`) or by exit code 1.
    var fail_at: Int
    var fail_not_started: Bool
    # The failing call (when it starts) is ended by a signal: no exit code, and `pfctl: killed` on standard error.
    var fail_signal: Bool
    # Fails every `-X`: it ends by a signal and prints `no such token`.
    var fail_release: Bool
    # `-E` prints no token line.
    var no_token: Bool
    # Whether pf is on; `-E` turns it on unless `stay_off`.
    var enabled: Bool
    # `-E` does not turn pf on.
    var stay_off: Bool
    # The state directory, where the rules file the anchor was loaded from is.
    var dir: String

    def __init__(out self, dir: String):
        self.calls = List[String]()
        self.programs = List[String]()
        self.token = "123456"
        self.main = 'scrub-anchor "com.apple/*" all fragment\nanchor "com.apple/*" all\n'
        self.loaded = Optional[String]()
        self.counters = String()
        self.fail_at = -1
        self.fail_not_started = False
        self.fail_signal = False
        self.fail_release = False
        self.no_token = False
        self.enabled = False
        self.stay_off = False
        self.dir = dir

    def _turn_on(mut self):
        if not self.stay_off:
            self.enabled = True

    def run(mut self, program: String, args: List[String]) raises IoError -> Output:
        """Answers like a healthy `pfctl`, unless a `fail_*` field says otherwise."""
        var index = len(self.calls)
        self.calls.append(join(args, " "))
        self.programs.append(program)
        if self.fail_at == index:
            if self.fail_not_started:
                raise IoError(IoError.NOT_FOUND, String("no pfctl"))
            if self.fail_signal:
                return Output(Optional[Int](), String(), String("pfctl: killed\n"))
            return Output(Optional[Int](1), String(), String("pfctl: nope\n"))
        var n = len(args)
        if n == 1 and args[0] == "-E":
            self._turn_on()
            if self.no_token:
                return _ok("", "pf enabled\n")
            return _ok("", "pf enabled\nToken : " + self.token + "\n")
        if n == 2 and args[0] == "-X" and self.fail_release:
            return Output(Optional[Int](), String(), String("no such token"))
        if n == 2 and args[0] == "-s" and args[1] == "info":
            if self.enabled:
                return _ok("Status: Enabled for 0 days 00:01:02\n", "")
            return _ok("Status: Disabled\n", "")
        if n == 1 and args[0] == "-sr":
            return _ok(self.main, "")
        if n == 5 and args[0] == "-a" and args[2] == "-s" and args[3] == "rules" and args[4] == "-vv":
            return _ok(self.counters, "")
        if n == 3 and args[0] == "-a" and args[2] == "-sr":
            if self.loaded:
                return _ok(self.loaded.value(), "")
            return _ok(_read_or_empty(self.dir + "/" + String(RULES_FILE)), "")
        return _ok("", "")


def _ok(stdout: String, stderr: String) -> Output:
    return Output(Optional[Int](0), stdout, stderr)


def _read_or_empty(path: String) -> String:
    """The text of the file at `path`, empty when it cannot be read."""
    try:
        return Path(path).read_text()
    except:
        return String()


struct FixedFacts(Copyable, Movable, FactsSource):
    """A source of file facts that answers what it was given: `FileFacts`, or the `IoError` it holds."""

    var value: FileFacts
    var error: Optional[IoError]

    def __init__(out self, var value: FileFacts):
        """Answers `value` for every path."""
        self.value = value^
        self.error = Optional[IoError]()

    def __init__(out self, var error: IoError):
        """Raises `error` for every path."""
        self.value = FileFacts(False, 0, 0, List[UInt8]())
        self.error = Optional[IoError](error^)

    def facts(self, path: String) raises IoError -> FileFacts:
        """The facts it holds, or its error."""
        if self.error:
            raise self.error.value().copy()
        return self.value.copy()
