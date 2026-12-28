# =============================================================================
# runtime.mojo: the seam every runtime implements: create and start a run's
# container, poll it, stop it, remove it, and list the containers the agent
# made, each labelled with what it booked.
#
# The port of the `Runtime` trait of crates/js-agent/src/lifecycle/runtime.rs,
# its types (`RunHandle`, `Exit`, `Status`, `Found`, `RuntimeError`, `RunSpec`,
# `ResolvedMount`) and the labels of lifecycle/runtime/label.rs.
#
# Differences from Rust: the trait holds the calls the lifecycle of this step
# makes, each required (Mojo has no default bodies to lean on): the image
# prefetch, the asynchronous create and removal, the native, Xcode, egress,
# file-system and provider calls come with the steps that port the runtimes
# (J17 to J20). `stop` takes the grace in milliseconds. `check_vm` answers the
# refusal itself, or none when the runtime runs VMs.
# =============================================================================

from js_types import TextMap
from js_wire import Isolation, JobUsage, LogTail


# ---- labels (lifecycle/runtime/label.rs) ------------------------------------

comptime LABEL_RUN: StaticString = "jobscheduler.dev/run-id"
"""The run (job) id of the container."""
comptime LABEL_LEASE: StaticString = "jobscheduler.dev/lease-id"
"""The lease (allocation) id the run was started under."""
comptime LABEL_CPU_MILLIS: StaticString = "jobscheduler.dev/cpu-millis"
"""The CPU the run booked, in thousandths of a core."""
comptime LABEL_MEMORY_BYTES: StaticString = "jobscheduler.dev/memory-bytes"
"""The memory the run booked, in bytes."""
comptime LABEL_DISK_BYTES: StaticString = "jobscheduler.dev/disk-bytes"
"""The scratch disk the run booked, in bytes."""
comptime LABEL_GPUS: StaticString = "jobscheduler.dev/gpus"
"""The GPU indices the run holds, comma separated."""
comptime LABEL_WALL_MS: StaticString = "jobscheduler.dev/wall-ms"
"""The run's wall-time limit, in milliseconds."""
comptime LABEL_ISOLATION: StaticString = "jobscheduler.dev/isolation"
"""`contained` or `host`; any other value, or none, is a host job."""
comptime LABEL_SLOT: StaticString = "jobscheduler.dev/slot"
"""The slot the run holds."""
comptime LABEL_KEYING: StaticString = "jobscheduler.dev/keying"
"""`job` for a container keyed by job, the only kind this release takes
over."""
comptime KEYING_JOB: StaticString = "job"
"""The value of `LABEL_KEYING` for a container keyed by job."""


# ---- types ------------------------------------------------------------------


@fieldwise_init
struct RunHandle(Copyable, Movable, Equatable, Writable):
    """A runtime's name for one container it made."""

    # The runtime's id of the container.
    var id: String

    def __eq__(self, other: Self) -> Bool:
        return self.id == other.id

    def __ne__(self, other: Self) -> Bool:
        return self.id != other.id

    def write_to(self, mut writer: Some[Writer]):
        """Writes the id."""
        writer.write(self.id)


@fieldwise_init
struct Exit(ImplicitlyCopyable, Copyable, Movable):
    """How a container's process ended."""

    # The exit status.
    var code: Int32
    # Whether the kernel's OOM killer ended it.
    var oom_killed: Bool


struct Status(ImplicitlyCopyable, Copyable, Movable):
    """What a poll of a container found: it runs, it exited, or it is gone."""

    var _v: UInt8
    # How it ended; meaningful only for `exited`.
    var exit: Exit

    def __init__(out self, v: UInt8, exit: Exit):
        """A status of the given kind."""
        self._v = v
        self.exit = exit

    @staticmethod
    def running() -> Self:
        """The container runs."""
        return Self(0, Exit(0, False))

    @staticmethod
    def exited(exit: Exit) -> Self:
        """The container's process ended with `exit`."""
        return Self(1, exit)

    @staticmethod
    def gone() -> Self:
        """The container is not there."""
        return Self(2, Exit(0, False))

    def is_running(self) -> Bool:
        """Whether the container runs."""
        return self._v == 0

    def is_exited(self) -> Bool:
        """Whether the container's process ended."""
        return self._v == 1

    def is_gone(self) -> Bool:
        """Whether the container is not there."""
        return self._v == 2


