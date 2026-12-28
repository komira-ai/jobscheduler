# =============================================================================
# apply.mojo: `apply`: loads the anchor the agent's flags file names, unless it is in force already.
#
# The port of `crates/js-mac-provision/src/apply.rs`. The pf daemon runs it at load and every 30 seconds
# (`js-agent __pf-anchor --flags-file`), so that a run reloads nothing under the agent's own checks. The anchor,
# the state directory and the `pfctl` are the file's (the agent's defaults when it names none): they are the ones
# the agent checks with.
#
# Differences from the Rust code: the `facts` closure is a `FactsSource`, and the `pfctl_of` closure is gone: the
# runner `pf` takes the program as an argument of each call (see pfctl.mojo), and `apply` passes it the `pfctl` the
# file names; `Applied` and `ApplyError` are structs with a `kind`.
# =============================================================================

from .agent_flags import AgentPf, FactsSource, FlagsError, NETWORK, read
from .pfctl import Pfctl
from .policy import AnchorName, UidRange
from .provision import ProvisionError, Provisioner


struct Applied(Copyable, Movable, Equatable, Writable):
    """What `apply` did: `NO_FILE` (there is no flags file: nothing was run), `OFF` (the file sets no
    `--native-network=on`: the agent checks no anchor, nothing was run), `IN_FORCE` (the anchor was in force
    already: nothing was loaded) or `INSTALLED` (the anchor was loaded). It writes one line saying which."""

    # There is no flags file.
    comptime NO_FILE: UInt8 = 0
    # The file sets no `--native-network=on`.
    comptime OFF: UInt8 = 1
    # The anchor was in force already.
    comptime IN_FORCE: UInt8 = 2
    # The anchor was loaded.
    comptime INSTALLED: UInt8 = 3

    var kind: UInt8
    # The flags file (`NO_FILE`, `OFF`).
    var path: String
    # The ceiling the file gives (`OFF`).
    var network: String
    # The anchor (`IN_FORCE`, `INSTALLED`).
    var anchor: AnchorName
    # The uids it limits (`IN_FORCE`, `INSTALLED`).
    var uids: UidRange

    def __init__(
        out self, kind: UInt8, var path: String, var network: String, var anchor: AnchorName, var uids: UidRange
    ):
        """Internal: build a value from its raw parts. Use the constructors named for the variants."""
        self.kind = kind
        self.path = path^
        self.network = network^
        self.anchor = anchor^
        self.uids = uids^

    @staticmethod
    def no_file(var path: String) -> Self:
        """There is no flags file at `path`."""
        return Self(Self.NO_FILE, path^, String(), AnchorName(String()), UidRange(0, 0))

    @staticmethod
    def off(var path: String, var network: String) -> Self:
        """The flags file at `path` gives the ceiling `network`."""
        return Self(Self.OFF, path^, network^, AnchorName(String()), UidRange(0, 0))

    @staticmethod
    def in_force(var anchor: AnchorName, var uids: UidRange) -> Self:
        """`anchor` held the rules for `uids` already."""
        return Self(Self.IN_FORCE, String(), String(), anchor^, uids^)

    @staticmethod
    def installed(var anchor: AnchorName, var uids: UidRange) -> Self:
        """`anchor` was loaded for `uids`."""
        return Self(Self.INSTALLED, String(), String(), anchor^, uids^)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.path == other.path
            and self.network == other.network
            and self.anchor == other.anchor
            and self.uids == other.uids
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the line that says what was done."""
        if self.kind == Self.NO_FILE:
            writer.write("no flags file ", self.path, ": nothing to install")
        elif self.kind == Self.OFF:
            writer.write(
                self.path, ": ", NETWORK, "=", self.network, ": the agent checks no anchor, nothing to install"
            )
        elif self.kind == Self.IN_FORCE:
            writer.write("in force: ", self.anchor, " holds the rules for uids ", self.uids)
        else:
            writer.write("installed ", self.anchor, " for uids ", self.uids)


struct ApplyError(Copyable, Movable, Writable):
    """Why `apply` failed: `FLAGS` (the flags file was refused; `flags` says why) or `PROVISION` (the anchor could
    not be checked or loaded; `provision` says why). It writes the message of the one it holds."""

    # The flags file was refused.
    comptime FLAGS: UInt8 = 0
    # The anchor could not be checked or loaded.
    comptime PROVISION: UInt8 = 1

    var kind: UInt8
    var flags: Optional[FlagsError]
    var provision: Optional[ProvisionError]

    def __init__(out self, kind: UInt8, var flags: Optional[FlagsError], var provision: Optional[ProvisionError]):
        """Internal: build a value from its raw parts. Use `of_flags` or `of_provision`."""
        self.kind = kind
        self.flags = flags^
        self.provision = provision^

    @staticmethod
    def of_flags(var why: FlagsError) -> Self:
        """The flags file was refused, for `why`."""
        return Self(Self.FLAGS, Optional[FlagsError](why^), Optional[ProvisionError]())

    @staticmethod
    def of_provision(var why: ProvisionError) -> Self:
        """The anchor could not be checked or loaded, for `why`."""
        return Self(Self.PROVISION, Optional[FlagsError](), Optional[ProvisionError](why^))

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message of the refusal or failure it holds."""
        if self.kind == Self.FLAGS:
            writer.write(self.flags.value())
        else:
            writer.write(self.provision.value())


def apply[
    F: FactsSource, P: Pfctl
](file: String, euid: UInt32, facts: F, mut pf: P) raises ApplyError -> Applied:
    """Loads the anchor the flags file at `file` names, unless `check` says it is in force already. `euid` is the
    user the file may belong to besides root, and `facts` looks at the file (`SystemFacts` on a machine). `pf` runs
    the `pfctl` the file names. Raises `ApplyError`: the file is refused, or the anchor could not be loaded."""
    var found = AgentPf.no_file()
    try:
        found = read(file, euid, facts)
    except e:
        raise ApplyError.of_flags(e^)
    if found.kind == AgentPf.NO_FILE:
        return Applied.no_file(file)
    if found.kind == AgentPf.OFF:
        return Applied.off(file, found.network)
    var policy = found.policy.take()
    var provisioner = Provisioner(policy.anchor, policy.state_dir, policy.pfctl)
    var in_force = True
    try:
        provisioner.check(pf, policy.uids, policy.endpoints)
    except:
        in_force = False
    if in_force:
        return Applied.in_force(policy.anchor.copy(), policy.uids.copy())
    try:
        provisioner.install(pf, policy.uids, policy.endpoints)
    except e:
        raise ApplyError.of_provision(e^)
    return Applied.installed(policy.anchor.copy(), policy.uids.copy())
