# =============================================================================
# allow.mojo: the allow-list read model: the base set of each macOS version, the grants a policy of that model
# holds, the read section of its profile, and the assurance a passing self-test gives.
#
# The port of crates/js-mac-pool/src/seatbelt/allow.rs (and `AllowGrants` of policy.rs and `Assurance` of
# selftest.rs, which live here so `policy` and `selftest` need not import each other).
#
# What differs from the Rust crate:
#   - `MacosMajor` is a struct with a constant for each version (`MacosMajor.Macos14`) and compares by its major.
#   - The base sets are built by `base()` into a `BaseSet` each time (Rust holds them in statics); they are values.
#   - `scan()` is `scan_roots()`, the directories to walk, and `scan_privileged` of them: a test that does not want to
#     walk the host's `/usr` calls `scan_roots` alone.
#   - `Assurance` is made by `selftest.judge` through `Assurance(_major=...)`.
#
# The comments on each base set are the Rust crate's: where a set came from and what each line is for.
# =============================================================================

from js_bundle import ReadGrantKind

from ._text import debug_str, parse_unsigned, split_on, trim
from .grant import Match, MatchRule, PinnedTree, ReadGrant, kind_rules, xcode_support
from .param import Param
from .path import AbsPath
from .policy_error import PolicyError, bounded
from .scan import PrivilegedScan, scan_privileged
from .xcode import HostXcode


struct MacosMajor(ImplicitlyCopyable, Copyable, Comparable, Equatable, Movable, Writable):
    """A macOS major version that has a base set. The agent's duties around it: a host whose version has no value here
    refuses the allow model (`from_product_version` raises `NoBaseSet`; never default to the newest known version), and
    an `Assurance` is made again at every start and after every OS update, never kept across them."""

    var _v: UInt32

    def __init__(out self, *, _v: UInt32):
        self._v = _v

    comptime Macos14 = MacosMajor(_v=14)
    """macOS 14 (Sonoma)."""
    comptime Macos15 = MacosMajor(_v=15)
    """macOS 15 (Sequoia)."""
    comptime Macos26 = MacosMajor(_v=26)
    """macOS 26."""
    comptime Macos27 = MacosMajor(_v=27)
    """macOS 27."""

    @staticmethod
    def all() -> List[MacosMajor]:
        """Every version that has a base set, oldest first."""
        var out = List[MacosMajor]()
        out.append(MacosMajor.Macos14)
        out.append(MacosMajor.Macos15)
        out.append(MacosMajor.Macos26)
        out.append(MacosMajor.Macos27)
        return out^

    @staticmethod
    def from_major(major: UInt32) -> Optional[MacosMajor]:
        """The version with major number `major`, if it has a base set."""
        var all = Self.all()
        for i in range(len(all)):
            if all[i]._v == major:
                return Optional[MacosMajor](all[i].copy())
        return None

    @staticmethod
    def from_product_version(text: String) raises NoBaseSet -> Self:
        """The version of a `sw_vers -productVersion` text (`14.5`, `15.8.2`, `26.7.2`, `27.0.1`). Raises `NoBaseSet`,
        naming the text, when its major version has no base set or the text is not a version."""
        var version = trim(text)
        var major = parse_unsigned(split_on(version, 46)[0], UInt64(4294967295))
        if major:
            var found = Self.from_major(UInt32(major.value()))
            if found:
                return found.value().copy()
        raise NoBaseSet.of(version)

    def major(self) -> UInt32:
        """The major number."""
        return self._v

    def scan_roots(self) -> List[String]:
        """The directories the base set grants as subpaths: where the scan for setuid and setgid files looks."""
        var roots = List[String]()
        var reads = self.base().reads()
        for i in range(len(reads)):
            if reads[i].how == Match.Subpath:
                roots.append(reads[i].path)
        return roots^

    def scan(self) -> PrivilegedScan:
        """The setuid and setgid files of this host under the directories the base set grants. Run at start and put in
        the fixture of the self-test; a file it finds that `BaseSet.setuid` does not list refuses the allow model. The
        agent runs it as root: a directory it cannot read is skipped silently."""
        return scan_privileged(self.scan_roots())

    def base(self) -> BaseSet:
        """The base set of this version."""
        if self._v == 14:
            return _base_14()
        if self._v == 15:
            return _base_15()
        if self._v == 26:
            return _base_26()
        return _base_27()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write("macOS ", self._v)


