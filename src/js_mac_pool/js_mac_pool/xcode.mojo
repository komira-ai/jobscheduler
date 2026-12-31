# =============================================================================
# xcode.mojo: the Xcodes of this Mac and which of them can run a job.
#
# The port of crates/js-mac-pool/src/xcode.rs. The agent keeps its own catalog, built at start from
# `--xcode BUILD=PATH` flags (`XcodeFlag`); it never trusts a path from the executor. `Catalog.survey` asks every
# flagged Xcode, under that Xcode's own `DEVELOPER_DIR` and with its own `xcodebuild`, four questions in this order,
# and the first answer that is not a yes decides the `State`:
#
#   1. `xcodebuild -version` prints a build, and it is the build the flag names;
#   2. `xcodebuild -license check`;
#   3. `xcodebuild -checkFirstLaunchStatus`;
#   4. `xcrun --find clang`.
#
# Only a `State.Ready` Xcode is advertised or granted. A ready Xcode is then asked which of the other components its
# `xcrun` finds (`swiftc`, `metal`, `simctl`); a no only leaves that component out.
#
# This package is pure: the questions are put to an `Ask` the caller supplies, which runs the program with
# `DEVELOPER_DIR` set and a deadline of its own. The survey reads the file system only to resolve each app.
#
# What differs from the Rust crate:
#   - The caller's closure is the `Ask` trait (`def ask(mut self, question: Question) -> Reply`); `Reply` is one
#     struct for Rust's `Result<String, Unanswered>` (`Reply.ok`, `Reply.refused`, `Reply.no_answer`).
#   - `Question.args` is a `List[String]`; `Question.env()` is a list of `Param`.
#   - The owner of an app is a `UInt32` uid; `lstat` of the real path's ancestors gives the owner, mode and group.
#   - `HostXcode` has a keyword-only constructor, for the callers that make the proof object without a survey (the
#     tests of the profile). Mojo has no crate-private visibility.
# =============================================================================

from js_bundle import DottedVersion, XcodeComponent

from ._fs import IoError, canonicalize, stat_of
from ._text import debug_str, lines_of, split_ws, trim
from .bounds import MAX_LISTED
from .param import Param
from .path import AbsPath, PathError

comptime XCRUN = "/usr/bin/xcrun"
"""The program that answers `--find` questions: the shim, run under the Xcode's `DEVELOPER_DIR`."""

comptime REASON_BYTES = 500
"""At most this much of a failed question's answer is kept as the reason."""

comptime MAX_BUILD_BYTES = 32
"""The longest build a flag names, in bytes."""

comptime _ADMIN_GROUPS_WHEEL: UInt32 = 0
comptime _ADMIN_GROUPS_ADMIN: UInt32 = 80


struct FlagError(Copyable, Equatable, Movable, Writable):
    """Why a `--xcode` flag is refused. It writes the message of the Rust crate's `FlagError`."""

    var _kind: UInt8
    var _path: Optional[PathError]

    def __init__(out self, *, _kind: UInt8, _path: Optional[PathError] = None):
        self._kind = _kind
        self._path = _path.copy()

    @staticmethod
    def no_equals() -> Self:
        """There is no `=`."""
        return Self(_kind=0)

    @staticmethod
    def bad_build() -> Self:
        """The build is empty, too long, or not ASCII letters and digits."""
        return Self(_kind=1)

    @staticmethod
    def path(error: PathError) -> Self:
        """The path of the flag is not accepted."""
        return Self(_kind=2, _path=Optional[PathError](error.copy()))

    def __eq__(self, other: Self) -> Bool:
        if self._kind != other._kind:
            return False
        if Bool(self._path) and Bool(other._path):
            return self._path.value() == other._path.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == 0:
            writer.write("expected BUILD=PATH")
        elif self._kind == 1:
            writer.write("the build is not 1 to 32 ASCII letters and digits")
        else:
            writer.write("the path is not accepted: ", self._path.value())


def _plain_build(build: String) -> Bool:
    var bytes = build.as_bytes()
    for i in range(len(bytes)):
        var b = bytes[i]
        if not ((b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)):
            return False
    return True


