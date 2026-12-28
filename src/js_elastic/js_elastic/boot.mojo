# =============================================================================
# boot.mojo: what a machine is told to do when it boots, as data.
#
# The port of `js_elastic::boot` (crates/js-elastic/src/boot.rs). The service
# builds a `BootPlan`, renders it into a `BootPayload` and hands that to a
# provider; a provider never sees a plan.
#
# What differs from the Rust crate: a SHA-256 is a `List[UInt8]` of 32 bytes,
# not an array.
# =============================================================================

from js_types._debug import debug_quoted

from .ids import HostName

# The container program the agent starts jobs with. The bootstrap names it in
# the agent's unit and checks it exists; a provider whose image keeps it
# elsewhere installs it here.
comptime CONTAINER_BIN: StaticString = "/usr/bin/docker"

# The flag that makes the agent run its jobs through the container engine at
# `CONTAINER_BIN`: the runtime of a Linux build of the agent is `crun`, and the
# engine runs jobs only for an agent given this flag beside
# `--container-bin`, so the boot payload names both.
#
# Rollout order: an agent built before the runtime was the build's own (one
# that still takes `--runtime`) refuses this flag without `--runtime docker`,
# and exits 2 at start. The plan's `Artifact` is a URL and a digest and carries
# no version, so the boot payload cannot tell which agent it installs and
# cannot gate on it: the pinned artifact must be bumped to an agent that takes
# the flag alone in the same deploy as a lease server that renders it (see
# `docs/runbooks/first-live-launch.md`).
comptime ENGINE_OPT_IN: StaticString = "--allow-container-engine"

# The agent's state root, which the bootstrap creates (owner-only) and names in
# the agent's unit. It lies on the machine's root disk.
comptime STATE_ROOT: StaticString = "/var/lib/js-agent/state"

# The agent's scratch root, named in the agent's unit. The agent refuses to
# start when it shares a device with `STATE_ROOT`, so a provider whose
# machines have one disk mounts a file system of its own here in its
# `host_prep`, and the unit does not start without that mount.
comptime SCRATCH_ROOT: StaticString = "/var/lib/js-agent/scratch"


def _write_strings(items: List[String], mut writer: Some[Writer]):
    """Writes `items` as Rust's `Debug` writes a `Vec<String>`."""
    writer.write("[")
    for i in range(len(items)):
        if i > 0:
            writer.write(", ")
        writer.write(debug_quoted(items[i]))
    writer.write("]")


def _write_bytes(items: List[UInt8], mut writer: Some[Writer]):
    """Writes `items` as Rust's `Debug` writes a byte array."""
    writer.write("[")
    for i in range(len(items)):
        if i > 0:
            writer.write(", ")
        writer.write(items[i])
    writer.write("]")


@fieldwise_init
struct SlotName(Copyable, Movable, Equatable, Comparable, Writable):
    """The name of a place in a plan where a secret goes. The plan holds the
    name, never the secret."""

    # The name.
    var value: String

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def __lt__(self, other: Self) -> Bool:
        return self.value < other.value

    def __le__(self, other: Self) -> Bool:
        return self.value <= other.value

    def __gt__(self, other: Self) -> Bool:
        return self.value > other.value

    def __ge__(self, other: Self) -> Bool:
        return self.value >= other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name as Rust's `Debug` does."""
        writer.write("SlotName(", debug_quoted(self.value), ")")


