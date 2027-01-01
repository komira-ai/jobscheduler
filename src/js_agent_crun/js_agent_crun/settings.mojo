# =============================================================================
# settings.mojo: what the crun runtime is given to open: where the store, the
# leases and the cgroups are, who the job user is, and how long it waits for a
# container to end.
#
# The port of the part of `CrunSettings` (`crates/js-agent/src/crun/settings.rs`)
# this step needs, and of its error texts (`CrunError`).
#
# Differences from the Rust:
# - Left out, for the steps that bring them: the image pull threads, the run
#   files, egress, GPUs, the image budget, the CPU ceiling and the series
#   samplers, host jobs, host ports and the job file system. Each is taken as
#   the Rust takes it when it is not configured.
# - The hooks (`chown`, the clocks, the waits) are not fields here: the
#   runtime is generic over them (`CrunRuntime`), so a test gives fakes. What
#   stays is the length of the waits.
# - The hard limits of the daemon's own `RLIMIT_NPROC` and `RLIMIT_NOFILE`
#   (which the Rust reads with `getrlimit` when it opens, and komira has no
#   call for) are given by the caller (`None`: no limit).
# =============================================================================

from js_contain import CrunDriver, DaemonIds, DEFAULT_DEST

from .layout import Layout

comptime KILL_WAIT_MS: Int = 60_000
"""How long a stop waits for a container to end after its cgroup is killed, and
a removal waits for one that is killed: `KILL_WAIT` of the Rust."""


struct CrunOpenError(Copyable, Movable, Writable):
    """Why the runtime did not open."""

    var message: String
    """The text."""

    def __init__(out self, var message: String):
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct CrunSettings(Copyable, Movable):
    """Where and as whom the crun runtime works."""

    var scratch: String
    """The store directory: the ledger, the image store and the leases are in
    it (or beside it, with `leases_in`)."""
    var host_id: String
    """The id the agent registered under; the names of its leases and its
    label carry it."""
    var mount: String
    """The cgroup file system's mount."""
    var root: String
    """The agent's own cgroup, relative to the mount (`/system.slice/...`)."""
    var actions: String
    """The cgroup the leases are made in, relative to the mount; its last part
    must be `actions`."""
    var ids: DaemonIds
    """The job user's ids (`uid`, `gid`) and the subordinate ranges the
    container maps to."""
    var driver: CrunDriver
    """How `crun` is run."""
    var leases_in: Optional[String]
    """The directory the leases are made in beside the runs' own directories,
    each as `.lease-<name>`; none: in the store."""
    var arch: String
    """Go's name for the node's architecture, for the seccomp profile."""
    var init_path: String
    """The container's first process on the node (the installed init)."""
    var init_dest: String
    """Where the container sees the init."""
    var nproc_hard: Optional[UInt64]
    """The daemon's own hard `RLIMIT_NPROC`; none for no limit."""
    var nofile_hard: Optional[UInt64]
    """The daemon's own hard `RLIMIT_NOFILE`; none for no limit."""
    var kill_wait_ms: Int
    """How long a stop or a removal waits for a killed container to end."""
    var force_wait_ms: Int
    """How long a removal waits for a supervisor it ended by force."""

    def __init__(
        out self,
        var scratch: String,
        var host_id: String,
        var mount: String,
        var root: String,
        var actions: String,
        var ids: DaemonIds,
        var driver: CrunDriver,
        var arch: String,
        var init_path: String,
        var leases_in: Optional[String] = None,
        var init_dest: String = DEFAULT_DEST,
        var nproc_hard: Optional[UInt64] = None,
        var nofile_hard: Optional[UInt64] = None,
        kill_wait_ms: Int = KILL_WAIT_MS,
        force_wait_ms: Int = KILL_WAIT_MS,
    ):
        self.scratch = scratch^
        self.host_id = host_id^
        self.mount = mount^
        self.root = root^
        self.actions = actions^
        self.ids = ids^
        self.driver = driver^
        self.arch = arch^
        self.init_path = init_path^
        self.leases_in = leases_in^
        self.init_dest = init_dest^
        self.nproc_hard = nproc_hard^
        self.nofile_hard = nofile_hard^
        self.kill_wait_ms = kill_wait_ms
        self.force_wait_ms = force_wait_ms

    def layout(self) -> Layout:
        """Where the leases of these settings are: the one value the runtime,
        the making and removing of a lease and the adoption read."""
        return Layout(
            self.mount.copy(), self.actions.copy(), self.scratch.copy(), self.leases_in.copy()
        )