@fieldwise_init
struct Found(Copyable, Movable):
    """A container the runtime lists as the agent's, with its labels."""

    # The container.
    var id: RunHandle
    # Its labels.
    var labels: TextMap
    # How long it has run.
    var running_ms: UInt64
    # Whether it was created and never started.
    var never_started: Bool


@fieldwise_init
struct RuntimeError(Copyable, Movable, Writable):
    """Why a runtime call failed, in the runtime's words."""

    # What went wrong.
    var message: String

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


@fieldwise_init
struct Refusal(Copyable, Movable, Writable):
    """A start the agent refuses: the wire code and why."""

    # The refusal code the result's `detail` carries.
    var code: String
    # Why, for the operator.
    var why: String

    def write_to(self, mut writer: Some[Writer]):
        """Writes `code: why`."""
        writer.write(self.code, ": ", self.why)


@fieldwise_init
struct ResolvedMount(Copyable, Movable):
    """A mount the agent resolved under one of its roots."""

    # The canonical host path.
    var host: String
    # The path the job sees (the mount's path below its root).
    var target: String
    # Whether the job may only read it.
    var ro: Bool


struct RunSpec(Copyable, Movable):
    """What the lifecycle asks a runtime to create and start for one run."""

    # The run (job) id.
    var run_id: String
    # The image, pinned by digest.
    var image: String
    # The command line after the image.
    var args: List[String]
    # The CPU the run booked.
    var cpu_millis: UInt64
    # The memory the run booked.
    var memory_bytes: UInt64
    # A bound on the run's processes, when the start gives one.
    var pids: Optional[UInt64]
    # The GPUs the run holds.
    var gpu_indices: List[UInt32]
    # The directories the run sees.
    var mounts: List[ResolvedMount]
    # The run's scratch directory.
    var scratch: String
    # The slot the run holds.
    var slot: UInt32
    # Container or host.
    var isolation: Isolation
    # The container's labels: the start's own, then the agent's, which win.
    var labels: TextMap

    def __init__(
        out self,
        var run_id: String,
        var image: String,
        var args: List[String],
        cpu_millis: UInt64,
        memory_bytes: UInt64,
        pids: Optional[UInt64],
        var gpu_indices: List[UInt32],
        var mounts: List[ResolvedMount],
        var scratch: String,
        slot: UInt32,
        isolation: Isolation,
        var labels: TextMap,
    ):
        """A spec of the given parts."""
        self.run_id = run_id^
        self.image = image^
        self.args = args^
        self.cpu_millis = cpu_millis
        self.memory_bytes = memory_bytes
        self.pids = pids
        self.gpu_indices = gpu_indices^
        self.mounts = mounts^
        self.scratch = scratch^
        self.slot = slot
        self.isolation = isolation
        self.labels = labels^


trait Runtime(Movable, Deinitable):
    """A container runtime the lifecycle drives. Every call returns at once or
    within the runtime's own bound; the lifecycle never sleeps."""

    def create_and_start(mut self, spec: RunSpec) raises RuntimeError -> RunHandle:
        """Creates and starts the run's container, labelled with
        `spec.labels`."""
        ...

    def poll(mut self, id: RunHandle) raises RuntimeError -> Status:
        """Whether the container runs, exited, or is gone."""
        ...

    def stop(mut self, id: RunHandle, grace_ms: UInt64) raises RuntimeError:
        """Asks the container to stop, killing it after `grace_ms`. A container
        that is gone is not an error."""
        ...

    def remove(mut self, id: RunHandle) raises RuntimeError:
        """Removes the container. A container that is gone is not an error."""
        ...

    def list_labelled(mut self) raises RuntimeError -> List[Found]:
        """Every container that carries `LABEL_RUN`, running or not."""
        ...

    def usage(mut self, id: RunHandle) -> Optional[JobUsage]:
        """What the container's job used, read once it exited; none when it
        cannot be read."""
        ...

    def log_tail(mut self, id: RunHandle) raises RuntimeError -> Optional[LogTail]:
        """The end of what the job printed, when the runtime keeps it."""
        ...

    def supports_gpus(self) -> Bool:
        """Whether a container on this host can use a GPU."""
        ...

    def check_vm(self, image: String) -> Optional[Refusal]:
        """Why a VM start of `image` is refused here; none when it can run."""
        ...
