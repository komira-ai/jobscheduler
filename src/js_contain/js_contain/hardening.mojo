# =============================================================================
# hardening.mojo: what a container is given besides the settings spec.mojo
# writes: the capability sets, the masked and read-only paths, and the seccomp
# filter resolved from the pinned profile.
#
# The port of `crates/js-contain/src/oci/hardening.rs`. `crun` applies only what
# `config.json` holds, so these are listed here, from containers/common
# v0.57.4, and pinned: the profile is `seccomp_profile.mojo` (the bytes of
# `crates/js-contain/src/oci/seccomp.json`), resolved for the node's
# architecture and the capabilities the container holds the way
# containers/common resolves it: an entry with `includes.caps` applies only if
# the container holds all of them, one with `excludes.caps` only if it holds
# none, one with `arches` only on those architectures. The result is the typed
# `oci_runtime.Seccomp`.
#
# Differences from Rust:
#   - The result is komira's `Seccomp`, not `oci_spec`'s `LinuxSeccomp`; a
#     capability the typed set does not know is named by `capability` (None)
#     as in Rust, and `from_profile` takes `caps` as names, as Rust does.
#   - The pin (`PROFILE_SHA256`) is checked by a test, as in Rust, against the
#     bytes of `pinned_profile()`; the test also compares them to the Rust file.
#   - A profile member of the wrong type is named in the error text by komira's
#     `JsonError` or `oci_runtime:` wording, not by serde's; the prefix
#     `the pinned seccomp profile: ` is Rust's, and so are the other texts.
#   - `{arch:?}` of Rust (a quoted, escaped string) is `debug_quoted` of words.mojo.
# =============================================================================

from json import JsonValue, parse_json_value
from oci_runtime import (
    Capability,
    Seccomp,
    SeccompAction,
    SeccompArch,
    SeccompArg,
    SeccompOperator,
    Syscall,
)

from .seccomp_profile import pinned_profile
from .words import debug_quoted

comptime PROFILE_SHA256: StaticString = "ade1fa9f5ea569f899c8e3ff4b1d94032d72de6cd1888c012240b87c571594d8"
"""The SHA-256 of the pinned profile's bytes. Changing the profile changes
this in the same change, which is what a reviewer reads."""

comptime FUSE_CAPABILITY: StaticString = "CAP_SYS_ADMIN"
"""The capability a job given the FUSE device holds, in all five sets."""


def capabilities() -> List[String]:
    """The eleven capabilities of containers.conf's `default_capabilities` of
    containers/common v0.57.4 (`CAP_` names, as OCI writes them): what a helper
    container holds, and the set the seccomp unit tests resolve with."""
    var out: List[String] = [
        "CAP_CHOWN",
        "CAP_DAC_OVERRIDE",
        "CAP_FOWNER",
        "CAP_FSETID",
        "CAP_KILL",
        "CAP_NET_BIND_SERVICE",
        "CAP_SETFCAP",
        "CAP_SETGID",
        "CAP_SETPCAP",
        "CAP_SETUID",
        "CAP_SYS_CHROOT",
    ]
    return out^


def capability(name: String) -> Optional[Capability]:
    """The capability `name` (`CAP_...`) names, if the typed vocabulary knows
    it."""
    try:
        return Optional[Capability](Capability.parse(name))
    except:
        return None


def held_capabilities() -> List[Capability]:
    """`capabilities()` as the typed set. A name the vocabulary does not know
    would be left out, so the tests count the set."""
    var out = List[Capability]()
    for name in capabilities():
        var cap = capability(name)
        if Bool(cap):
            out.append(cap.value())
    return out^


def masked_paths() -> List[String]:
    """Paths that read as empty or are unreadable inside the container
    (`DefaultMaskedPaths` of containers/common v0.57.4)."""
    var out: List[String] = [
        "/proc/acpi",
        "/proc/kcore",
        "/proc/keys",
        "/proc/latency_stats",
        "/proc/sched_debug",
        "/proc/scsi",
        "/proc/timer_list",
        "/proc/timer_stats",
        "/sys/dev/block",
        "/sys/devices/virtual/powercap",
        "/sys/firmware",
        "/sys/fs/selinux",
    ]
    return out^


def readonly_paths() -> List[String]:
    """Paths that are visible but mounted read-only
    (`DefaultReadOnlyPaths` of containers/common v0.57.4)."""
    var out: List[String] = [
        "/proc/asound",
        "/proc/bus",
        "/proc/fs",
        "/proc/irq",
        "/proc/sys",
        "/proc/sysrq-trigger",
    ]
    return out^


def fuse_syscalls() -> List[String]:
    """The syscalls a job given the FUSE device is allowed beyond the profile:
    FUSE over `io_uring`. The pinned profile does not name them, so they are
    added after it is resolved."""
    var out: List[String] = [
        "io_uring_setup",
        "io_uring_enter",
        "io_uring_register",
    ]
    return out^