struct NoBaseSet(Copyable, Equatable, Movable, Writable):
    """A host's macOS version has no base set, so the allow read model is refused on that host. Its text names the
    version and the versions that have a set."""

    var _version: String
    var _known: String

    def __init__(out self, *, _version: String, _known: String):
        self._version = _version
        self._known = _known

    @staticmethod
    def of(version: String) -> Self:
        """The refusal for `version`, which is already trimmed."""
        var known = String()
        var all = MacosMajor.all()
        for i in range(len(all)):
            if i > 0:
                known += ", "
            known += String(all[i].major())
        return Self(_version=version, _known=known)

    def __eq__(self, other: Self) -> Bool:
        return self._version == other._version and self._known == other._known

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "macOS ",
            debug_str(self._version),
            " has no Seatbelt base set (there are sets for macOS ",
            self._known,
            "): the allow read model is refused on this host",
        )


struct BaseSet(Copyable, Movable):
    """What every run of the allow-list model may read, and the setuid files it may not."""

    var _names: List[String]
    var _reads: List[MatchRule]
    var _setuid: List[String]

    def __init__(out self, *, var _names: List[String], var _reads: List[MatchRule], var _setuid: List[String]):
        self._names = _names^
        self._reads = _reads^
        self._setuid = _setuid^

    def names(self) -> List[String]:
        """The names (file metadata only, not content) of the links at the root and the directories above the base
        set: a path spelled through `/var` or `/etc` is resolved by looking at the link, and a tool that is refused that
        gets `EPERM` for a file it may write."""
        return self._names.copy()

    def reads(self) -> List[MatchRule]:
        """The reads: the system directories a process needs to start and link, and the few device files."""
        return self._reads.copy()

    def setuid(self) -> List[String]:
        """The setuid files of the version's image, denied by literal after the grants: reads gate `exec`, and a pool
        user must not be able to run `sudo` or `su`."""
        return self._setuid.copy()


# `(literal "/")` is a data read, not only a name: the hosted runner showed every sandboxed step, `true` included,
# refused when it was metadata only (the kernel reads `/` to resolve paths). The root's entry names are therefore
# listable under this model; nothing below them is. The macOS 14 set.
def _base_14() -> BaseSet:
    var names = List[String]()
    names.append("/System")
    names.append("/etc")
    names.append("/tmp")
    names.append("/usr")
    names.append("/var")
    var reads = List[MatchRule]()
    reads.append(MatchRule(Match.Literal, "/"))
    reads.append(MatchRule(Match.Subpath, "/System/Library"))
    reads.append(MatchRule(Match.Subpath, "/System/Cryptexes"))
    reads.append(MatchRule(Match.Subpath, "/System/Volumes/Preboot/Cryptexes"))
    reads.append(MatchRule(Match.Subpath, "/usr/lib"))
    reads.append(MatchRule(Match.Subpath, "/usr/bin"))
    reads.append(MatchRule(Match.Subpath, "/usr/sbin"))
    reads.append(MatchRule(Match.Subpath, "/usr/libexec"))
    reads.append(MatchRule(Match.Subpath, "/usr/share"))
    reads.append(MatchRule(Match.Subpath, "/bin"))
    reads.append(MatchRule(Match.Subpath, "/sbin"))
    reads.append(MatchRule(Match.Subpath, "/private/var/db/dyld"))
    reads.append(MatchRule(Match.Subpath, "/private/var/db/timezone"))
    reads.append(MatchRule(Match.Literal, "/private/var/select/sh"))
    reads.append(MatchRule(Match.Literal, "/dev/null"))
    reads.append(MatchRule(Match.Literal, "/dev/zero"))
    reads.append(MatchRule(Match.Literal, "/dev/random"))
    reads.append(MatchRule(Match.Literal, "/dev/urandom"))
    reads.append(MatchRule(Match.Literal, "/dev/tty"))
    var setuid = List[String]()
    setuid.append("/System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/MacOS/ARDAgent")
    setuid.append("/bin/ps")
    setuid.append("/sbin/ping")
    setuid.append("/usr/bin/at")
    setuid.append("/usr/bin/atq")
    setuid.append("/usr/bin/atrm")
    setuid.append("/usr/bin/batch")
    setuid.append("/usr/bin/crontab")
    setuid.append("/usr/bin/login")
    setuid.append("/usr/bin/newgrp")
    setuid.append("/usr/bin/quota")
    setuid.append("/usr/bin/su")
    setuid.append("/usr/bin/sudo")
    setuid.append("/usr/bin/top")
    setuid.append("/usr/bin/write")
    setuid.append("/usr/libexec/authopen")
    setuid.append("/usr/libexec/security_authtrampoline")
    setuid.append("/usr/sbin/postdrop")
    setuid.append("/usr/sbin/postqueue")
    setuid.append("/usr/sbin/traceroute")
    setuid.append("/usr/sbin/traceroute6")
    return BaseSet(_names=names^, _reads=reads^, _setuid=setuid^)