struct XcodeFlag(Copyable, Equatable, Movable):
    """One `--xcode BUILD=PATH` flag: the build the operator says the Xcode at `PATH` is."""

    var _build: String
    var _app: AbsPath

    def __init__(out self, *, _build: String, _app: AbsPath):
        self._build = _build
        self._app = _app.copy()

    @staticmethod
    def parse(text: String) raises FlagError -> Self:
        """Parses `BUILD=PATH`; `PATH` is the `Xcode.app` directory and may hold `=`. The first rule the text breaks
        is the error."""
        var at = text.find("=").or_else(-1)
        if at < 0:
            raise FlagError.no_equals()
        var build = String(text[byte=:at])
        var path = String(text[byte = at + 1 :])
        if build.byte_length() == 0 or build.byte_length() > MAX_BUILD_BYTES or not _plain_build(build):
            raise FlagError.bad_build()
        try:
            return Self(_build=build, _app=AbsPath.parse(path))
        except e:
            raise FlagError.path(e^)

    def build(self) -> String:
        """The build the flag names."""
        return self._build

    def app(self) -> AbsPath:
        """The app directory as flagged (it may be a link; the survey resolves it)."""
        return self._app.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._build == other._build and self._app == other._app

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct State(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Whether a flagged Xcode can run jobs, and if not, which check it failed first."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime Ready = State(_v=0)
    """It answered every question; its build is advertised."""
    comptime LicenseNotAccepted = State(_v=1)
    """`xcodebuild -license check` was refused."""
    comptime FirstLaunchNotRun = State(_v=2)
    """`xcodebuild -checkFirstLaunchStatus` was refused."""
    comptime Failed = State(_v=3)
    """Anything else: the app does not resolve, no build or version, a build that is not the flagged one, no
    compiler, a question that could not be run."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        if self._v == 0:
            writer.write("Ready")
        elif self._v == 1:
            writer.write("LicenseNotAccepted")
        elif self._v == 2:
            writer.write("FirstLaunchNotRun")
        else:
            writer.write("Failed")


struct Question(Copyable, Movable):
    """A question for the caller to run."""

    var program: String
    """The absolute program: the Xcode's own `xcodebuild`, or `XCRUN`."""
    var args: List[String]
    """Its arguments."""
    var developer_dir: AbsPath
    """The `DEVELOPER_DIR` to run it with: the app's real path joined with `Contents/Developer`."""

    def __init__(out self, var program: String, var args: List[String], developer_dir: AbsPath):
        self.program = program^
        self.args = args^
        self.developer_dir = developer_dir.copy()

    def env(self) -> List[Param]:
        """The whole environment to run the program with: `DEVELOPER_DIR` only."""
        var out = List[Param]()
        out.append(Param("DEVELOPER_DIR", self.developer_dir.as_str()))
        return out^


comptime _REPLY_OK: UInt8 = 0
comptime _REPLY_REFUSED: UInt8 = 1
comptime _REPLY_NO_ANSWER: UInt8 = 2


struct Reply(Copyable, Equatable, Movable):
    """What a question answers: its stdout when it exited 0 (`ok`), the stderr of a non-zero exit (`refused`), or the
    reason it could not be run or did not answer in time (`no_answer`). The port of Rust's
    `Result<String, Unanswered>`."""

    var _kind: UInt8
    var text: String
    """The stdout of an `ok` reply, or the reason of the other two."""

    def __init__(out self, *, _kind: UInt8, text: String):
        self._kind = _kind
        self.text = text

    @staticmethod
    def ok(text: String) -> Self:
        """It ran and exited 0; `text` is its stdout."""
        return Self(_kind=_REPLY_OK, text=text)

    @staticmethod
    def refused(text: String) -> Self:
        """It ran and exited non-zero: the answer is no. `text` is its stderr."""
        return Self(_kind=_REPLY_REFUSED, text=text)

    @staticmethod
    def no_answer(text: String) -> Self:
        """It could not be run or did not answer in time. `text` says why."""
        return Self(_kind=_REPLY_NO_ANSWER, text=text)

    def is_ok(self) -> Bool:
        """Whether the question was answered yes."""
        return self._kind == _REPLY_OK

    def is_refused(self) -> Bool:
        """Whether the question was answered no."""
        return self._kind == _REPLY_REFUSED

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait Ask:
    """What puts a `Question` to a program: runs it with `DEVELOPER_DIR` set and a deadline of its own."""

    def ask(mut self, question: Question) -> Reply:
        """The answer of `question`."""
        ...


struct HostXcode(Copyable, Equatable, Movable):
    """A ready Xcode the profile may grant: the proof object of `ReadGrant.xcode`. A `Catalog` makes one from a survey;
    `HostXcode(...)` makes one from its facts, for the callers that did not survey."""

    var _build: String
    var _version: DottedVersion
    var _app: AbsPath
    var _developer_dir: AbsPath
    var _components: List[XcodeComponent]

    def __init__(
        out self,
        *,
        build: String,
        version: DottedVersion,
        app: AbsPath,
        developer_dir: AbsPath,
        components: List[XcodeComponent],
    ):
        self._build = build
        self._version = version
        self._app = app.copy()
        self._developer_dir = developer_dir.copy()
        self._components = components.copy()

    def build(self) -> String:
        """The build."""
        return self._build

    def version(self) -> DottedVersion:
        """The version."""
        return self._version

    def app(self) -> AbsPath:
        """The app's real path."""
        return self._app.copy()

    def developer_dir(self) -> AbsPath:
        """`DEVELOPER_DIR` for a job that runs on this Xcode."""
        return self._developer_dir.copy()

    def components(self) -> List[XcodeComponent]:
        """The components its `xcrun` finds, `clang` always, sorted."""
        return self._components.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self._build == other._build
            and self._version == other._version
            and self._app == other._app
            and self._developer_dir == other._developer_dir
            and self._components == other._components
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Xcode(Copyable, Movable):
    """One flagged Xcode as the survey found it."""

    var flag: XcodeFlag
    """The flag it came from."""
    var state: State
    """Whether it can run jobs."""
    var reason: String
    """Why not: the question that failed and its answer, cut to `REASON_BYTES`. Empty when ready."""
    var host: Optional[HostXcode]
    """What a profile may grant; present exactly when the Xcode is `State.Ready`."""

    def __init__(out self, var flag: XcodeFlag, state: State, var reason: String, var host: Optional[HostXcode]):
        self.flag = flag^
        self.state = state.copy()
        self.reason = reason^
        self.host = host^


struct CatalogError(Copyable, Equatable, Movable, Writable):
    """Why a catalog is refused. It writes the message of the Rust crate's `CatalogError`."""

    var _kind: UInt8
    var _build: String

    def __init__(out self, *, _kind: UInt8, _build: String = String()):
        self._kind = _kind
        self._build = _build

    @staticmethod
    def duplicate_build(build: String) -> Self:
        """Two flags name the same build."""
        return Self(_kind=0, _build=build)

    @staticmethod
    def too_many() -> Self:
        """More flags than `MAX_LISTED`."""
        return Self(_kind=1)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind and self._build == other._build

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == 0:
            writer.write("build ", self._build, " is flagged twice")
        else:
            writer.write("too many --xcode flags")


struct _Outcome(Movable):
    var state: State
    var why: String
    var host: Optional[HostXcode]

    def __init__(out self, var state: State, var why: String, var host: Optional[HostXcode]):
        self.state = state^
        self.why = why^
        self.host = host^


def _args(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _inside(found: String, developer_dir: AbsPath) -> Bool:
    """Whether `found` (what `xcrun --find` printed) names a file inside `developer_dir`."""
    var text = trim(found)
    var dir = developer_dir.as_str()
    if not text.startswith(dir):
        return False
    return text.byte_length() > dir.byte_length() and text.as_bytes()[dir.byte_length()] == 47


def _trusted(uid: UInt32, gid: UInt32, mode: Int, owner: UInt32) -> Bool:
    """Owned by `owner` or root, not writable by others, group-writable only by an administrators' group."""
    var owned = uid == owner or uid == 0
    var others = (mode & 0o002) == 0
    var group = (mode & 0o020) == 0 or gid == _ADMIN_GROUPS_WHEEL or gid == _ADMIN_GROUPS_ADMIN
    return owned and others and group


struct _Why(Copyable, Movable, Writable):
    var text: String

    def __init__(out self, text: String):
        self.text = text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct _Resolved(Movable):
    var app: AbsPath
    var developer_dir: AbsPath

    def __init__(out self, app: AbsPath, developer_dir: AbsPath):
        self.app = app.copy()
        self.developer_dir = developer_dir.copy()


def _resolve(app: AbsPath, owner: UInt32) raises _Why -> _Resolved:
    """The real path of `app` and its `DEVELOPER_DIR`, once nobody but `owner` or root can change the app or a
    directory above it. The error is the reason text."""
    var real = String()
    try:
        real = canonicalize(app.as_str())
    except e:
        raise _Why(e.text + ": " + app.as_str())
    var dir = real
    while True:
        var trusted = False
        try:
            var found = stat_of(dir)
            trusted = _trusted(found.uid, found.gid, found.mode, owner)
        except:
            trusted = False
        if not trusted:
            raise _Why(dir + " is not owned by uid " + String(owner) + " or root, or others can write it")
        if dir == "/":
            break
        var at = dir.rfind("/").or_else(-1)
        if at <= 0:
            dir = String("/")
        else:
            var parent = String(dir[byte=:at])
            dir = parent^
    var developer = real + "/Contents/Developer"
    try:
        var real_path = AbsPath.parse(real)
        var developer_path = AbsPath.parse(developer)
        return _Resolved(real_path, developer_path)
    except e:
        raise _Why(String(e) + ": " + app.as_str())


def _build_of(shown: String) -> Optional[String]:
    """The build in `xcodebuild -version` output (`Build version 16C5032a`), if any."""
    var lines = lines_of(shown)
    for i in range(len(lines)):
        var line = trim(lines[i])
        if line.startswith("Build version "):
            var build = trim(String(line[byte=14:]))
            if len(split_ws(build)) > 1 or build.byte_length() == 0:
                return None
            return Optional[String](build^)
    return None


def _version_of(shown: String) -> Optional[DottedVersion]:
    """The version in `xcodebuild -version` output (`Xcode 16.2`), if any."""
    var lines = lines_of(shown)
    for i in range(len(lines)):
        var line = trim(lines[i])
        if line.startswith("Xcode "):
            var words = split_ws(String(line[byte=6:]))
            try:
                return Optional[DottedVersion](DottedVersion.parse(words[0]))
            except:
                return None
    return None


def _cut(text: String) -> String:
    """`text` trimmed, or its first `REASON_BYTES` bytes (backed off to a character boundary)."""
    var trimmed = trim(text)
    var bytes = trimmed.as_bytes()
    var end = len(bytes)
    if end > REASON_BYTES:
        end = REASON_BYTES
        while end > 0 and (bytes[end] & 0xC0) == 0x80:
            end -= 1
    return String(unsafe_from_utf8=bytes[:end])


def _ask_all[A: Ask](flag: XcodeFlag, owner: UInt32, mut ask: A) -> _Outcome:
    var resolved: _Resolved
    try:
        resolved = _resolve(flag._app, owner)
    except why:
        return _Outcome(State.Failed, why.text, None)
    var xcodebuild = resolved.developer_dir.as_str() + "/usr/bin/xcodebuild"
    var asked = List[List[String]]()
    asked.append(_args("-version"))
    asked.append(_args("-license", "check"))
    asked.append(_args("-checkFirstLaunchStatus"))
    asked.append(_args("--find", "clang"))
    var refused = List[State]()
    refused.append(State.Failed)
    refused.append(State.LicenseNotAccepted)
    refused.append(State.FirstLaunchNotRun)
    refused.append(State.Failed)
    var answers = List[String]()
    for i in range(4):
        var program = xcodebuild if i < 3 else String(XCRUN)
        var reply = ask.ask(Question(program, asked[i].copy(), resolved.developer_dir))
        if reply.is_ok():
            answers.append(reply.text)
        elif reply.is_refused():
            return _Outcome(refused[i].copy(), reply.text, None)
        else:
            return _Outcome(State.Failed, reply.text, None)
    var clang = answers[3]
    if not _inside(clang, resolved.developer_dir):
        return _Outcome(State.Failed, "xcrun --find clang printed " + debug_str(trim(clang)) + ", outside the Xcode", None)
    var shown = answers[0]
    var build_found = _build_of(shown)
    if not build_found:
        return _Outcome(State.Failed, "no build in xcodebuild -version: " + debug_str(trim(shown)), None)
    var version_found = _version_of(shown)
    if not version_found:
        return _Outcome(State.Failed, "no version in xcodebuild -version: " + debug_str(trim(shown)), None)
    var build = build_found.value()
    if build != flag._build:
        return _Outcome(State.Failed, "flagged as build " + flag._build + ", but xcodebuild says " + build, None)
    var components = List[XcodeComponent]()
    components.append(XcodeComponent.Clang)
    var optional = List[XcodeComponent]()
    optional.append(XcodeComponent.Swift)
    optional.append(XcodeComponent.Metal)
    optional.append(XcodeComponent.Simctl)
    var tools = List[String]()
    tools.append("swiftc")
    tools.append("metal")
    tools.append("simctl")
    for i in range(3):
        var reply = ask.ask(Question(String(XCRUN), _args("--find", tools[i]), resolved.developer_dir))
        if reply.is_ok() and _inside(reply.text, resolved.developer_dir):
            components.append(optional[i])
    var host = HostXcode(
        build=build,
        version=version_found.value(),
        app=resolved.app,
        developer_dir=resolved.developer_dir,
        components=components,
    )
    return _Outcome(State.Ready, String(), Optional[HostXcode](host^))


struct Catalog(Copyable, Movable):
    """The surveyed Xcodes of the agent."""

    var _xcodes: List[Xcode]

    def __init__(out self, *, _xcodes: List[Xcode]):
        self._xcodes = _xcodes.copy()

    @staticmethod
    def survey[
        A: Ask
    ](flags: List[XcodeFlag], owner: UInt32, mut ask: A) raises CatalogError -> Self:
        """Asks every flagged Xcode, in the order of the flags. `owner` is the uid that must own the app and its
        directories (0 for the agent). An Xcode that fails a question is in the catalog, not ready.

        Raises `CatalogError` for more than `MAX_LISTED` flags or one build flagged twice."""
        if len(flags) > MAX_LISTED:
            raise CatalogError.too_many()
        var seen = List[String]()
        for i in range(len(flags)):
            for k in range(len(seen)):
                if seen[k] == flags[i]._build:
                    raise CatalogError.duplicate_build(flags[i]._build)
            seen.append(flags[i]._build)
        var xcodes = List[Xcode]()
        for i in range(len(flags)):
            var outcome = _ask_all(flags[i], owner, ask)
            if outcome.host:
                xcodes.append(Xcode(flags[i].copy(), State.Ready, String(), outcome.host.copy()))
            else:
                xcodes.append(Xcode(flags[i].copy(), outcome.state, _cut(outcome.why), None))
        return Self(_xcodes=xcodes)

    def all(self) -> List[Xcode]:
        """Every flagged Xcode, ready or not, in the order of the flags."""
        return self._xcodes.copy()

    def advertised(self) -> List[String]:
        """The builds of the ready Xcodes, in the order of the flags."""
        var out = List[String]()
        for i in range(len(self._xcodes)):
            if self._xcodes[i].host:
                out.append(self._xcodes[i].host.value().build())
        return out^

    def host(self, build: String) -> Optional[HostXcode]:
        """The ready Xcode of `build` (the flagged build), if there is one."""
        for i in range(len(self._xcodes)):
            if self._xcodes[i].host and self._xcodes[i].host.value().build() == build:
                return self._xcodes[i].host.copy()
        return None