def profile_arch(rust_arch: String) -> Optional[String]:
    """The architecture name containers/common filters on (Go's `GOARCH`) for
    the node's architecture name (`x86_64`, `aarch64`); `None` for one the
    profile has no filter for."""
    if rust_arch == "x86_64":
        return Optional[String]("amd64")
    if rust_arch == "aarch64":
        return Optional[String]("arm64")
    return None


struct SeccompErrorKind(Equatable, ImplicitlyCopyable, Writable):
    """Why the pinned profile cannot be turned into a `linux.seccomp`
    section."""

    var _v: Int

    comptime ARCH = SeccompErrorKind(0)
    """The profile has no filter for the architecture."""
    comptime PROFILE = SeccompErrorKind(1)
    """The profile is malformed."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes `ARCH` or `PROFILE`."""
        if self._v == 0:
            writer.write("ARCH")
        else:
            writer.write("PROFILE")


struct SeccompError(Copyable, Equatable, Movable, Writable):
    """Why the pinned profile cannot be turned into a `linux.seccomp`
    section: `message` is the architecture for `ARCH` and what is wrong for
    `PROFILE`. It writes Rust's text: `the seccomp profile has no filter for
    architecture "<arch>"` or `the pinned seccomp profile: <what>`."""

    var kind: SeccompErrorKind
    """Which failure."""
    var message: String
    """The architecture (`ARCH`) or what is wrong (`PROFILE`)."""

    def __init__(out self, kind: SeccompErrorKind, var message: String):
        self.kind = kind
        self.message = message^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.message == other.message

    def write_to(self, mut writer: Some[Writer]):
        """Writes the text of the error."""
        if self.kind == SeccompErrorKind.ARCH:
            writer.write(
                "the seccomp profile has no filter for architecture ",
                debug_quoted(self.message),
            )
        else:
            writer.write("the pinned seccomp profile: ", self.message)


def _profile_error(what: String) -> SeccompError:
    return SeccompError(SeccompErrorKind.PROFILE, what)


def _member(value: JsonValue, key: String) -> JsonValue:
    """`value[key]` as serde_json reads it: the member, or null when `value`
    is not an object or has no such member."""
    if value.has(key):
        try:
            return value.get(key)
        except:
            # `has` said the member is there, so `get` cannot fail.
            return JsonValue.null()
    return JsonValue.null()


def _element(value: JsonValue, i: Int) -> JsonValue:
    """The `i`-th element of the array `value` (`i` below its length)."""
    try:
        return value.element_at(i)
    except:
        # Callers index below `array_len`, so this cannot fail.
        return JsonValue.null()


def _strings(value: JsonValue) -> List[String]:
    """The string elements of `value` if it is an array; none otherwise."""
    var out = List[String]()
    for i in range(value.array_len()):
        var item = _element(value, i)
        if item.is_string():
            try:
                out.append(item.as_string())
            except:
                # `is_string` said so, so `as_string` cannot fail.
                pass
    return out^


def _names(call: JsonValue, filter: String, key: String) -> List[String]:
    """`call[filter][key]` as names: its string elements, none when the member
    is missing or not an array."""
    return _strings(_member(_member(call, filter), key))


def _contains(names: List[String], name: String) -> Bool:
    for n in names:
        if n == name:
            return True
    return False


def applies(call: JsonValue, arch: String, caps: List[String]) -> Bool:
    """Whether the profile entry `call` applies to a container of
    architecture `arch` (Go's name: `amd64`, `arm64`) holding `caps`:
    containers/common's rules for `includes` and `excludes`."""
    var include_arches = _names(call, "includes", "arches")
    var exclude_arches = _names(call, "excludes", "arches")
    if len(include_arches) > 0 and not _contains(include_arches, arch):
        return False
    if _contains(exclude_arches, arch):
        return False
    for cap in _names(call, "includes", "caps"):
        if not _contains(caps, cap):
            return False
    for cap in _names(call, "excludes", "caps"):
        if _contains(caps, cap):
            return False
    return True


def _number(value: JsonValue, what: String) raises SeccompError -> UInt64:
    try:
        return value.as_uint64()
    except e:
        raise _profile_error(what + ": " + String(e))


def _text(value: JsonValue, what: String) raises SeccompError -> String:
    try:
        return value.as_string()
    except e:
        raise _profile_error(what + ": " + String(e))


def _action(name: String) raises SeccompError -> SeccompAction:
    try:
        return SeccompAction.parse(name)
    except e:
        raise _profile_error(String(e))


def _operator(name: String) raises SeccompError -> SeccompOperator:
    try:
        return SeccompOperator.parse(name)
    except e:
        raise _profile_error(String(e))


def _arch(name: String) raises SeccompError -> SeccompArch:
    try:
        return SeccompArch.parse(name)
    except e:
        raise _profile_error(String(e))


def _u32(value: JsonValue, what: String) raises SeccompError -> UInt32:
    var n = _number(value, what)
    if n > UInt64(0xFFFF_FFFF):
        raise _profile_error(what + ": " + String(n) + " is over 4294967295")
    return UInt32(n)