struct BootStep(Copyable, Movable, Equatable, Writable):
    """One step a booting machine runs. `args` is the field of `Run`; `path`
    and `slot` those of `SecretFile`; `url`, `sha256` and `dest` those of
    `Fetch`. A field a variant does not carry is empty."""

    var _tag: UInt8
    var args: List[String]
    var path: String
    var slot: SlotName
    var url: String
    var sha256: List[UInt8]
    var dest: String

    def __init__(
        out self,
        tag: UInt8,
        var args: List[String],
        var path: String,
        var slot: SlotName,
        var url: String,
        var sha256: List[UInt8],
        var dest: String,
    ):
        self._tag = tag
        self.args = args^
        self.path = path^
        self.slot = slot^
        self.url = url^
        self.sha256 = sha256^
        self.dest = dest^

    @staticmethod
    def Run(var args: List[String]) -> Self:
        """Runs a program with these arguments. Never a shell line, and never
        a secret."""
        return Self(
            0,
            args^,
            String(""),
            SlotName(String("")),
            String(""),
            List[UInt8](),
            String(""),
        )

    @staticmethod
    def SecretFile(var path: String, var slot: SlotName) -> Self:
        """Writes the secret `slot` to the file `path`, which the machine
        owner alone reads."""
        return Self(
            1,
            List[String](),
            path^,
            slot^,
            String(""),
            List[UInt8](),
            String(""),
        )

    @staticmethod
    def Fetch(var url: String, var sha256: List[UInt8], var dest: String) -> Self:
        """Downloads `url` to `dest` and checks it against the SHA-256
        `sha256` (32 bytes)."""
        return Self(
            2,
            List[String](),
            String(""),
            SlotName(String("")),
            url^,
            sha256^,
            dest^,
        )

    def is_run(self) -> Bool:
        """Whether this is `Run`."""
        return self._tag == 0

    def is_secret_file(self) -> Bool:
        """Whether this is `SecretFile`."""
        return self._tag == 1

    def is_fetch(self) -> Bool:
        """Whether this is `Fetch`."""
        return self._tag == 2

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 0:
            return self.args == other.args
        if self._tag == 1:
            return self.path == other.path and self.slot == other.slot
        return (
            self.url == other.url
            and self.sha256 == other.sha256
            and self.dest == other.dest
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the step as Rust's `Debug` does."""
        if self._tag == 0:
            writer.write("Run(")
            _write_strings(self.args, writer)
            writer.write(")")
        elif self._tag == 1:
            writer.write(
                "SecretFile { path: ",
                debug_quoted(self.path),
                ", slot: ",
                self.slot,
                " }",
            )
        else:
            writer.write("Fetch { url: ", debug_quoted(self.url), ", sha256: ")
            _write_bytes(self.sha256, writer)
            writer.write(", dest: ", debug_quoted(self.dest), " }")


def _steps_equal(a: List[BootStep], b: List[BootStep]) -> Bool:
    """Whether two lists of steps hold equal steps in order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _write_steps(items: List[BootStep], mut writer: Some[Writer]):
    """Writes `items` as Rust's `Debug` writes a `Vec<BootStep>`."""
    writer.write("[")
    for i in range(len(items)):
        if i > 0:
            writer.write(", ")
        writer.write(items[i])
    writer.write("]")


@fieldwise_init
struct Artifact(Copyable, Movable, Equatable, Writable):
    """A file to download and the hash it must have."""

    # Where from.
    var url: String
    # The SHA-256 the file must have (32 bytes).
    var sha256: List[UInt8]

    def __eq__(self, other: Self) -> Bool:
        return self.url == other.url and self.sha256 == other.sha256

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the artifact as Rust's `Debug` does."""
        writer.write("Artifact { url: ", debug_quoted(self.url), ", sha256: ")
        _write_bytes(self.sha256, writer)
        writer.write(" }")


@fieldwise_init
struct BootPlan(Copyable, Movable, Equatable, Writable):
    """Everything one launch tells its machine, with secrets as named
    slots."""

    # The agent to install.
    var agent: Artifact
    # The scheduler's address, which the agent dials.
    var scheduler_url: String
    # The pool the machine is for.
    var pool: String
    # The machine's name.
    var host: HostName
    # What the provider's stock image lacks.
    var host_prep: List[BootStep]
    # What the pool's network mode adds.
    var network: List[BootStep]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.agent == other.agent
            and self.scheduler_url == other.scheduler_url
            and self.pool == other.pool
            and self.host == other.host
            and _steps_equal(self.host_prep, other.host_prep)
            and _steps_equal(self.network, other.network)
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the plan as Rust's `Debug` does."""
        writer.write(
            "BootPlan { agent: ",
            self.agent,
            ", scheduler_url: ",
            debug_quoted(self.scheduler_url),
            ", pool: ",
            debug_quoted(self.pool),
            ", host: HostName(",
            debug_quoted(self.host.as_str()),
            "), host_prep: ",
        )
        _write_steps(self.host_prep, writer)
        writer.write(", network: ")
        _write_steps(self.network, writer)
        writer.write(" }")