def _base_15() -> BaseSet:
    var names = List[String]()
    names.append("/etc")
    names.append("/usr")
    names.append("/var")
    var reads = List[MatchRule]()
    reads.append(MatchRule(Match.Literal, "/"))
    reads.append(MatchRule(Match.Subpath, "/System/Library"))
    reads.append(MatchRule(Match.Subpath, "/System/Volumes/Preboot/Cryptexes"))
    reads.append(MatchRule(Match.Subpath, "/usr/lib"))
    reads.append(MatchRule(Match.Subpath, "/usr/bin"))
    reads.append(MatchRule(Match.Subpath, "/usr/share"))
    reads.append(MatchRule(Match.Subpath, "/bin"))
    reads.append(MatchRule(Match.Subpath, "/private/var/db/timezone"))
    reads.append(MatchRule(Match.Literal, "/dev/null"))
    reads.append(MatchRule(Match.Literal, "/dev/zero"))
    reads.append(MatchRule(Match.Literal, "/dev/random"))
    reads.append(MatchRule(Match.Literal, "/dev/urandom"))
    reads.append(MatchRule(Match.Literal, "/dev/tty"))
    var setuid = List[String]()
    setuid.append("/System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/MacOS/ARDAgent")
    setuid.append("/bin/ps")
    setuid.append("/usr/bin/at")
    setuid.append("/usr/bin/atq")
    setuid.append("/usr/bin/atrm")
    setuid.append("/usr/bin/batch")
    setuid.append("/usr/bin/crontab")
    setuid.append("/usr/bin/login")
    setuid.append("/usr/bin/newgrp")
    setuid.append("/usr/bin/quota")
    setuid.append("/usr/bin/su")
    setuid.append("/usr/bin/sudo")
    setuid.append("/usr/bin/top")
    setuid.append("/usr/bin/write")
    return BaseSet(_names=names^, _reads=reads^, _setuid=setuid^)


def _base_26() -> BaseSet:
    var names = List[String]()
    names.append("/usr")
    names.append("/var")
    var reads = List[MatchRule]()
    reads.append(MatchRule(Match.Literal, "/"))
    reads.append(MatchRule(Match.Subpath, "/System/Library"))
    reads.append(MatchRule(Match.Subpath, "/System/Volumes/Preboot/Cryptexes"))
    reads.append(MatchRule(Match.Subpath, "/usr/lib"))
    reads.append(MatchRule(Match.Subpath, "/usr/bin"))
    reads.append(MatchRule(Match.Subpath, "/usr/share"))
    reads.append(MatchRule(Match.Subpath, "/bin"))
    reads.append(MatchRule(Match.Subpath, "/private/var/db/timezone"))
    reads.append(MatchRule(Match.Literal, "/dev/null"))
    reads.append(MatchRule(Match.Literal, "/dev/tty"))
    var setuid = List[String]()
    setuid.append("/System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/MacOS/ARDAgent")
    setuid.append("/bin/ps")
    setuid.append("/usr/bin/at")
    setuid.append("/usr/bin/atq")
    setuid.append("/usr/bin/atrm")
    setuid.append("/usr/bin/batch")
    setuid.append("/usr/bin/crontab")
    setuid.append("/usr/bin/login")
    setuid.append("/usr/bin/newgrp")
    setuid.append("/usr/bin/quota")
    setuid.append("/usr/bin/su")
    setuid.append("/usr/bin/sudo")
    setuid.append("/usr/bin/top")
    setuid.append("/usr/bin/write")
    return BaseSet(_names=names^, _reads=reads^, _setuid=setuid^)


