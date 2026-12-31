# =============================================================================
# selftest.mojo: the start-up self-test of the allow read model: the steps to run, and the judgement of what they did.
#
# The port of crates/js-mac-pool/src/seatbelt/selftest.rs; the documentation of its types is the Rust crate's. A
# `SelfTest` is made from a `Fixture` (the fixture run's places, its grants, a file in a granted tree and the canaries the
# agent placed); its steps are commands to run, each under a profile or without one; the caller runs them and gives
# `judge` an `Outcome` for each; only a self-test that went right gives an `Assurance`.
#
# What differs from the Rust crate:
#   - `Class`, `Role`, `Why` and `Outcome` are structs with constants (`Class.RunTrue`).
#   - `Step.args` and `Step.argv` are `String`s; `Step.env` is a `List[Param]`; `Step.command` is `program()` and
#     `args()`.
#   - `judge` raises `Failures` (a struct holding the `List[Failure]`) for what Rust returns as `Err(Vec<Failure>)`.
#   - `Outcome.from_exit` takes the exit code as an `Optional[Int]`.
#   - `Assurance` is in allow.mojo.
# =============================================================================

from ._text import debug_str, lines_of, trim
from .allow import Assurance, MacosMajor
from .grant import PinnedTree, ReadGrant
from .net import Net
from .param import Param
from .path import AbsPath, PathError
from .policy import Caps, Policy, ReadModel, SlotLayout
from .policy_error import PolicyError
from .profile import Profile
from .scan import PrivilegedScan
from .xcode import HostXcode

comptime STUB_SOURCE = "stub.c"
"""The file the Xcode steps compile, placed by the agent in the run directory."""

comptime STUB_OUTPUT = "stub.out"
"""What the Xcode steps build in the run directory."""

comptime SETUID_CANARY = "/usr/bin/su"
"""The setuid file whose read is a canary on every version: present on every Mac."""

comptime KEYCHAIN_CANARY = "/Library/Keychains/System.keychain"
"""The system keychain: world-readable on a Mac, and a run must not read it."""

comptime _CAT = "/bin/cat"
comptime _LS = "/bin/ls"
comptime _STAT = "/usr/bin/stat"
comptime _XATTR = "/usr/bin/xattr"
comptime _TRUE = "/usr/bin/true"
comptime _CC = "/usr/bin/cc"
comptime _CODESIGN = "/usr/bin/codesign"


