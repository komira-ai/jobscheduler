# =============================================================================
# policy.mojo: everything a run may do that a caller can influence, built once and then only narrowed.
#
# The port of crates/js-mac-pool/src/seatbelt/policy.rs (its `PolicyError` is in policy_error.mojo, its `MAX_LISTED`
# in bounds.mojo, and `AllowGrants` in allow.mojo).
#
# What differs from the Rust crate:
#   - The methods that consume `self` in Rust (`allowing`, `narrowed`, `with_host_ports`, `with_local_mounts`) borrow
#     it and answer a new `Policy`; the one they were called on is unchanged.
#   - The sets (`BTreeSet`) are sorted lists of distinct values.
#   - The fields are private by name (`_x`) and read through methods; `granting` is the method `allowing` calls with a
#     major version in place of an assurance, for the self-test's own probes.
# =============================================================================

from .allow import AllowGrants, Assurance, MacosMajor
from .bounds import MAX_LISTED
from .grant import ReadGrant
from .net import Net, Ports
from .path import AbsPath
from .policy_error import PolicyError, bounded
from .trees import MountTrees


struct ReadModel(ImplicitlyCopyable, Copyable, Equatable, Movable):
    """Which reads the profile permits."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime Open = ReadModel(_v=0)
    """Reads are open (toolchains read widely) except the listed denies. Writes and the network are denied first and
    granted back narrowly."""
    comptime Allow = ReadModel(_v=1)
    """Reads are an allow-list: a base set of the macOS version, the run's own places and the grants of
    `Policy.allowing`. A policy of this model has no profile until it has its grants, and those need the `Assurance`
    of a passing start-up self-test on this host."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct MountGrant(Copyable, Comparable, Equatable, Movable):
    """One host directory a run may use, granted by its canonical path (Seatbelt matches the resolved path, so a link
    in the run directory is covered by the grant of its target). Grants order by path, then `write`, then `no_exec`."""

    var path: AbsPath
    """The canonical host path."""
    var write: Bool
    """Whether the run may also write below `path`."""
    var no_exec: Bool
    """Whether the run may not execute or map as executable anything below `path`."""

    def __init__(out self, path: AbsPath, write: Bool, no_exec: Bool):
        self.path = path.copy()
        self.write = write
        self.no_exec = no_exec

    def _cmp(self, other: Self) -> Int:
        if self.path < other.path:
            return -1
        if self.path > other.path:
            return 1
        if self.write != other.write:
            return 1 if self.write else -1
        if self.no_exec != other.no_exec:
            return 1 if self.no_exec else -1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._cmp(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self._cmp(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self._cmp(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._cmp(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._cmp(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._cmp(other) >= 0


struct SlotLayout(Copyable, Equatable, Movable):
    """The places the slot layout produced for one run. Nothing else is ever writable."""

    var run: AbsPath
    """The run directory: writable."""
    var uid_entry: Optional[AbsPath]
    """The user's own `/var/folders/<xx>/<hash>` entry (spelled under `/private`): writable. Empty for a layout that
    does not know it, which grants nothing there."""
    var inputs: List[AbsPath]
    """Read-only inputs: write-denied after the grants, so they stay unwritable inside the run directory."""
    var read_denies: List[AbsPath]
    """Paths a run may not read (the agent's state, the store, credentials)."""
    var mounts: List[MountGrant]
    """Host directories granted to this run, after the read denies (so a mount under a denied mount root is readable
    again) and before the network rules."""
    var trees: Optional[MountTrees]
    """The run's own trees on the store's shared mount, if the host has one: nothing else below the mount's root is
    readable. Rendered before the read denies, so a read deny also holds inside a tree."""

    def __init__(
        out self,
        run: AbsPath,
        var uid_entry: Optional[AbsPath],
        var inputs: List[AbsPath],
        var read_denies: List[AbsPath],
        var mounts: List[MountGrant],
        var trees: Optional[MountTrees],
    ):
        self.run = run.copy()
        self.uid_entry = uid_entry^
        self.inputs = inputs^
        self.read_denies = read_denies^
        self.mounts = mounts^
        self.trees = trees^

    def __eq__(self, other: Self) -> Bool:
        if not (
            self.run == other.run
            and self.inputs == other.inputs
            and self.read_denies == other.read_denies
            and self.mounts == other.mounts
        ):
            return False
        if Bool(self.uid_entry) != Bool(other.uid_entry):
            return False
        if self.uid_entry and self.uid_entry.value() != other.uid_entry.value():
            return False
        if Bool(self.trees) != Bool(other.trees):
            return False
        if self.trees and self.trees.value() != other.trees.value():
            return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Caps(Copyable, Equatable, Movable):
    """What the agent allows at most, from its flags."""

    var net: Net
    """The highest network level any run gets."""
    var read_model: ReadModel
    """The read model of the pool."""

    def __init__(out self, net: Net, read_model: ReadModel):
        self.net = net.copy()
        self.read_model = read_model.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.net == other.net and self.read_model == other.read_model

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Narrowing(Copyable, Movable):
    """A request to narrow a policy. Every field can only take something away or add a deny: a level is met with the
    policy's level (the lower wins), the user-folder grant can be dropped, and paths can be added to the denies. There
    is no field that adds a grant or raises a level (the own home's read grant that follows the homes' denies gives
    back only what they took); a job's host ports are a network grant outside the level, given by
    `Policy.with_host_ports`, and the permission to mount below the run directory is a grant of its own, given by
    `Policy.with_local_mounts`."""

    var net: Optional[Net]
    """A level to meet with the policy's."""
    var drop_uid_entry: Bool
    """Drop the write grant of the user's `/var/folders` entry."""
    var protect: List[AbsPath]
    """More paths to write-protect after the grants."""
    var deny_read: List[AbsPath]
    """More paths to read-deny."""
    var deny_homes: List[AbsPath]
    """Roots of users' homes to read-deny, the run's own home below one excepted (the directory just below the deepest
    root that holds the run directory): their denies come before every read grant of the profile, so the own home
    (granted back right after them, with the names of its ancestors), the trees and the mount grants still open what
    they name, and the read denies still close what they name. A root at or below the own home is refused
    (`PolicyError.homes_in_own_home`), and so is a mount grant at or above a root (`PolicyError.mount_over_read_deny`)."""

    def __init__(out self):
        self.net = None
        self.drop_uid_entry = False
        self.protect = List[AbsPath]()
        self.deny_read = List[AbsPath]()
        self.deny_homes = List[AbsPath]()


def _insert_path(mut set: List[AbsPath], path: AbsPath):
    """Adds `path` to the sorted list `set` unless it is there."""
    var at = len(set)
    for i in range(len(set)):
        if set[i] == path:
            return
        if path < set[i]:
            at = i
            break
    set.insert(at, path.copy())


def _insert_mount(mut set: List[MountGrant], mount: MountGrant):
    var at = len(set)
    for i in range(len(set)):
        if set[i] == mount:
            return
        if mount < set[i]:
            at = i
            break
    set.insert(at, mount.copy())


def _paths_of(list: List[AbsPath]) -> List[AbsPath]:
    var out = List[AbsPath]()
    for i in range(len(list)):
        _insert_path(out, list[i])
    return out^


struct Policy(Copyable, Equatable, Movable):
    """Everything a run may do that a caller can influence. A `Policy` is built once from the slot layout and the
    agent's caps; after that a caller can only narrow it."""

    var _run: AbsPath
    var _uid_entry: Optional[AbsPath]
    var _inputs: List[AbsPath]
    var _read_denies: List[AbsPath]
    var _homes: List[AbsPath]
    var _mounts: List[MountGrant]
    var _trees: Optional[MountTrees]
    var _net: Net
    var _host_ports: Optional[Ports]
    var _local_mounts: Bool
    var _read_model: ReadModel
    var _allow: Optional[AllowGrants]

    def __init__(
        out self,
        *,
        var _run: AbsPath,
        var _uid_entry: Optional[AbsPath],
        var _inputs: List[AbsPath],
        var _read_denies: List[AbsPath],
        var _mounts: List[MountGrant],
        var _trees: Optional[MountTrees],
        var _net: Net,
        var _read_model: ReadModel,
    ):
        self._run = _run^
        self._uid_entry = _uid_entry^
        self._inputs = _inputs^
        self._read_denies = _read_denies^
        self._homes = List[AbsPath]()
        self._mounts = _mounts^
        self._trees = _trees^
        self._net = _net^
        self._host_ports = None
        self._local_mounts = False
        self._read_model = _read_model^
        self._allow = None

    @staticmethod
    def base(layout: SlotLayout, caps: Caps) raises PolicyError -> Self:
        """The widest policy for `layout` that `caps` allow.

        Raises `PolicyError.too_many` for a list over `MAX_LISTED`, `mount_over_read_deny` for a mount grant at or
        above a read-denied path, `mount_over_trees` for a mount grant that overlaps the trees' mount root, and
        `trees_need_open_model` for trees under the allow read model."""
        var mounts = List[MountGrant]()
        for i in range(len(layout.mounts)):
            _insert_mount(mounts, layout.mounts[i])
        var policy = Self(
            _run=layout.run.copy(),
            _uid_entry=layout.uid_entry.copy(),
            _inputs=_paths_of(layout.inputs),
            _read_denies=_paths_of(layout.read_denies),
            _mounts=mounts^,
            _trees=layout.trees.copy(),
            _net=caps.net.copy(),
            _read_model=caps.read_model.copy(),
        )
        policy._check()
        if policy._trees:
            if policy._read_model != ReadModel.Open:
                raise PolicyError.trees_need_open_model()
            var root = policy._trees.value().root()
            for i in range(len(policy._mounts)):
                var at = policy._mounts[i].path.copy()
                if at.starts_with(root) or root.starts_with(at):
                    raise PolicyError.mount_over_trees()
        return policy^

    def allowing(self, assurance: Assurance, grants: List[ReadGrant]) raises PolicyError -> Self:
        """This policy with its read grants, for the allow model. `assurance` is the proof that the start-up self-test
        passed on this host, for the macOS version whose base set the profile gets. Grants are made of proof objects
        (`ReadGrant`), so a caller cannot name a path; they can still only be given once, and `Narrowing` can take
        nothing back from them but add denies after them.

        Raises `not_allow_model` for an open policy, `already_granted` for a second call, `two_xcodes`, and `too_many`
        for a list over `MAX_LISTED`."""
        return self.granting(assurance.major(), grants)

    def granting(self, major: MacosMajor, grants: List[ReadGrant]) raises PolicyError -> Self:
        """The same, for the self-test's own probes, which run before there is an assurance."""
        if self._read_model != ReadModel.Allow:
            raise PolicyError.not_allow_model()
        if self._allow:
            raise PolicyError.already_granted()
        var out = self.copy()
        out._allow = Optional[AllowGrants](AllowGrants.new(major, grants))
        return out^

    def narrowed(self, var narrowing: Narrowing) raises PolicyError -> Self:
        """This policy with `narrowing` applied. No narrowing widens anything.

        Raises `too_many` for a list that grows over `MAX_LISTED`, `mount_over_read_deny` for a read deny or a homes
        root added at or below a mount grant (the grant would reopen it), and `homes_in_own_home` for a homes root at
        or below the run's own home."""
        var out = self.copy()
        if narrowing.net:
            out._net = out._net.narrow(narrowing.net.value())
        if narrowing.drop_uid_entry:
            out._uid_entry = None
        for i in range(len(narrowing.protect)):
            _insert_path(out._inputs, narrowing.protect[i])
        for i in range(len(narrowing.deny_read)):
            _insert_path(out._read_denies, narrowing.deny_read[i])
        for i in range(len(narrowing.deny_homes)):
            _insert_path(out._homes, narrowing.deny_homes[i])
        out._check()
        return out^

    def with_host_ports(self, ports: Ports) -> Self:
        """This policy with `ports` of the host's loopback reachable by the run whatever its network level: a job's
        host ports, which the agent's `--host-port` bounds, not its network ceiling. The level stays as it is
        (narrowing never widens, so no level could carry them at a ceiling of `Net.off`); the profile adds
        `(allow network* (remote ip "localhost:PORT"))` for each port under `Net.off` and `Net.with_ports`, and nothing
        at `Net.loopback` and above, where loopback is not filtered. A `Narrowing` applied after lowers the level and
        leaves these ports. Given again, the ports are the ones given last."""
        var out = self.copy()
        out._host_ports = Optional[Ports](ports.copy())
        return out^

    def with_local_mounts(self) -> Self:
        """This policy with file-mount allowed at a directory strictly below the run directory (a grant outside the
        level, as `with_host_ports` is: a `Narrowing` never removes it). Every profile denies `file-mount`; with this
        the profile then allows it below `RUN`, and denies it again at `RUN` itself, below each read-denied path and
        below each input, so a mount reopens none of them. The profile limits where, not which file system kind. The
        profile cannot unmount anything: the agent unmounts every file system below the run directory when the run
        ends, before its outputs are collected."""
        var out = self.copy()
        out._local_mounts = True
        return out^

    def net(self) -> Net:
        """The network level."""
        return self._net.copy()

    def read_model(self) -> ReadModel:
        """The read model."""
        return self._read_model.copy()

    def _check(self) raises PolicyError:
        bounded(len(self._inputs), "inputs")
        bounded(len(self._read_denies), "read denies")
        bounded(len(self._homes), "homes")
        bounded(len(self._mounts), "mounts")
        for m in range(len(self._mounts)):
            var at = self._mounts[m].path.copy()
            for i in range(len(self._read_denies)):
                if self._read_denies[i].starts_with(at):
                    raise PolicyError.mount_over_read_deny()
            for i in range(len(self._homes)):
                if self._homes[i].starts_with(at):
                    raise PolicyError.mount_over_read_deny()
        var own = self.own_home()
        for i in range(len(self._homes)):
            var home = self._homes[i].as_str()
            if home.startswith(own):
                if home.byte_length() == own.byte_length() or home.as_bytes()[own.byte_length()] == 47:
                    raise PolicyError.homes_in_own_home()

    def allow(self) -> Optional[AllowGrants]:
        """The grants of the allow model, once given."""
        return self._allow.copy()

    def run(self) -> AbsPath:
        """The run directory."""
        return self._run.copy()

    def uid_entry(self) -> Optional[AbsPath]:
        """The user's own `/var/folders` entry, if the policy grants it."""
        return self._uid_entry.copy()

    def inputs(self) -> List[AbsPath]:
        """The write-protected inputs, sorted."""
        return self._inputs.copy()

    def read_denies(self) -> List[AbsPath]:
        """The read-denied paths, sorted."""
        return self._read_denies.copy()

    def homes(self) -> List[AbsPath]:
        """The homes roots, sorted."""
        return self._homes.copy()

    def own_home(self) -> String:
        """The run's own home: the directory just below the deepest homes root that holds the run directory below it
        (`/Users/<account>` for `/Users/<account>/exec`), or the run directory itself when no root holds it. A prefix
        of the run directory, by whole components."""
        var run = self._run.as_str()
        var holder = -1
        for i in range(len(self._homes)):
            var home = self._homes[i].copy()
            if self._run.starts_with(home) and self._run != home:
                if home.as_str().byte_length() > holder:
                    holder = home.as_str().byte_length()
        if holder < 0:
            return run
        var rest = String(run[byte = holder + 1 :])
        var at = rest.find("/").or_else(-1)
        if at < 0:
            return run
        return String(run[byte=: holder + 1 + at])

    def mounts(self) -> List[MountGrant]:
        """The mount grants, sorted."""
        return self._mounts.copy()

    def trees(self) -> Optional[MountTrees]:
        """The trees of the run on the store's mount, if any."""
        return self._trees.copy()

    def local_mounts(self) -> Bool:
        """Whether the run may mount below its run directory (`with_local_mounts`)."""
        return self._local_mounts

    def host_ports(self) -> Optional[Ports]:
        """The ports of the host's loopback the run reaches whatever its level (`with_host_ports`), if any."""
        return self._host_ports.copy()

    def __eq__(self, other: Self) -> Bool:
        if not (
            self._run == other._run
            and self._inputs == other._inputs
            and self._read_denies == other._read_denies
            and self._homes == other._homes
            and self._mounts == other._mounts
            and self._net == other._net
            and self._local_mounts == other._local_mounts
            and self._read_model == other._read_model
        ):
            return False
        if Bool(self._uid_entry) != Bool(other._uid_entry):
            return False
        if self._uid_entry and self._uid_entry.value() != other._uid_entry.value():
            return False
        if Bool(self._trees) != Bool(other._trees):
            return False
        if self._trees and self._trees.value() != other._trees.value():
            return False
        if Bool(self._host_ports) != Bool(other._host_ports):
            return False
        if Bool(self._host_ports) and self._host_ports.value() != other._host_ports.value():
            return False
        if Bool(self._allow) != Bool(other._allow):
            return False
        if self._allow and self._allow.value() != other._allow.value():
            return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