def _base_27() -> BaseSet:
    var names = List[String]()
    names.append("/usr")
    names.append("/var")
    var reads = List[MatchRule]()
    reads.append(MatchRule(Match.Literal, "/"))
    reads.append(MatchRule(Match.Subpath, "/System/Library"))
    reads.append(MatchRule(Match.Subpath, "/System/Volumes/Preboot/Cryptexes"))
    reads.append(MatchRule(Match.Subpath, "/usr/lib"))
    reads.append(MatchRule(Match.Subpath, "/usr/bin"))
    reads.append(MatchRule(Match.Subpath, "/usr/share"))
    reads.append(MatchRule(Match.Subpath, "/bin"))
    reads.append(MatchRule(Match.Subpath, "/private/var/db/timezone"))
    reads.append(MatchRule(Match.Literal, "/dev/null"))
    reads.append(MatchRule(Match.Literal, "/dev/tty"))
    var setuid = List[String]()
    setuid.append("/System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/MacOS/ARDAgent")
    setuid.append("/bin/ps")
    setuid.append("/usr/bin/at")
    setuid.append("/usr/bin/atq")
    setuid.append("/usr/bin/atrm")
    setuid.append("/usr/bin/batch")
    setuid.append("/usr/bin/crontab")
    setuid.append("/usr/bin/login")
    setuid.append("/usr/bin/newgrp")
    setuid.append("/usr/bin/quota")
    setuid.append("/usr/bin/su")
    setuid.append("/usr/bin/sudo")
    setuid.append("/usr/bin/top")
    setuid.append("/usr/bin/write")
    return BaseSet(_names=names^, _reads=reads^, _setuid=setuid^)


struct Assurance(Copyable, Equatable, Movable):
    """The proof that a start-up self-test passed on this host, for one macOS version: the only way to give a policy its
    read grants. `SelfTest.judge` makes one; it is made again at every start and after every OS update."""

    var _major: MacosMajor

    def __init__(out self, *, _major: MacosMajor):
        self._major = _major.copy()

    def major(self) -> MacosMajor:
        """The version the self-test passed on."""
        return self._major.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._major == other._major

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct AllowGrants(Copyable, Equatable, Movable):
    """The grants of the allow model: what the base set of one macOS major version is extended with. The trees are
    sorted and distinct; the kinds keep the order they were given in, each once."""

    var _major: MacosMajor
    var _trees: List[PinnedTree]
    var _xcode: Optional[HostXcode]
    var _kinds: List[ReadGrantKind]

    def __init__(
        out self,
        *,
        _major: MacosMajor,
        var _trees: List[PinnedTree],
        var _xcode: Optional[HostXcode],
        var _kinds: List[ReadGrantKind],
    ):
        self._major = _major.copy()
        self._trees = _trees^
        self._xcode = _xcode^
        self._kinds = _kinds^

    @staticmethod
    def new(major: MacosMajor, grants: List[ReadGrant]) raises PolicyError -> Self:
        """The grants of `grants` for `major`: raises `two_xcodes` for a second Xcode and `too_many("trees")` for more
        than `MAX_LISTED` distinct trees."""
        var trees = List[PinnedTree]()
        var xcode = Optional[HostXcode]()
        var kinds = List[ReadGrantKind]()
        for i in range(len(grants)):
            if grants[i].is_tree():
                var tree = grants[i].as_tree()
                var at = len(trees)
                var dup = False
                for k in range(len(trees)):
                    if trees[k] == tree:
                        dup = True
                        break
                    if tree < trees[k]:
                        at = k
                        break
                if not dup:
                    trees.insert(at, tree^)
            elif grants[i].is_xcode():
                if xcode:
                    raise PolicyError.two_xcodes()
                xcode = Optional[HostXcode](grants[i].as_xcode())
            else:
                var kind = grants[i].as_kind()
                var seen = False
                for k in range(len(kinds)):
                    if kinds[k] == kind:
                        seen = True
                if not seen:
                    kinds.append(kind)
        bounded(len(trees), "trees")
        return Self(_major=major, _trees=trees^, _xcode=xcode^, _kinds=kinds^)

    def major(self) -> MacosMajor:
        """The version whose base set this extends."""
        return self._major.copy()

    def trees(self) -> List[PinnedTree]:
        """The pinned trees, sorted."""
        return self._trees.copy()

    def xcode(self) -> Optional[HostXcode]:
        """The granted Xcode, if any."""
        return self._xcode.copy()

    def kinds(self) -> List[ReadGrantKind]:
        """The granted kinds, in the order given."""
        return self._kinds.copy()

    def __eq__(self, other: Self) -> Bool:
        if not (self._major == other._major and self._trees == other._trees and self._kinds == other._kinds):
            return False
        if Bool(self._xcode) and Bool(other._xcode):
            return self._xcode.value() == other._xcode.value()
        return not Bool(self._xcode) and not Bool(other._xcode)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _filter(rule: MatchRule) -> String:
    return rule.filter()


