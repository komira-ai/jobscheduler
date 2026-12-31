# =============================================================================
# testing.mojo: the fixtures and fakes the tests of this package share.
#
# Not part of the package's API: the places of the Rust crate's `tests/common/mod.rs` (the slot layout, the canaries, the
# fixture, the assurance), the layouts of its profile and job tests, a scripted `Ask` for the Xcode survey, and a scratch
# directory made with `mkdtemp` (the private directory the test runs in). Every test of the package imports from here.
# =============================================================================

from libc.at_calls import at_cwd, fchmodat, mkdirat, symlinkat
from std.pathlib import Path
from std.tempfile import mkdtemp
from js_bundle import DiffId, DottedVersion, ReadGrantKind, XcodeComponent

from ._fs import canonicalize, stat_of
from ._text import lines_of as _lines_of
from .allow import Assurance, MacosMajor
from .grant import PinnedTree, ReadGrant
from .net import Net, Ports
from .param import Param
from .path import AbsPath
from .policy import Caps, MountGrant, Policy, ReadModel, SlotLayout
from .profile import Profile
from .scan import PrivilegedScan
from .selftest import Canaries, Fixture, Outcome, Role, SelfTest
from .trees import MountTrees
from .xcode import Ask, HostXcode, Question, Reply, XCRUN

comptime STORE = "/Volumes/work/store"
"""The store the tests' trees are in."""
comptime MOUNT_ROOT = "/Volumes/store/fs"
"""The mount root of a job's trees."""
comptime TREE_A = "/Volumes/store/fs/mount-provider/aa/r1/0"
"""A tree below the mount root."""
comptime TREE_B = "/Volumes/store/fs/mount-provider/aa/r1/1"
"""Another tree below the mount root."""
comptime OUT = "/Volumes/work/out"
"""The directory of a read-write mount."""
comptime JOB = "/private/var/js-mac-job/jobs/j1"
"""A job's run directory."""
comptime VERSION_TEXT = "Xcode 15.4\nBuild version 15F31d\n"
"""What `xcodebuild -version` prints for the fixture Xcode."""

comptime FLOOR_TEXT = (
    "(deny mach-register)\n"
    "(deny ipc-posix-shm-write-create)\n"
    "(deny ipc-posix-sem-create)\n"
    '(allow ipc-posix-sem-create (ipc-posix-name-prefix "/mp-"))\n'
    "(deny job-creation)\n"
    "(deny lsopen)\n"
    '(deny file-read* file-write* (subpath "/private/var/protected/sfanalytics") (subpath'
    ' "/private/var/protected/trustd/private"))\n'
    '(deny mach-lookup (global-name-prefix "com.apple.CoreDevice."))\n'
    '(deny mach-lookup (global-name-prefix "com.apple.remoted"))\n'
    '(deny network-outbound (literal "/private/var/run/usbmuxd"))\n'
)
"""The last ten lines of every profile, written out here on its own."""


def strs(*items: String) -> List[String]:
    """The strings `items` as a list."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def u16s(*items: Int) -> List[UInt16]:
    """The numbers `items` as ports."""
    var out = List[UInt16]()
    for item in items:
        out.append(UInt16(item))
    return out^


def lines_of(text: String) -> List[String]:
    """The lines of `text`, as Rust's `str::lines` gives them."""
    return _lines_of(text)


def path(text: String) raises -> AbsPath:
    """The path `text`, which must be a good one."""
    return AbsPath.parse(text)


def ports(list: List[UInt16]) raises -> Ports:
    """The ports `list`, which must be a good list."""
    return Ports.new(list)


def count_of(text: String, needle: String) -> Int:
    """How many times `needle` is in `text`, not overlapping."""
    var count = 0
    var at = 0
    while True:
        var found = text.find(needle, at).or_else(-1)
        if found < 0:
            return count
        count += 1
        at = found + needle.byte_length()


def find_in(text: String, needle: String) -> Int:
    """The byte index of the first `needle` in `text`, or -1."""
    return text.find(needle).or_else(-1)


def rfind_in(text: String, needle: String) -> Int:
    """The byte index of the last `needle` in `text`, or -1."""
    return text.rfind(needle).or_else(-1)


def position_of(lines: List[String], line: String) -> Int:
    """The index of the first of `lines` that is `line`, or -1."""
    for i in range(len(lines)):
        if lines[i] == line:
            return i
    return -1


