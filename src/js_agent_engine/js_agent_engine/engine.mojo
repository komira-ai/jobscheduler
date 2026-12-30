# =============================================================================
# engine.mojo: which command line the runtime speaks (`Engine`), the bounds of
# one call, and `CliError`, why a call or a start failed.
#
# The port of `Engine`, `CliError`, `CALL_LIMIT` and `CALL_OUTPUT_CAP` of
# crates/js-agent/src/cli_runtime/mod.rs. The text of every error is Rust's,
# word for word: the lifecycle records it.
#
# Differences from Rust: `CliError` is one struct with a `kind` and the
# message (the Rust enum's variants wrapping `ArgsError` and `SubidError` are
# converted by the runtime, which keeps their text); `NativeBody` has no
# counterpart (a `RunSpec` of js_agent_core has no native body).
# =============================================================================

from js_agent_core.runtime import RuntimeError

comptime CALL_LIMIT_MS: Int = 600_000
"""How long one call of the runtime may take, besides the stop grace it is
given: long enough for an image to be pulled by `create`."""

comptime CALL_OUTPUT_CAP: Int = 256 * 1024
"""The most output of one call that is accepted, in bytes."""


struct Engine(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Which command line the runtime speaks: `docker` or `podman`."""

    var _v: Int

    comptime DOCKER = Engine(0)
    """`docker`."""
    comptime PODMAN = Engine(1)
    """`podman`."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    @staticmethod
    def of_version(text: String) -> Optional[Engine]:
        """The engine whose `--version` printed `text`, when it is one the
        agent knows (Podman first: its Docker emulation says both)."""
        var lower = text.lower()
        if "podman" in lower:
            return Optional[Engine](Engine.PODMAN)
        if "docker" in lower:
            return Optional[Engine](Engine.DOCKER)
        return None


struct CliErrorKind(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Which failure a `CliError` is."""

    var _v: Int

    comptime CALL = CliErrorKind(0)
    """The program could not be run or exited with a status other than 0."""
    comptime UNREADABLE = CliErrorKind(1)
    """The program succeeded and printed what the call cannot read."""
    comptime NOT_AN_ENGINE = CliErrorKind(2)
    """`--version` names neither Docker nor Podman."""
    comptime NOT_CONTAINED = CliErrorKind(3)
    """A host job reached the container runtime."""
    comptime GPU_UNSUPPORTED = CliErrorKind(4)
    """A job named a GPU on a host whose containers cannot reach one."""
    comptime BAD_ID = CliErrorKind(5)
    """An id that is not a container id the runtime would print."""
    comptime NAME = CliErrorKind(6)
    """A run id that cannot be made a container name."""
    comptime AGENT_NOT_ROOT = CliErrorKind(7)
    """Mapped jobs and an agent that is not root."""
    comptime NO_USERNS = CliErrorKind(8)
    """Docker's daemon does not remap user namespaces."""
    comptime REMAP_DIFFERS = CliErrorKind(9)
    """Docker's daemon remaps to another range."""
    comptime SCRATCH = CliErrorKind(10)
    """The scratch directory or the profile file cannot be made ready."""
    comptime MOUNTS_DIFFER = CliErrorKind(11)
    """The mounts the engine made are not the ones the agent resolved."""
    comptime BLIND = CliErrorKind(12)
    """The container's process is not in the agent's `/proc`."""
    comptime ABANDONED = CliErrorKind(13)
    """A step of starting failed and the container was removed again."""
    comptime ARGS = CliErrorKind(14)
    """A value that cannot be given to the engine safely."""
    comptime SUBID = CliErrorKind(15)
    """The `--container-subuid` range cannot be used or is claimed."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct CliError(Copyable, Movable, Writable):
    """A call that failed. The text is the runtime's program and its exit,
    never what it printed."""

    var kind: CliErrorKind
    """Which failure."""
    var message: String
    """The text the lifecycle records."""
    var _blind: Bool

    def __init__(out self, kind: CliErrorKind, var message: String, blind: Bool = False):
        self.kind = kind
        self.message = message^
        self._blind = blind

    @staticmethod
    def call(call: String, why: String) -> Self:
        """The program of `call` could not be run or failed: `<call>: <why>`."""
        return Self(CliErrorKind.CALL, call + ": " + why)

    @staticmethod
    def unreadable(call: String) -> Self:
        """The program of `call` printed what cannot be read."""
        return Self(CliErrorKind.UNREADABLE, call + ": unreadable output")

    @staticmethod
    def not_an_engine() -> Self:
        """`--version` names neither Docker nor Podman."""
        return Self(CliErrorKind.NOT_AN_ENGINE, "--container-bin is neither docker nor podman")

    @staticmethod
    def not_contained() -> Self:
        """A host job reached the container runtime."""
        return Self(CliErrorKind.NOT_CONTAINED, "only a contained job runs in a container")

    @staticmethod
    def gpu_unsupported() -> Self:
        """A GPU job on a host whose containers cannot use one."""
        return Self(CliErrorKind.GPU_UNSUPPORTED, "containers on this host cannot use a GPU")

    @staticmethod
    def bad_id() -> Self:
        """An id that is not a container id."""
        return Self(CliErrorKind.BAD_ID, "not a container id")

    @staticmethod
    def name() -> Self:
        """A run id that cannot be made a container name."""
        return Self(CliErrorKind.NAME, "the run id cannot be made a container name")

    @staticmethod
    def mounts_differ() -> Self:
        """The mounts of the container are not the resolved ones."""
        return Self(CliErrorKind.MOUNTS_DIFFER, "the mounts of the container are not the ones the agent resolved")

    @staticmethod
    def scratch(why: String) -> Self:
        """The scratch directory could not be made ready: `scratch: <why>`."""
        return Self(CliErrorKind.SCRATCH, "scratch: " + why)

    @staticmethod
    def blind(pid: UInt32) -> Self:
        """The process `pid` of the container is not in the agent's `/proc`."""
        return Self(
            CliErrorKind.BLIND,
            "the process "
            + String(pid)
            + " of the container is not in the agent's /proc: the agent does not see the host its jobs run on",
        )

    @staticmethod
    def agent_not_root() -> Self:
        """Mapped jobs need an agent that runs as root."""
        return Self(
            CliErrorKind.AGENT_NOT_ROOT,
            "--container-subuid: the agent must run as root: it gives each run's scratch directory to the job's"
            " mapped user",
        )

    @staticmethod
    def no_userns(user: String) -> Self:
        """Docker's daemon does not remap user namespaces."""
        return Self(
            CliErrorKind.NO_USERNS,
            'the docker daemon does not remap user namespaces: set "userns-remap": "'
            + user
            + '" in daemon.json (the user needs an entry in /etc/subuid and /etc/subgid) and restart the daemon;'
            " --container-subuid runs every job in a user namespace mapped onto that user's range, and Docker has"
            " no per-container map",
        )

    @staticmethod
    def remap_differs(user: String, range: String, root: String) -> Self:
        """Docker's daemon remaps to a range other than the one named."""
        return Self(
            CliErrorKind.REMAP_DIFFERS,
            "the docker daemon remaps to "
            + root
            + " (the ids its data root names), not to the range "
            + range
            + " of --container-subuid "
            + user
            + ': set "userns-remap": "'
            + user
            + '" in daemon.json and restart the daemon',
        )

    @staticmethod
    def abandoned(why: CliError, removal: Optional[CliError]) -> Self:
        """A step of starting failed after the engine may have made the
        container, which was removed again; `removal` is why it could not be.
        A blind `why` stays blind."""
        var note = String()
        if removal:
            note = "; the container could not be removed: " + removal.value().message
        return Self(CliErrorKind.ABANDONED, why.message + note, why.kind == CliErrorKind.BLIND)

    def is_call(self) -> Bool:
        """Whether this is a failed call."""
        return self.kind == CliErrorKind.CALL

    def is_blind(self) -> Bool:
        """Whether the start failed because the agent does not see its jobs'
        host."""
        return self._blind

    def as_runtime_error(self) -> RuntimeError:
        """The error the lifecycle records."""
        return RuntimeError(self.message.copy())

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)
