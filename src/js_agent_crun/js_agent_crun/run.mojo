# =============================================================================
# run.mojo: a container the runtime holds, and how its end is told.
#
# The port of `State`, `Run` (`crates/js-agent/src/crun/mod.rs`), and of
# `concluded`, `end_of` and `exit_of` (`crun/spec.rs`) with `Oci::ended_as`
# (`crates/js-contain/src/oci/lease.rs`).
#
# Differences from the Rust:
# - A run has no net, logs, file system, marks, lookup, peak or series: those
#   are the steps that bring them. The end keeps the exit and whether the node's
#   own memory ran short, and not the log tail (the runtime gives none yet).
# - When the lease's `memory.events` cannot be read the end is reported as
#   `crun` gave it, as the Rust does, and the warning the Rust logs is not
#   written: this package has no log sink yet.
# =============================================================================

from js_agent_core.runtime import Exit
from js_contain import ContainerSpec, CrunDriver, LeaseCgroup, crun_words, init_words, report_path
from js_supervise import RunEnd, Supervised
from js_types import TextMap

from .lease_dirs import LeaseDirs
from .ledger_types import Entry

comptime NOT_RUN: Int32 = 126
"""The exit status of a container that did not run: the shell's."""
comptime KILLED: Int32 = 137
"""The exit status of a container the kernel's OOM killer ended at the
lease's own limit: a kill by `SIGKILL`."""


struct StateKind(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """How far a held container has come."""

    var _v: Int

    comptime CREATED = StateKind(0)
    """Made, never started."""
    comptime RUNNING = StateKind(1)
    """Started; its supervisor's record is not read yet."""
    comptime ENDED = StateKind(2)
    """Its end is read and kept."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct State(Copyable, Movable):
    """The state of a held container: which it is, and what goes with it."""

    var kind: StateKind
    """Which state."""
    var supervised: Optional[Supervised]
    """The handle on the run (`RUNNING`)."""
    var since_ms: UInt64
    """When it started, in wall-clock milliseconds (`RUNNING`)."""
    var exit: Exit
    """How it ended (`ENDED`)."""
    var host_memory: Bool
    """Whether the node's own memory ran short and the kernel killed it
    (`ENDED`)."""

    def __init__(out self):
        """A container made and never started."""
        self.kind = StateKind.CREATED
        self.supervised = None
        self.since_ms = 0
        self.exit = Exit(0, False)
        self.host_memory = False

    @staticmethod
    def running(var supervised: Supervised, since_ms: UInt64) -> Self:
        """A container started at `since_ms` under `supervised`."""
        var made = Self()
        made.kind = StateKind.RUNNING
        made.supervised = Optional[Supervised](supervised^)
        made.since_ms = since_ms
        return made^

    @staticmethod
    def ended(exit: Exit, host_memory: Bool) -> Self:
        """A container whose end is `exit`."""
        var made = Self()
        made.kind = StateKind.ENDED
        made.exit = exit
        made.host_memory = host_memory
        return made^


struct Run(Copyable, Movable):
    """A container the runtime made or took over."""

    var spec: ContainerSpec
    """What the container is."""
    var labels: TextMap
    """Its labels: the start's, the agent's own, the time it was made and its
    network level."""
    var lease: LeaseDirs
    """Its directories."""
    var cgroup: LeaseCgroup
    """Its cgroup."""
    var backstop: Optional[UInt64]
    """How many times the OOM killer had run for the `actions/` cgroup's own
    limit when it started."""
    var state: State
    """How far it has come."""
    var entry: Entry
    """Its sidecar as last written."""

    def __init__(
        out self,
        var spec: ContainerSpec,
        var labels: TextMap,
        var lease: LeaseDirs,
        var cgroup: LeaseCgroup,
        var entry: Entry,
    ):
        self.spec = spec^
        self.labels = labels^
        self.lease = lease^
        self.cgroup = cgroup^
        self.backstop = None
        self.state = State()
        self.entry = entry^


def ended_code(lease_dir: String, end: RunEnd) -> Int32:
    """The exit status of a run that ended as `end`: the container's, unless
    `crun` itself failed (its log has an error record, or the init reported
    why the program did not start), which is `NOT_RUN`; a supervisor that
    could not tell how it ended is `NOT_RUN` too."""
    if not end.is_exited():
        return NOT_RUN
    if end.code == 0:
        return 0
    var log = _read_or_empty(CrunDriver.log_path(lease_dir))
    var report = _read_or_empty(report_path(lease_dir))
    if crun_words(log).byte_length() > 0 or init_words(report).byte_length() > 0:
        return NOT_RUN
    return end.code


def _read_or_empty(path: String) -> String:
    """The text of the file `path`; empty when it is missing or unreadable."""
    try:
        with open(path, "r") as f:
            return f.read()
    except:
        return String()


def exit_of(code: Int32, own_limit: Bool) -> Exit:
    """The exit of a run that ended with `code`: flagged as killed by the
    OOM killer, with the status of a kill, only when the lease's own limit ran
    it."""
    if own_limit:
        return Exit(KILLED, True)
    return Exit(code, False)


def concluded(
    lease_dir: String, cgroup: LeaseCgroup, backstop: Optional[UInt64], end: RunEnd
) -> State:
    """The state of a run that ended as `end`: its exit, and whether the
    node's memory ran short. The kernel's counters of the lease's cgroup say
    whether the OOM killer ended it at the lease's own limit (`OwnLimit`) or
    with the node's memory short (`BusyNode`); one that cannot be read says
    neither."""
    var code = ended_code(lease_dir, end)
    var own = False
    var busy = False
    try:
        var outcome = cgroup.oom_outcome(None, backstop)
        if outcome:
            own = outcome.value().is_own_limit()
            busy = outcome.value().is_busy_node()
    except:
        pass  # Unreadable counters: the end is as crun gave it, never an OOM kill.
    return State.ended(exit_of(code, own), busy)