def golden(name: String) raises -> String:
    """The text of the golden file `name`, which BUCK stages under `golden/`."""
    return Path("golden/" + name).read_text()


def text_of(policy: Policy) raises -> String:
    """The profile text of `policy`."""
    return Profile.for_policy(policy).text()


def param_pairs(profile: Profile) -> List[String]:
    """The parameters of `profile` as `NAME=value` texts."""
    var out = List[String]()
    var params = profile.params()
    for i in range(len(params)):
        out.append(params[i].name + "=" + params[i].value)
    return out^


def layout() raises -> SlotLayout:
    """The slot layout of the profile tests: a run directory, a user-folder entry, one input and two read denies."""
    var inputs = List[AbsPath]()
    inputs.append(path("/Volumes/work/slot1/run/in"))
    var denies = List[AbsPath]()
    denies.append(path("/Volumes/work/state"))
    denies.append(path("/Library/Keychains/System.keychain"))
    return SlotLayout(
        path("/Volumes/work/slot1/run"),
        Optional[AbsPath](path("/private/var/folders/ab/cdef0123")),
        inputs^,
        denies^,
        List[MountGrant](),
        Optional[MountTrees](),
    )


def bare_layout() raises -> SlotLayout:
    """`layout()` without inputs and read denies."""
    var out = layout()
    out.inputs = List[AbsPath]()
    out.read_denies = List[AbsPath]()
    return out^


def mount(text: String, write: Bool, no_exec: Bool) raises -> MountGrant:
    """A mount grant of the path `text`."""
    return MountGrant(path(text), write, no_exec)


def mounted() raises -> SlotLayout:
    """`layout()` with a read-write mount and a read-only no-exec mount."""
    var out = layout()
    out.mounts.append(mount("/Volumes/data/out", True, False))
    out.mounts.append(mount("/Volumes/data/in", False, True))
    return out^


def many_paths(n: Int, stem: String) raises -> List[AbsPath]:
    """`n` distinct paths `/Volumes/<stem>/<i>`."""
    var out = List[AbsPath]()
    for i in range(n):
        out.append(path("/Volumes/" + stem + "/" + String(i)))
    return out^


def caps(net: Net) -> Caps:
    """Caps of the open read model at `net`."""
    return Caps(net, ReadModel.Open)


def allow_caps(net: Net) -> Caps:
    """Caps of the allow read model at `net`."""
    return Caps(net, ReadModel.Allow)


def job_trees(list: List[String]) raises -> MountTrees:
    """The trees `list` below `MOUNT_ROOT`."""
    var paths = List[AbsPath]()
    for i in range(len(list)):
        paths.append(path(list[i]))
    return MountTrees.new(path(MOUNT_ROOT), paths)


def rw_mount() raises -> MountGrant:
    """A read-write mount grant beside the store's mount."""
    return MountGrant(path(OUT), True, False)


def job(trees: Optional[MountTrees], mounts: List[MountGrant]) raises -> SlotLayout:
    """A job's layout: its folder is the one writable place, with no user-folder entry."""
    return SlotLayout(
        path(JOB), Optional[AbsPath](), List[AbsPath](), List[AbsPath](), mounts.copy(), trees.copy()
    )


def profile_of(layout: SlotLayout, net: Net) raises -> Profile:
    """The profile of `layout` under the open read model at `net`."""
    return Profile.for_policy(Policy.base(layout, caps(net)))


def FENCE() -> List[String]:
    """The places a runtime denies as the privacy fence, sorted."""
    return strs(
        "/Library/Application Support/com.apple.TCC",
        "/Library/Application Support/com.apple.TCC/TCC.db",
        "/Library/Preferences/com.apple.TimeMachine.plist",
        "/System/Volumes/Data/Library/Application Support/com.apple.TCC",
        "/System/Volumes/Data/Library/Application Support/com.apple.TCC/TCC.db",
        "/System/Volumes/Data/Library/Preferences/com.apple.TimeMachine.plist",
    )


def hostile() -> List[String]:
    """Paths that spell profile syntax: quotes, parentheses, a space, `=`, `;`, a backslash, a whole injected rule, and
    a parameter reference."""
    return strs(
        '/Volumes/a"b',
        "/Volumes/a)b",
        "/Volumes/a(b",
        "/Volumes/a b",
        "/Volumes/a=b",
        "/Volumes/a;b",
        "/Volumes/a\\b",
        '/Volumes/x"))(allow file-write* (subpath "/"))(("',
        "/Volumes/;(allow default)",
        '/Volumes/(param "RUN")',
    )