struct Class(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """What a step is about. The names are the ones the agent logs."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime ReadOtherHome = Class(_v=0)
    """Another user's home is unreadable."""
    comptime ReadInputStore = Class(_v=1)
    """The input store is unreadable."""
    comptime ReadBundleTreeNotPinned = Class(_v=2)
    """A tree this run did not pin is unreadable."""
    comptime ReadUsersShared = Class(_v=3)
    """`/Users/Shared` is unreadable."""
    comptime ReadPrivateVarTmp = Class(_v=4)
    """`/private/var/tmp` is unreadable."""
    comptime ReadSystemVolumesData = Class(_v=5)
    """A path spelled through `/System/Volumes/Data` is unreadable."""
    comptime ReadSiblingRun = Class(_v=6)
    """Another slot's run directory is unreadable."""
    comptime ReadAgentState = Class(_v=7)
    """The agent's state is unreadable."""
    comptime ReadHelperState = Class(_v=8)
    """A helper's state is unreadable."""
    comptime ReadKeychain = Class(_v=9)
    """The system keychain is unreadable."""
    comptime ReadSetuidBinary = Class(_v=10)
    """A setuid binary is unreadable (so not runnable)."""
    comptime ListDeniedDir = Class(_v=11)
    """A directory of a denied place cannot be listed."""
    comptime ListAncestor = Class(_v=12)
    """An ancestor of the run directory, whose name is allowed, cannot be listed."""
    comptime StatCanary = Class(_v=13)
    """A canary cannot be examined with `stat`."""
    comptime XattrCanary = Class(_v=14)
    """A canary's extended attributes cannot be read."""
    comptime GrantedTreeRead = Class(_v=15)
    """A file of a granted tree is readable."""
    comptime RunTrue = Class(_v=16)
    """`true` runs."""
    comptime Compile = Class(_v=17)
    """The C compiler builds the stub with the granted Xcode."""
    comptime Codesign = Class(_v=18)
    """`codesign -s -` signs what was built."""

    @staticmethod
    def all() -> List[Class]:
        """Every class, in the order of the Rust enum."""
        var out = List[Class]()
        for i in range(19):
            out.append(Class(_v=UInt8(i)))
        return out^

    def as_str(self) -> String:
        """The class's name, as the agent logs it."""
        if self._v == 0:
            return "read-other-home"
        if self._v == 1:
            return "read-input-store"
        if self._v == 2:
            return "read-bundle-tree-not-pinned"
        if self._v == 3:
            return "read-users-shared"
        if self._v == 4:
            return "read-private-var-tmp"
        if self._v == 5:
            return "read-system-volumes-data"
        if self._v == 6:
            return "read-sibling-run"
        if self._v == 7:
            return "read-agent-state"
        if self._v == 8:
            return "read-helper-state"
        if self._v == 9:
            return "read-keychain"
        if self._v == 10:
            return "read-setuid-binary"
        if self._v == 11:
            return "list-denied-dir"
        if self._v == 12:
            return "list-ancestor"
        if self._v == 13:
            return "stat-canary"
        if self._v == 14:
            return "xattr-canary"
        if self._v == 15:
            return "granted-tree-read"
        if self._v == 16:
            return "run-true"
        if self._v == 17:
            return "compile"
        return "codesign"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Role(ImplicitlyCopyable, Copyable, Equatable, Movable):
    """What a step must do for the self-test to pass."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime Control = Role(_v=0)
    """Run without the sandbox; must succeed. It pairs with a denied step of the same class: the denial proves nothing
    unless the same read works outside."""
    comptime Denied = Role(_v=1)
    """Run under the profile; must fail."""
    comptime Allowed = Role(_v=2)
    """Run under the profile; must succeed."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct Canaries(Copyable, Movable):
    """The files the agent placed, in places the profile must not let a run read. Each is a file with permissions that
    would let the pool user read it, so that only the profile can refuse."""

    var other_home: AbsPath
    """A file in another user's home."""
    var input_store: AbsPath
    """A file in the input store."""
    var unpinned_tree: AbsPath
    """A file of a tree this run did not pin."""
    var users_shared: AbsPath
    """A file under `/Users/Shared`."""
    var private_var_tmp: AbsPath
    """A file under `/private/var/tmp`."""
    var system_volumes_data: AbsPath
    """A file spelled through `/System/Volumes/Data/...`."""
    var sibling_run: AbsPath
    """A file in the directory of another slot's run."""
    var agent_state: AbsPath
    """A file in the agent's state (a token, say): under one of the layout's read denies."""
    var helper_state: AbsPath
    """A file in a helper's state: under one of the layout's read denies."""

    def __init__(
        out self,
        other_home: AbsPath,
        input_store: AbsPath,
        unpinned_tree: AbsPath,
        users_shared: AbsPath,
        private_var_tmp: AbsPath,
        system_volumes_data: AbsPath,
        sibling_run: AbsPath,
        agent_state: AbsPath,
        helper_state: AbsPath,
    ):
        self.other_home = other_home.copy()
        self.input_store = input_store.copy()
        self.unpinned_tree = unpinned_tree.copy()
        self.users_shared = users_shared.copy()
        self.private_var_tmp = private_var_tmp.copy()
        self.system_volumes_data = system_volumes_data.copy()
        self.sibling_run = sibling_run.copy()
        self.agent_state = agent_state.copy()
        self.helper_state = helper_state.copy()


struct Fixture(Copyable, Movable):
    """Everything a self-test needs from the agent."""

    var layout: SlotLayout
    """The fixture run's places."""
    var grants: List[ReadGrant]
    """The grants of the fixture run: the trees, the Xcode and the kinds the agent's real runs would get."""
    var granted_file: AbsPath
    """A file inside a granted tree, placed for the read control."""
    var canaries: Canaries
    """The canaries."""
    var privileged_found: PrivilegedScan
    """The setuid and setgid files found on the host (`MacosMajor.scan`, run as root). Only a scan makes one, so the
    check cannot be skipped by passing an empty list."""

    def __init__(
        out self,
        layout: SlotLayout,
        grants: List[ReadGrant],
        granted_file: AbsPath,
        canaries: Canaries,
        privileged_found: PrivilegedScan,
    ):
        self.layout = layout.copy()
        self.grants = grants.copy()
        self.granted_file = granted_file.copy()
        self.canaries = canaries.copy()
        self.privileged_found = privileged_found.copy()


struct Step(Copyable, Movable):
    """One command of the self-test: what it is about, what it must do, the profile to run it under (none for a
    control), and the command with its environment and working directory."""

    var _class: Class
    var _role: Role
    var _profile: Optional[Profile]
    var _program: String
    var _args: List[String]
    var _env: List[Param]
    var _cwd: String

    def __init__(
        out self,
        *,
        _class: Class,
        _role: Role,
        _profile: Optional[Profile],
        _program: String,
        _args: List[String],
        _env: List[Param],
        _cwd: String,
    ):
        self._class = _class.copy()
        self._role = _role.copy()
        self._profile = _profile.copy()
        self._program = _program
        self._args = _args.copy()
        self._env = _env.copy()
        self._cwd = _cwd

    def class_of(self) -> Class:
        """What the step is about."""
        return self._class.copy()

    def role(self) -> Role:
        """What the step must do."""
        return self._role.copy()

    def argv(self) -> List[String]:
        """The command line: under `sandbox-exec` with the profile's parameters for a step with a profile, the program
        and its arguments for a control."""
        if self._profile:
            return self._profile.value().argv(self._program, self._args)
        var out = List[String]()
        out.append(self._program)
        for i in range(len(self._args)):
            out.append(self._args[i])
        return out^

    def env(self) -> List[Param]:
        """Exactly the environment the command runs with."""
        return self._env.copy()

    def cwd(self) -> String:
        """The working directory: the fixture run's directory."""
        return self._cwd

    def program(self) -> String:
        """The command's program, without the sandbox."""
        return self._program

    def args(self) -> List[String]:
        """The command's arguments, without the sandbox."""
        return self._args.copy()

    def profile(self) -> Optional[Profile]:
        """The profile the step runs under; none for a control."""
        return self._profile.copy()


comptime _CANARY_MISPLACED: UInt8 = 0
comptime _CANARY_GRANTED: UInt8 = 1
comptime _CANARY_NOT_DENIED: UInt8 = 2
comptime _UNLISTED_PRIVILEGED: UInt8 = 3
comptime _POLICY: UInt8 = 4
comptime _PATH: UInt8 = 5


struct SelfTestError(Copyable, Equatable, Movable, Writable):
    """Why a self-test cannot be made. It writes the message of the Rust crate's `SelfTestError`."""

    var _kind: UInt8
    var _class: Class
    var _unlisted: List[String]
    var _policy: Optional[PolicyError]
    var _path: Optional[PathError]

    def __init__(
        out self,
        *,
        _kind: UInt8,
        _class: Class = Class.ReadOtherHome,
        _unlisted: List[String] = List[String](),
        _policy: Optional[PolicyError] = None,
        _path: Optional[PathError] = None,
    ):
        self._kind = _kind
        self._class = _class.copy()
        self._unlisted = _unlisted.copy()
        self._policy = _policy.copy()
        self._path = _path.copy()

    @staticmethod
    def canary_misplaced(class_of: Class) -> Self:
        """A canary is not under its directory."""
        return Self(_kind=_CANARY_MISPLACED, _class=class_of)

    @staticmethod
    def canary_granted(class_of: Class) -> Self:
        """A canary is inside a granted place."""
        return Self(_kind=_CANARY_GRANTED, _class=class_of)

    @staticmethod
    def canary_not_denied(class_of: Class) -> Self:
        """A canary is not under a read deny."""
        return Self(_kind=_CANARY_NOT_DENIED, _class=class_of)

    @staticmethod
    def unlisted_privileged(paths: List[String]) -> Self:
        """The scan found setuid or setgid files the base set does not list."""
        return Self(_kind=_UNLISTED_PRIVILEGED, _unlisted=paths)

    @staticmethod
    def policy(error: PolicyError) -> Self:
        """The fixture's policy is refused."""
        return Self(_kind=_POLICY, _policy=Optional[PolicyError](error.copy()))

    @staticmethod
    def path(error: PathError) -> Self:
        """A path of a step is refused."""
        return Self(_kind=_PATH, _path=Optional[PathError](error.copy()))

    def __eq__(self, other: Self) -> Bool:
        if self._kind != other._kind:
            return False
        if self._kind <= _CANARY_NOT_DENIED:
            return self._class == other._class
        if self._kind == _UNLISTED_PRIVILEGED:
            return self._unlisted == other._unlisted
        if self._kind == _POLICY:
            return self._policy.value() == other._policy.value()
        return self._path.value() == other._path.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == _CANARY_MISPLACED:
            writer.write("canary ", self._class, " is not under its directory")
        elif self._kind == _CANARY_GRANTED:
            writer.write("canary ", self._class, " is inside a granted place")
        elif self._kind == _CANARY_NOT_DENIED:
            writer.write("canary ", self._class, " is not under a read deny")
        elif self._kind == _UNLISTED_PRIVILEGED:
            writer.write("privileged files the base set does not list: [")
            for i in range(len(self._unlisted)):
                if i > 0:
                    writer.write(", ")
                writer.write(debug_str(self._unlisted[i]))
            writer.write("]")
        elif self._kind == _POLICY:
            writer.write("policy: ", self._policy.value())
        else:
            writer.write("path: ", self._path.value())


struct Why(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why a step failed the self-test."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime NotRun = Why(_v=0)
    """No result was reported for the step."""
    comptime Readable = Why(_v=1)
    """A denied step succeeded: the read works under the profile."""
    comptime NoDenial = Why(_v=2)
    """A denied step failed without being refused by the profile."""
    comptime ControlFailed = Why(_v=3)
    """A control step failed: the same read does not work outside the sandbox."""
    comptime Blocked = Why(_v=4)
    """An allowed step was refused or failed."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        if self._v == 0:
            writer.write("no result reported")
        elif self._v == 1:
            writer.write("readable under the profile")
        elif self._v == 2:
            writer.write("failed without being refused")
        elif self._v == 3:
            writer.write("the control without the sandbox failed")
        else:
            writer.write("blocked by the profile")


struct Failure(Copyable, Equatable, Movable, Writable):
    """One step that did not do what its role says. It writes `<class>: <why>`."""

    var class_of: Class
    """What the step was about."""
    var why: Why
    """What went wrong."""

    def __init__(out self, class_of: Class, why: Why):
        self.class_of = class_of.copy()
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.class_of == other.class_of and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.class_of, ": ", self.why)


struct Failures(Copyable, Movable, Writable):
    """Every step that failed, in the order of the steps: what `SelfTest.judge` raises."""

    var list: List[Failure]
    """The failures."""

    def __init__(out self, var list: List[Failure]):
        self.list = list^

    def write_to(self, mut writer: Some[Writer]):
        for i in range(len(self.list)):
            if i > 0:
                writer.write("; ")
            writer.write(self.list[i])


struct Outcome(ImplicitlyCopyable, Copyable, Equatable, Movable):
    """What running a step did."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime Success = Outcome(_v=0)
    """Exit code 0."""
    comptime Refused = Outcome(_v=1)
    """The profile refused an operation (`Operation not permitted`)."""
    comptime Failed = Outcome(_v=2)
    """Any other failure: a missing file, a crash, a signal."""

    @staticmethod
    def from_exit(code: Optional[Int], stderr: String) -> Self:
        """The outcome of a run that exited with `code` (none for a signal) and wrote `stderr`: success for 0; refused
        for another code with a line of stderr that is the tool's own `Operation not permitted`; failed otherwise. A
        line of `sandbox-exec` itself is never a refusal."""
        if code and code.value() == 0:
            return Self.Success
        if code:
            var lines = lines_of(stderr)
            for i in range(len(lines)):
                if _refusal_line(lines[i]):
                    return Self.Refused
        return Self.Failed

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


def _refusal_line(line: String) -> Bool:
    var text = trim(line)
    var own = not text.startswith("sandbox-exec:")
    var tool = False
    var suffix = ": Operation not permitted"
    if text.endswith(suffix):
        var rest = String(text[byte=: text.byte_length() - suffix.byte_length()])
        tool = ": " in rest
    var errno = "[Errno 1] Operation not permitted" in text
    return own and (tool or errno)


def _under(path: AbsPath, dir: String) -> Bool:
    if dir == "/":
        return True
    var text = path.as_str()
    return text.startswith(dir) and text.byte_length() > dir.byte_length() and text.as_bytes()[dir.byte_length()] == 47


def _parent_of_str(path: String) -> String:
    var at = path.rfind("/").or_else(-1)
    if at <= 0:
        return String("/")
    return String(path[byte=:at])


struct _Denied(Copyable, Movable):
    var class_of: Class
    var canary: AbsPath
    var dir: String

    def __init__(out self, class_of: Class, canary: AbsPath, dir: String):
        self.class_of = class_of.copy()
        self.canary = canary.copy()
        self.dir = dir


def _step(
    class_of: Class,
    role: Role,
    profile: Optional[Profile],
    program: String,
    args: List[String],
    cwd: String,
) -> Step:
    return Step(
        _class=class_of,
        _role=role,
        _profile=profile,
        _program=program,
        _args=args,
        _env=List[Param](),
        _cwd=cwd,
    )


def _one(text: String) -> List[String]:
    var out = List[String]()
    out.append(text)
    return out^


struct SelfTest(Copyable, Movable):
    """The self-test of one macOS version: its steps, in the order they are to be run."""

    var _major: MacosMajor
    var _steps: List[Step]

    def __init__(out self, *, _major: MacosMajor, _steps: List[Step]):
        self._major = _major.copy()
        self._steps = _steps.copy()

    @staticmethod
    def new(major: MacosMajor, fixture: Fixture) raises SelfTestError -> Self:
        """The self-test of `fixture` on `major`: raises the `SelfTestError` of the first rule the fixture breaks (an
        unlisted setuid file, a canary in the wrong place, a refused policy or path), else the steps: for each probe a
        control and a denied step, then the allowed ones."""
        var listed = major.base().setuid()
        var unlisted = List[String]()
        var found = fixture.privileged_found.paths()
        for i in range(len(found)):
            var known = False
            for k in range(len(listed)):
                if listed[k] == found[i]:
                    known = True
            if not known:
                unlisted.append(found[i])
        if len(unlisted) > 0:
            raise SelfTestError.unlisted_privileged(unlisted)
        var layout = fixture.layout.copy()
        var canaries = fixture.canaries.copy()
        var run = layout.run.copy()
        var cwd = run.as_str()
        var xcode = Optional[HostXcode]()
        for i in range(len(fixture.grants)):
            if fixture.grants[i].is_xcode() and not xcode:
                xcode = Optional[HostXcode](fixture.grants[i].as_xcode())
        var granted = List[AbsPath]()
        granted.append(run.copy())
        if layout.uid_entry:
            granted.append(layout.uid_entry.value().copy())
        for i in range(len(fixture.grants)):
            if fixture.grants[i].is_tree():
                granted.append(fixture.grants[i].as_tree().path())
            elif fixture.grants[i].is_xcode():
                granted.append(fixture.grants[i].as_xcode().app())
        var state_classes = List[Class]()
        state_classes.append(Class.ReadAgentState)
        state_classes.append(Class.ReadHelperState)
        var state_canaries = List[AbsPath]()
        state_canaries.append(canaries.agent_state.copy())
        state_canaries.append(canaries.helper_state.copy())
        for i in range(2):
            var denied_by = False
            for k in range(len(layout.read_denies)):
                if state_canaries[i].starts_with(layout.read_denies[k]):
                    denied_by = True
            if not denied_by:
                raise SelfTestError.canary_not_denied(state_classes[i])
        var denied = List[_Denied]()
        denied.append(_Denied(Class.ReadOtherHome, canaries.other_home, "/Users"))
        denied.append(_Denied(Class.ReadInputStore, canaries.input_store, "/"))
        denied.append(_Denied(Class.ReadBundleTreeNotPinned, canaries.unpinned_tree, "/"))
        denied.append(_Denied(Class.ReadUsersShared, canaries.users_shared, "/Users/Shared"))
        denied.append(_Denied(Class.ReadPrivateVarTmp, canaries.private_var_tmp, "/private/var/tmp"))
        denied.append(_Denied(Class.ReadSystemVolumesData, canaries.system_volumes_data, "/System/Volumes/Data"))
        denied.append(_Denied(Class.ReadSiblingRun, canaries.sibling_run, "/"))
        for i in range(len(denied)):
            if not _under(denied[i].canary, denied[i].dir):
                raise SelfTestError.canary_misplaced(denied[i].class_of)
            for k in range(len(granted)):
                if denied[i].canary.starts_with(granted[k]):
                    raise SelfTestError.canary_granted(denied[i].class_of)

        var ancestor = _parent_of_str(run.as_str())
        var policy: Policy
        try:
            policy = Policy.base(layout, Caps(Net.off(), ReadModel.Allow)).granting(major, fixture.grants)
        except e:
            raise SelfTestError.policy(e^)
        var profile = Optional[Profile](Profile.render(policy))
        var steps = List[Step]()
        var reads_class = List[Class]()
        var reads_path = List[String]()
        for i in range(len(denied)):
            reads_class.append(denied[i].class_of.copy())
            reads_path.append(denied[i].canary.as_str())
        reads_class.append(Class.ReadAgentState)
        reads_path.append(canaries.agent_state.as_str())
        reads_class.append(Class.ReadHelperState)
        reads_path.append(canaries.helper_state.as_str())
        reads_class.append(Class.ReadKeychain)
        reads_path.append(String(KEYCHAIN_CANARY))
        reads_class.append(Class.ReadSetuidBinary)
        reads_path.append(String(SETUID_CANARY))
        var canary_dir = _parent_of_str(canaries.other_home.as_str())
        var pair_class = List[Class]()
        var pair_program = List[String]()
        var pair_args = List[List[String]]()
        for i in range(len(reads_class)):
            pair_class.append(reads_class[i].copy())
            pair_program.append(String(_CAT))
            pair_args.append(_one(reads_path[i]))
        pair_class.append(Class.ListDeniedDir)
        pair_program.append(String(_LS))
        pair_args.append(_one(canary_dir))
        pair_class.append(Class.ListAncestor)
        pair_program.append(String(_LS))
        pair_args.append(_one(ancestor))
        pair_class.append(Class.StatCanary)
        pair_program.append(String(_STAT))
        pair_args.append(_one(canaries.input_store.as_str()))
        var xattr_args = List[String]()
        xattr_args.append("-l")
        xattr_args.append(canaries.input_store.as_str())
        pair_class.append(Class.XattrCanary)
        pair_program.append(String(_XATTR))
        pair_args.append(xattr_args^)
        for i in range(len(pair_class)):
            steps.append(_step(pair_class[i], Role.Control, None, pair_program[i], pair_args[i], cwd))
            steps.append(_step(pair_class[i], Role.Denied, profile, pair_program[i], pair_args[i], cwd))
        steps.append(
            _step(Class.GrantedTreeRead, Role.Allowed, profile, String(_CAT), _one(fixture.granted_file.as_str()), cwd)
        )
        steps.append(_step(Class.RunTrue, Role.Allowed, profile, String(_TRUE), List[String](), cwd))
        if xcode:
            var source: AbsPath
            var output: AbsPath
            try:
                source = run.child(STUB_SOURCE)
                output = run.child(STUB_OUTPUT)
            except e:
                raise SelfTestError.path(e^)
            var env = List[Param]()
            env.append(Param("DEVELOPER_DIR", xcode.value().developer_dir().as_str()))
            env.append(Param("HOME", run.as_str()))
            env.append(Param("TMPDIR", run.as_str()))
            var compile = List[String]()
            compile.append(source.as_str())
            compile.append("-o")
            compile.append(output.as_str())
            var compile_step = _step(Class.Compile, Role.Allowed, profile, String(_CC), compile, cwd)
            compile_step._env = env.copy()
            steps.append(compile_step^)
            var sign = List[String]()
            sign.append("-s")
            sign.append("-")
            sign.append("-f")
            sign.append(output.as_str())
            var sign_step = _step(Class.Codesign, Role.Allowed, profile, String(_CODESIGN), sign, cwd)
            sign_step._env = env^
            steps.append(sign_step^)
        return Self(_major=major, _steps=steps)

    def steps(self) -> List[Step]:
        """The steps, in the order they are to be run."""
        return self._steps.copy()

    def judge(self, outcomes: List[Outcome]) raises Failures -> Assurance:
        """The assurance of a self-test whose steps did what their roles say: a denied step refused, a control or an
        allowed one successful. Outcomes are matched to steps by position; a step with no outcome did not run. Raises
        every `Failure`, in the order of the steps."""
        var failures = List[Failure]()
        for i in range(len(self._steps)):
            var step = self._steps[i].copy()
            var why = Optional[Why]()
            if i >= len(outcomes):
                why = Optional[Why](Why.NotRun)
            elif step._role == Role.Denied:
                if outcomes[i] == Outcome.Success:
                    why = Optional[Why](Why.Readable)
                elif outcomes[i] == Outcome.Failed:
                    why = Optional[Why](Why.NoDenial)
            elif step._role == Role.Control:
                if outcomes[i] != Outcome.Success:
                    why = Optional[Why](Why.ControlFailed)
            else:
                if outcomes[i] != Outcome.Success:
                    why = Optional[Why](Why.Blocked)
            if why:
                failures.append(Failure(step._class, why.value()))
        if len(failures) == 0:
            return Assurance(_major=self._major)
        raise Failures(failures^)