def _filters(rules: List[MatchRule]) -> String:
    var out = String()
    for i in range(len(rules)):
        if i > 0:
            out += " "
        out += rules[i].filter()
    return out^


def _param(kind: String, name: String) -> String:
    return "(" + kind + ' (param "' + name + '"))'


def _joined(parts: List[String]) -> String:
    var out = String()
    for i in range(len(parts)):
        if i > 0:
            out += " "
        out += parts[i]
    return out^


def allow_reads(allow: AllowGrants, uid_entry: Optional[AbsPath], mut lines: List[String], mut params: List[Param]):
    """The read section of the allow model, emitted after the write grants: the default deny, names (metadata only) of
    the ancestors of every granted place, the base set, the run's own places, the pinned trees, the Xcode, the kinds,
    and the setuid denies. The grants' `-D` parameters are appended after `RUN` and `UENTRY`."""
    var named = List[String]()
    named.append("RUN")
    var own = List[String]()
    own.append(_param("subpath", "RUN"))
    if uid_entry:
        named.append("UENTRY")
        own.append(_param("subpath", "UENTRY"))
    var trees = List[String]()
    var granted = allow.trees()
    for i in range(len(granted)):
        var name = "TREE_" + String(i)
        params.append(Param(name, granted[i].path().as_str()))
        named.append(name)
        trees.append(_param("subpath", name))
    var xcode = allow.xcode()
    if xcode:
        params.append(Param("XCODE_APP", xcode.value().app().as_str()))
        named.append("XCODE_APP")
    var base = allow.major().base()

    lines.append("(deny file-read*)")
    var ancestors = List[String]()
    for i in range(len(named)):
        ancestors.append(_param("path-ancestors", named[i]))
    lines.append("(allow file-read-metadata " + _joined(ancestors) + ")")
    var names = List[String]()
    var base_names = base.names()
    for i in range(len(base_names)):
        names.append(_filter(MatchRule(Match.Literal, base_names[i])))
    lines.append("(allow file-read-metadata " + _joined(names) + ")")
    lines.append("(allow file-read* " + _filters(base.reads()) + ")")
    lines.append("(allow file-read* " + _joined(own) + ")")
    if len(trees) > 0:
        lines.append("(allow file-read* " + _joined(trees) + ")")
    if xcode:
        lines.append("(allow file-read* " + _param("subpath", "XCODE_APP") + " " + _filters(xcode_support()) + ")")
    var kinds = allow.kinds()
    for i in range(len(kinds)):
        var rules = kind_rules(kinds[i])
        if len(rules) > 0:
            lines.append("(allow file-read* " + _filters(rules) + ")")
    var setuid = List[String]()
    var base_setuid = base.setuid()
    for i in range(len(base_setuid)):
        setuid.append(_filter(MatchRule(Match.Literal, base_setuid[i])))
    lines.append("(deny file-read* " + _joined(setuid) + ")")