def _resolved(call: JsonValue) raises SeccompError -> Syscall:
    """The OCI form of a profile entry: its names, action, errno and arguments
    only. `errnoRet` is taken when present and not null, `args` when a
    non-empty array; the entry's `comment`, `errno`, `includes` and `excludes`
    are dropped."""
    var names = List[String]()
    var listed = _member(call, "names")
    if not listed.is_array():
        raise _profile_error("a syscall entry has no names array")
    for i in range(listed.array_len()):
        names.append(_text(_element(listed, i), "a syscall name"))
    var action = _action(_text(_member(call, "action"), "a syscall action"))
    var errno: Optional[UInt32] = None
    var errno_ret = _member(call, "errnoRet")
    if not errno_ret.is_null():
        errno = Optional[UInt32](_u32(errno_ret, "errnoRet"))
    var args: Optional[List[SeccompArg]] = None
    var given = _member(call, "args")
    if given.array_len() > 0:
        var rules = List[SeccompArg]()
        for i in range(given.array_len()):
            var arg = _element(given, i)
            var two: Optional[UInt64] = None
            var value_two = _member(arg, "valueTwo")
            if not value_two.is_null():
                two = Optional[UInt64](_number(value_two, "valueTwo"))
            rules.append(
                SeccompArg(
                    index=_number(_member(arg, "index"), "an argument index"),
                    value=_number(_member(arg, "value"), "an argument value"),
                    op=_operator(_text(_member(arg, "op"), "an argument op")),
                    value_two=two^,
                )
            )
        args = Optional[List[SeccompArg]](rules^)
    return Syscall(names=names^, action=action, errno_ret=errno^, args=args^)


def _native_arch(arch: String) -> Optional[String]:
    """The profile's `SCMP_ARCH_*` name of the native architecture `arch`
    (Go's name)."""
    if arch == "amd64":
        return Optional[String]("SCMP_ARCH_X86_64")
    if arch == "arm64":
        return Optional[String]("SCMP_ARCH_AARCH64")
    return None


def from_profile(profile: String, arch: String, caps: List[String]) raises SeccompError -> Seccomp:
    """The `linux.seccomp` section of the profile text `profile` for a node of
    Go architecture `arch` whose containers hold `caps`. Raises `ARCH` when
    `arch` has no entry in the profile's architecture map, and `PROFILE` when
    the profile is malformed (not JSON, no `archMap`, no `syscalls`, no
    default action, an entry that applies but cannot be read)."""
    var doc = JsonValue.null()
    try:
        doc = parse_json_value(profile)
    except e:
        raise _profile_error(String(e))
    var native = _native_arch(arch)
    if not Bool(native):
        raise SeccompError(SeccompErrorKind.ARCH, arch)
    var arch_map = _member(doc, "archMap")
    if not arch_map.is_array():
        raise _profile_error("no archMap")
    var found = False
    var entry = JsonValue.null()
    for i in range(arch_map.array_len()):
        var candidate = _element(arch_map, i)
        var name = _member(candidate, "architecture")
        if name.is_string() and _text(name, "an architecture") == native.value():
            entry = candidate^
            found = True
            break
    if not found:
        raise SeccompError(SeccompErrorKind.ARCH, arch)
    var architectures = List[SeccompArch]()
    architectures.append(_arch(native.value()))
    var subs = _member(entry, "subArchitectures")
    for i in range(subs.array_len()):
        architectures.append(_arch(_text(_element(subs, i), "a sub-architecture")))
    var calls = _member(doc, "syscalls")
    if not calls.is_array():
        raise _profile_error("no syscalls")
    var syscalls = List[Syscall]()
    for i in range(calls.array_len()):
        var call = _element(calls, i)
        if applies(call, arch, caps):
            syscalls.append(_resolved(call))
    var default_action = _member(doc, "defaultAction")
    if not default_action.is_string():
        raise _profile_error("missing field `defaultAction`")
    var default_errno: Optional[UInt32] = None
    var errno_ret = _member(doc, "defaultErrnoRet")
    if not errno_ret.is_null():
        default_errno = Optional[UInt32](_u32(errno_ret, "defaultErrnoRet"))
    return Seccomp(
        default_action=_action(_text(default_action, "defaultAction")),
        architectures=architectures^,
        syscalls=syscalls^,
        default_errno_ret=default_errno^,
    )


def seccomp(arch: String, caps: List[String]) raises SeccompError -> Seccomp:
    """The pinned profile for a node of Go architecture `arch` (`amd64`,
    `arm64`) whose containers hold `caps`."""
    return from_profile(pinned_profile(), arch, caps)


def fuse_seccomp(arch: String) raises SeccompError -> Seccomp:
    """The filter of a job given the FUSE device: the pinned profile resolved
    for `FUSE_CAPABILITY`, then one entry that allows `fuse_syscalls()`, last."""
    var caps: List[String] = [String(FUSE_CAPABILITY)]
    var section = seccomp(arch, caps)
    section.syscalls.append(Syscall(names=fuse_syscalls(), action=SeccompAction.ALLOW))
    return section^