def diff_id(digit: String) raises -> DiffId:
    """The diff id of 64 times `digit`."""
    return DiffId.parse("sha256:" + digit * 64)


def diff_id_n(n: Int) raises -> DiffId:
    """A diff id for each `n`: `n` in 64 hex digits, left padded with zeros."""
    var digits = String("0123456789abcdef")
    var text = String()
    var rest = n
    for _ in range(64):
        var joined = String(digits[byte = rest % 16 : rest % 16 + 1]) + text
        text = joined^
        rest = rest // 16
    return DiffId.parse("sha256:" + text)


def tree(store: String, digit: String) raises -> PinnedTree:
    """The tree of the diff id of 64 times `digit` in `store`."""
    return PinnedTree.new(path(store), diff_id(digit))


def xcode_host(name: String) raises -> HostXcode:
    """A ready Xcode `name` in a fixed place, build `15F31d`, with `clang`, `swiftc` and `simctl`. The survey that makes
    one in the catalog is tested in test_xcode_survey.mojo; the tests of the profile need only the proof object."""
    var app = "/Volumes/work/xcodes/" + name
    var components = List[XcodeComponent]()
    components.append(XcodeComponent.Clang)
    components.append(XcodeComponent.Swift)
    components.append(XcodeComponent.Simctl)
    return HostXcode(
        build="15F31d",
        version=DottedVersion.parse("15.4"),
        app=path(app),
        developer_dir=path(app + "/Contents/Developer"),
        components=components,
    )


def two_tree_grants() raises -> List[ReadGrant]:
    """Two trees (out of order), an Xcode and kinds with repeats."""
    var out = List[ReadGrant]()
    out.append(ReadGrant.tree(tree(STORE, "b")))
    out.append(ReadGrant.tree(tree(STORE, "a")))
    out.append(ReadGrant.xcode(xcode_host("Xcode_15.4.app")))
    out.append(ReadGrant.kind(ReadGrantKind.SystemCerts))
    out.append(ReadGrant.kind(ReadGrantKind.SysctlInfo))
    out.append(ReadGrant.kind(ReadGrantKind.Timezone))
    out.append(ReadGrant.kind(ReadGrantKind.SystemCerts))
    return out^


def canaries() raises -> Canaries:
    """The canaries of the fixture run."""
    return Canaries(
        path("/Users/other/secret"),
        path("/Volumes/work/inputs/secret"),
        path("/Volumes/work/store/v1/objects/trees/ffff/secret"),
        path("/Users/Shared/secret"),
        path("/private/var/tmp/secret"),
        path("/System/Volumes/Data/Users/other/secret"),
        path("/Volumes/work/slot2/run/secret"),
        path("/Volumes/work/state/agent/token"),
        path("/Volumes/work/state/helper/db"),
    )


def fixture(grants: List[ReadGrant]) raises -> Fixture:
    """The fixture of a self-test with `grants`: no setuid file found."""
    return Fixture(
        layout(),
        grants,
        path("/Volumes/work/store/v1/objects/trees/aaaa/data"),
        canaries(),
        PrivilegedScan(_paths=List[String]()),
    )


def assurance_for(major: MacosMajor) raises -> Assurance:
    """The assurance of a self-test that went right on a host of `major`."""
    var test = SelfTest.new(major, fixture(List[ReadGrant]()))
    var steps = test.steps()
    var ran = List[Outcome]()
    for i in range(len(steps)):
        if steps[i].role() == Role.Denied:
            ran.append(Outcome.Refused)
        else:
            ran.append(Outcome.Success)
    return test.judge(ran)


def assurance() raises -> Assurance:
    """The assurance of a self-test that went right, for tests of what an assurance allows."""
    return assurance_for(MacosMajor.Macos14)


def fixture_answers(question: Question) -> Reply:
    """The answers of a fixture Xcode: every question is yes, `xcrun --find` prints a path inside the Xcode, and `metal`
    is not found."""
    var args = _joined(question.args)
    if args == "-version":
        return Reply.ok(VERSION_TEXT)
    if args == "--find metal":
        return Reply.refused("not found")
    if len(question.args) == 2 and question.args[0] == "--find":
        return Reply.ok(question.developer_dir.as_str() + "/usr/bin/" + question.args[1] + "\n")
    return Reply.ok("")


def _joined(args: List[String]) -> String:
    var out = String()
    for i in range(len(args)):
        if i > 0:
            out += " "
        out += args[i]
    return out^


def shown(question: Question) -> String:
    """What a question looks like in a log: the program's last component (`xcrun` for the shim) and the args."""
    var program = String("xcrun")
    if question.program != XCRUN:
        var at = question.program.rfind("/").or_else(-1)
        program = String(question.program[byte = at + 1 :])
    return program + " " + _joined(question.args)


struct Override(Copyable, Movable):
    """What a scripted `Ask` answers to the question with these args, for a developer directory holding `needle`."""

    var args: String
    """The question's args, joined by a space."""
    var needle: String
    """What the developer directory must hold (empty: any)."""
    var reply: Reply
    """The answer."""

    def __init__(out self, args: String, needle: String, reply: Reply):
        self.args = args
        self.needle = needle
        self.reply = reply.copy()


struct ScriptedAsk(Ask, Movable):
    """An `Ask` that answers as `fixture_answers` does, except for the overrides, and fails the question at
    `fail_index` (counted from 0, over every question it is asked) with `fail_reply`. It records what it was asked."""

    var overrides: List[Override]
    """The answers that differ."""
    var fail_index: Int
    """The question to fail, or -1."""
    var fail_reply: Reply
    """How the failed question answers."""
    var count: Int
    """The questions asked so far."""
    var log: List[String]
    """Each question as `shown` writes it."""
    var programs: List[String]
    """Each question's program."""
    var dirs: List[String]
    """Each question's developer directory."""
    var envs: List[List[Param]]
    """Each question's environment."""

    def __init__(out self):
        self.overrides = List[Override]()
        self.fail_index = -1
        self.fail_reply = Reply.ok("")
        self.count = 0
        self.log = List[String]()
        self.programs = List[String]()
        self.dirs = List[String]()
        self.envs = List[List[Param]]()

    def ask(mut self, question: Question) -> Reply:
        self.log.append(shown(question))
        self.programs.append(question.program)
        self.dirs.append(question.developer_dir.as_str())
        self.envs.append(question.env())
        var index = self.count
        self.count += 1
        if index == self.fail_index:
            return self.fail_reply.copy()
        var args = _joined(question.args)
        for i in range(len(self.overrides)):
            if self.overrides[i].args == args and self.overrides[i].needle in question.developer_dir.as_str():
                return self.overrides[i].reply.copy()
        return fixture_answers(question)


struct Scratch(Movable):
    """A directory of this test's own, made with `mkdtemp` in the private temporary directory of the test run. Its path
    is the real one."""

    var root: String

    def __init__(out self) raises:
        self.root = canonicalize(mkdtemp())

    def dir(self, relative: String) raises -> String:
        """Makes the directory `relative` (and the ones above it) with mode 0755, and answers its path."""
        var parts = relative.split("/")
        var at = self.root
        for i in range(len(parts)):
            if parts[i].byte_length() == 0:
                continue
            at = at + "/" + String(parts[i])
            _ = mkdirat(at_cwd(), at, 0o755)
            fchmodat(at_cwd(), at, 0o755)
        return self.root + "/" + relative

    def file(self, relative: String, content: String) raises -> String:
        """Makes the file `relative` (and the directories above it) holding `content`, and answers its path."""
        var at = relative.rfind("/").or_else(-1)
        if at > 0:
            _ = self.dir(String(relative[byte=:at]))
        var full = self.root + "/" + relative
        with open(full, "w") as f:
            f.write(content)
        return full

    def link(self, relative: String, target: String) raises:
        """Makes `relative` a symbolic link to `target`."""
        symlinkat(target, at_cwd(), self.root + "/" + relative)

    def mode(self, absolute: String, mode: Int) raises:
        """Sets the permission bits of `absolute` to `mode`, whatever the umask."""
        fchmodat(at_cwd(), absolute, mode)

    def abs(self, relative: String) raises -> AbsPath:
        """The path `relative` below the scratch directory, as a profile may name it."""
        return AbsPath.parse(self.root + "/" + relative)


def owner_of(path: String) raises -> UInt32:
    """The uid that owns `path`: the owner of the directories the tests make."""
    return stat_of(path).uid
