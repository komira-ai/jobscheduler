# The pinned seccomp profile and its resolution, ported from the tests of crates/js-contain/src/oci/hardening.rs
# (`the_profile_is_the_pinned_one`, `the_default_is_an_errno_and_the_architectures_follow_the_node`,
# `the_capability_set_decides_the_privileged_calls`, `architecture_filters_apply`, `arguments_and_errnos_survive`,
# `the_capability_names_are_oci_specs`, `a_profile_that_cannot_be_used_says_why`,
# `an_entry_applies_by_architecture_and_capability`, `the_nodes_architectures_have_a_filter`,
# `personality_allows_addr_no_randomize_and_nothing_wider`) and `the_seccomp_filter_is_resolved_for_no_capabilities` of
# crates/js-contain/src/oci/parity_tests.rs, and `the_fuse_filter_is_the_defaults_plus_the_admin_calls_and_io_uring` of
# crates/js-contain/src/oci/fuse_spec_tests.rs.
#
# The bytes of the profile are the Rust file's: its SHA-256 is spelled out here (not computed from a copy), the embedded
# text has the length of the Rust file, and it equals the file staged as test data `fixtures/seccomp.json`
# (crates/js-contain/src/oci/seccomp.json), so an edit of either fails this test until both and the pin move together.
#
# Differences from the Rust tests:
#   - A Rust test reads serde's text of a malformed profile; the Mojo text after `the pinned seccomp profile: ` is komira's
#     (`JsonError: ...`, `oci_runtime: ...`) or this package's, so the test pins the prefix, as the Rust test does where the
#     text is serde's.
#   - The Rust tests count `the_capability_names_are_oci_specs` against `oci-spec`'s set; here the set is komira's
#     `Capability` vocabulary.
#   - The fuse filter's last entry (the three `io_uring` calls, allowed, no errno, no arguments) and the masked and read-only
#     path lists have tests of their own here; in Rust the goldens hold them.
#   - The resolved amd64 list is pinned by the goldens of test_spec_goldens.mojo (26 and 27 entries written whole).
#
# Catches: an edit of the profile that does not move its pin; an embedded copy that differs from the Rust file; a default
# that is not an errno 38 or architectures that do not follow the node; a privileged call that a capability does not decide;
# an entry of another architecture kept; an argument rule or errno dropped; a profile that fails with no reason or the wrong
# one; an entry filter that ignores an include, an exclude, an architecture or a capability; a `personality` value wider than
# `ADDR_NO_RANDOMIZE`; a fuse filter that differs from the defaults by more than the admin calls.

from std.os.path import exists
from std.testing import assert_equal, assert_false, assert_true

from crypto import hex_lower, sha256
from json import parse_json_value
from oci_runtime import Seccomp, SeccompAction, SeccompArch, SeccompOperator

from js_contain import (
    PROFILE_SHA256,
    SeccompError,
    SeccompErrorKind,
    applies,
    capabilities,
    capability,
    from_profile,
    fuse_seccomp,
    fuse_syscalls,
    held_capabilities,
    masked_paths,
    pinned_profile,
    profile_arch,
    readonly_paths,
    seccomp,
)

comptime _PINNED = "ade1fa9f5ea569f899c8e3ff4b1d94032d72de6cd1888c012240b87c571594d8"
comptime _PROFILE_BYTES = 19_579


def _sha256_of(text: String) -> String:
    var bytes = List[UInt8]()
    for b in text.as_bytes():
        bytes.append(b)
    var sum = sha256(Span(bytes))
    return hex_lower(Span(sum))


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _has(names: List[String], name: String) -> Bool:
    for n in names:
        if n == name:
            return True
    return False


def _none() -> List[String]:
    return List[String]()


def _names_with(section: Seccomp, action: SeccompAction) -> List[String]:
    """The names of every entry whose action is `action`, whatever its arguments."""
    var out = List[String]()
    for call in section.syscalls:
        if call.action == action:
            for n in call.names:
                out.append(n.copy())
    return out^


def _only_in(a: List[String], b: List[String]) -> List[String]:
    """The names in `a` that `b` lacks, each once, in name order."""
    var out = List[String]()
    for n in a:
        if not _has(b, n) and not _has(out, n):
            out.append(n.copy())
    for i in range(1, len(out)):
        var j = i
        while j > 0 and out[j] < out[j - 1]:
            var t = out[j].copy()
            out[j] = out[j - 1].copy()
            out[j - 1] = t^
            j -= 1
    return out^


def _refusal(profile: String, arch: String) raises -> SeccompError:
    try:
        _ = from_profile(profile, arch, _none())
    except e:
        return SeccompError(e.kind, e.message.copy())
    raise Error("the profile was accepted")


# Catches: an edit of the vendored profile that does not move its pin (and so escapes review as "the containers/common
# profile"), an embedded copy that differs from the Rust file by one byte, and a pin constant that is not the spelled-out one.
def test_the_profile_is_the_pinned_one() raises:
    var text = pinned_profile()
    assert_equal(_sha256_of(text), String(_PINNED))
    assert_equal(String(PROFILE_SHA256), String(_PINNED))
    assert_equal(text.byte_length(), _PROFILE_BYTES)
    assert_true(text.startswith('{\n\t"defaultAction": "SCMP_ACT_ERRNO",'), "a default-deny filter")
    assert_true(exists("fixtures/seccomp.json"), "the Rust file is staged as test data")
    assert_equal(_read("fixtures/seccomp.json"), text)
    assert_equal(_sha256_of(_read("fixtures/seccomp.json")), String(_PINNED))


# Catches: a profile whose shape is not the one the resolver reads (a default that is not ERRNO 38, a lost architecture map or
# an entry lost or added).
def test_the_profile_has_the_shape_the_resolver_reads() raises:
    var doc = parse_json_value(pinned_profile())
    assert_equal(doc.get("defaultAction").as_string(), "SCMP_ACT_ERRNO")
    assert_equal(doc.get("defaultErrnoRet").as_uint64(), UInt64(38))
    assert_equal(doc.get("archMap").array_len(), 7)
    assert_equal(doc.get("syscalls").array_len(), 39)


# Catches: a default action that is not an errno, a wrong errno, and architectures that do not follow the node.
def test_the_default_is_an_errno_and_the_architectures_follow_the_node() raises:
    var amd64 = seccomp("amd64", capabilities())
    assert_true(amd64.default_action == SeccompAction.ERRNO)
    assert_equal(amd64.default_errno_ret.value(), UInt32(38))
    assert_equal(len(amd64.architectures), 3)
    assert_true(amd64.architectures[0] == SeccompArch.X86_64)
    assert_true(amd64.architectures[1] == SeccompArch.X86)
    assert_true(amd64.architectures[2] == SeccompArch.X32)
    var arm64 = seccomp("arm64", capabilities())
    assert_equal(len(arm64.architectures), 2)
    assert_true(arm64.architectures[0] == SeccompArch.AARCH64)
    assert_true(arm64.architectures[1] == SeccompArch.ARM)
    var riscv = _refusal(pinned_profile(), "riscv64")
    assert_true(riscv.kind == SeccompErrorKind.ARCH)
    assert_equal(String(riscv), 'the seccomp profile has no filter for architecture "riscv64"')


# Catches: a capability that does not decide the calls the profile gates on it (`bpf` allowed without `CAP_SYS_ADMIN`, or
# refused with it).
def test_the_capability_set_decides_the_privileged_calls() raises:
    var held = capabilities()
    var without = seccomp("amd64", held)
    assert_true(_has(_names_with(without, SeccompAction.ERRNO), "bpf"))
    assert_false(_has(_names_with(without, SeccompAction.ALLOW), "bpf"))
    held.append(String("CAP_SYS_ADMIN"))
    var with_admin = seccomp("amd64", held)
    assert_true(_has(_names_with(with_admin, SeccompAction.ALLOW), "bpf"))
    assert_false(_has(_names_with(with_admin, SeccompAction.ERRNO), "bpf"))


# Catches: a job resolved for the helper's eleven capabilities instead of none, so `chroot` is allowed.
def test_the_seccomp_filter_is_resolved_for_no_capabilities() raises:
    var plain = seccomp("amd64", _none())
    var calls = List[SeccompAction]()
    for call in plain.syscalls:
        if _has(call.names, "chroot"):
            calls.append(call.action)
    assert_equal(len(calls), 1)
    assert_true(calls[0] == SeccompAction.ERRNO)
    assert_equal(len(plain.syscalls), 26)
    var helper = seccomp("amd64", capabilities())
    var allowed = List[SeccompAction]()
    for call in helper.syscalls:
        if _has(call.names, "chroot"):
            allowed.append(call.action)
    assert_equal(len(allowed), 1)
    assert_true(allowed[0] == SeccompAction.ALLOW, "CAP_SYS_CHROOT allows it")


# Catches: an entry of the other architecture kept, or one of this architecture dropped.
def test_architecture_filters_apply() raises:
    var amd64 = _names_with(seccomp("amd64", capabilities()), SeccompAction.ALLOW)
    assert_true(_has(amd64, "arch_prctl"))
    assert_false(_has(amd64, "cacheflush"))
    var arm64 = _names_with(seccomp("arm64", capabilities()), SeccompAction.ALLOW)
    assert_true(_has(arm64, "cacheflush"))
    assert_false(_has(arm64, "arch_prctl"))


# Catches: an argument rule dropped from a resolved entry, an empty argument list written, or an errno lost.
def test_arguments_and_errnos_survive() raises:
    var section = seccomp("amd64", capabilities())
    var with_args = False
    var with_errno = False
    for call in section.syscalls:
        if call.action == SeccompAction.ALLOW and Bool(call.args):
            with_args = True
            assert_true(len(call.args.value()) > 0, "an empty list of rules is left out")
        if Bool(call.errno_ret) and call.errno_ret.value() == UInt32(1):
            with_errno = True
        if not Bool(call.args):
            continue
        for arg in call.args.value():
            assert_true(Bool(arg.value_two), "the profile gives every rule its second value")
    assert_true(with_args)
    assert_true(with_errno)


# Catches: a capability name the vocabulary does not know being counted as held, and one it knows being dropped.
def test_the_capability_names_are_known() raises:
    assert_equal(len(capabilities()), 11)
    assert_equal(len(held_capabilities()), 11, "every name of the set is known")
    assert_true(Bool(capability("CAP_CHOWN")))
    assert_false(Bool(capability("CAP_NOT_ONE")))
    assert_false(Bool(capability("CHOWN")))


# Catches: a profile that cannot be used failing without a reason, with the wrong reason, or with the architecture error where
# the profile is at fault (or the reverse).
def test_a_profile_that_cannot_be_used_says_why() raises:
    var not_json = _refusal("not json", "amd64")
    assert_true(not_json.kind == SeccompErrorKind.PROFILE)
    assert_true(String(not_json).startswith("the pinned seccomp profile: "))
    assert_equal(String(_refusal("{}", "amd64")), "the pinned seccomp profile: no archMap")
    assert_equal(
        String(_refusal('{"archMap":[]}', "amd64")),
        'the seccomp profile has no filter for architecture "amd64"',
    )
    assert_equal(
        String(_refusal('{"archMap":[{"architecture":"SCMP_ARCH_X86_64"}]}', "amd64")),
        "the pinned seccomp profile: no syscalls",
    )
    var no_default = _refusal('{"archMap":[{"architecture":"SCMP_ARCH_X86_64"}],"syscalls":[]}', "amd64")
    assert_true(no_default.kind == SeccompErrorKind.PROFILE)
    assert_true(String(no_default).startswith("the pinned seccomp profile: "))
    assert_equal(
        String(_refusal(pinned_profile(), "riscv64")),
        'the seccomp profile has no filter for architecture "riscv64"',
    )
    assert_equal(
        String(_refusal("{}", "riscv64")),
        'the seccomp profile has no filter for architecture "riscv64"',
    )


# Catches: an entry the resolver cannot read (an action, an operator, an architecture or a number that is not one) resolved
# into a filter instead of refused, and a minimal profile that is not resolved whole.
def test_an_entry_that_applies_and_cannot_be_read_is_refused() raises:
    var head = String('{"defaultAction":"SCMP_ACT_ERRNO","archMap":[{"architecture":"SCMP_ARCH_X86_64"}],')
    var ok = from_profile(head + '"syscalls":[{"names":["a"],"action":"SCMP_ACT_ALLOW"}]}', "amd64", _none())
    assert_equal(len(ok.syscalls), 1)
    assert_false(Bool(ok.default_errno_ret), "no errno when the profile names none")
    assert_false(Bool(ok.syscalls[0].errno_ret))
    assert_false(Bool(ok.syscalls[0].args), "no argument rules when the entry has none")
    assert_equal(len(ok.architectures), 1)
    var bad: List[String] = [
        '"syscalls":[{"action":"SCMP_ACT_ALLOW"}]}',
        '"syscalls":[{"names":["a",1],"action":"SCMP_ACT_ALLOW"}]}',
        '"syscalls":[{"names":["a"]}]}',
        '"syscalls":[{"names":["a"],"action":"SCMP_ACT_NOPE"}]}',
        '"syscalls":[{"names":["a"],"action":"SCMP_ACT_ALLOW","errnoRet":-1}]}',
        '"syscalls":[{"names":["a"],"action":"SCMP_ACT_ALLOW","errnoRet":4294967296}]}',
        '"syscalls":[{"names":["a"],"action":"SCMP_ACT_ALLOW","args":[{"index":0,"value":1,"op":"SCMP_CMP_NOPE"}]}]}',
        '"syscalls":[{"names":["a"],"action":"SCMP_ACT_ALLOW","args":[{"index":"x","value":1,"op":"SCMP_CMP_EQ"}]}]}',
    ]
    for tail in bad:
        var text = head + tail
        var e = _refusal(text, "amd64")
        assert_true(e.kind == SeccompErrorKind.PROFILE, text)
        assert_true(String(e).startswith("the pinned seccomp profile: "), text)
    var not_applying = head + '"syscalls":[{"includes":{"arches":["arm64"]},"action":"SCMP_ACT_NOPE"}]}'
    assert_equal(len(from_profile(not_applying, "amd64", _none()).syscalls), 0, "an entry that does not apply is not read")
    var bad_sub = '{"defaultAction":"SCMP_ACT_ERRNO","archMap":[{"architecture":"SCMP_ARCH_X86_64","subArchitectures":[1]}],"syscalls":[]}'
    assert_true(String(_refusal(bad_sub, "amd64")).startswith("the pinned seccomp profile: "))
    var bad_default = '{"defaultAction":"SCMP_ACT_NOPE","archMap":[{"architecture":"SCMP_ARCH_X86_64"}],"syscalls":[]}'
    assert_true(String(_refusal(bad_default, "amd64")).startswith("the pinned seccomp profile: "))
    var bad_errno = '{"defaultAction":"SCMP_ACT_ERRNO","defaultErrnoRet":"x","archMap":[{"architecture":"SCMP_ARCH_X86_64"}],"syscalls":[]}'
    assert_true(String(_refusal(bad_errno, "amd64")).startswith("the pinned seccomp profile: "))
    var errno = from_profile(
        '{"defaultAction":"SCMP_ACT_ERRNO","defaultErrnoRet":38,"archMap":[{"architecture":"SCMP_ARCH_X86_64"}],"syscalls":'
        + '[{"names":["a"],"action":"SCMP_ACT_ERRNO","errnoRet":1,"args":[{"index":0,"value":2,"op":"SCMP_CMP_EQ"},'
        + '{"index":1,"value":3,"valueTwo":4,"op":"SCMP_CMP_MASKED_EQ"}]}]}',
        "amd64",
        _none(),
    )
    assert_equal(errno.default_errno_ret.value(), UInt32(38))
    assert_equal(errno.syscalls[0].errno_ret.value(), UInt32(1))
    var rules = errno.syscalls[0].args.value().copy()
    assert_equal(len(rules), 2)
    assert_false(Bool(rules[0].value_two), "a rule without a second value has none")
    assert_equal(rules[1].value_two.value(), UInt64(4))
    assert_true(rules[1].op == SeccompOperator.MASKED_EQ)
    assert_equal(rules[1].index, UInt64(1))
    assert_equal(rules[1].value, UInt64(3))


def _applies(call: String, arch: String, caps: List[String]) raises -> Bool:
    return applies(parse_json_value(call), arch, caps)


# Catches: an entry filter that ignores an include or an exclude of architectures or capabilities, or reads one of them the
# wrong way round.
def test_an_entry_applies_by_architecture_and_capability() raises:
    var a: List[String] = ["CAP_A"]
    var b: List[String] = ["CAP_B"]
    var ab: List[String] = ["CAP_A", "CAP_B"]
    assert_true(_applies("{}", "amd64", _none()), "no filters")
    assert_true(_applies('{"includes":{"arches":["amd64"]}}', "amd64", _none()))
    assert_false(_applies('{"includes":{"arches":["arm64"]}}', "amd64", _none()))
    assert_false(_applies('{"excludes":{"arches":["amd64"]}}', "amd64", _none()))
    assert_true(_applies('{"excludes":{"arches":["arm64"]}}', "amd64", _none()))
    assert_true(_applies('{"includes":{"caps":["CAP_A"]}}', "amd64", ab))
    assert_false(_applies('{"includes":{"caps":["CAP_A"]}}', "amd64", b))
    assert_false(_applies('{"includes":{"caps":["CAP_A","CAP_B"]}}', "amd64", a), "every included capability")
    assert_true(_applies('{"excludes":{"caps":["CAP_A"]}}', "amd64", b))
    assert_false(_applies('{"excludes":{"caps":["CAP_A"]}}', "amd64", a))
    assert_false(_applies('{"excludes":{"caps":["CAP_A","CAP_B"]}}', "amd64", b), "any excluded capability")
    assert_true(_applies('{"includes":{"arches":"amd64","caps":7},"excludes":7}', "arm64", _none()), "members of the wrong type are no filter")
    assert_true(_applies('{"includes":{"arches":[1,"amd64"]}}', "amd64", _none()), "a name that is not text is skipped")


# Catches: a node architecture mapped to the wrong filter, or one with no filter given one.
def test_the_nodes_architectures_have_a_filter() raises:
    assert_equal(profile_arch("x86_64").value(), "amd64")
    assert_equal(profile_arch("aarch64").value(), "arm64")
    assert_false(Bool(profile_arch("riscv64")))


def _persona_allowed(section: Seccomp, persona: UInt64) raises -> Bool:
    """Whether some allowing `personality` entry holds every rule of its arguments for `persona`."""
    for call in section.syscalls:
        if call.action != SeccompAction.ALLOW or not _has(call.names, "personality"):
            continue
        if not Bool(call.args):
            return True
        var holds = True
        for arg in call.args.value():
            assert_equal(arg.index, UInt64(0), "the persona is the first argument")
            if arg.op == SeccompOperator.EQ:
                holds = holds and persona == arg.value
            elif arg.op == SeccompOperator.MASKED_EQ:
                holds = holds and (persona & arg.value) == arg.value_two.value()
            else:
                raise Error("an operator the personality entries do not use")
        if holds:
            return True
    return False


# Catches: a `personality` filter that allows READ_IMPLIES_EXEC or any persona or flag beyond the four allowed ones with or
# without ADDR_NO_RANDOMIZE, or that refuses the query value.
def test_personality_allows_addr_no_randomize_and_nothing_wider() raises:
    var no_randomize = UInt64(0x40000)
    var bases: List[UInt64] = [UInt64(0x0), UInt64(0x8), UInt64(0x20000), UInt64(0x20008)]
    var refused: List[UInt64] = [
        UInt64(0x400000),
        UInt64(0x400000) | no_randomize,
        UInt64(0x400000) | UInt64(0x8),
        UInt64(0x20000) | UInt64(0x1),
        UInt64(0x1) | no_randomize,
        UInt64(0x10000) | no_randomize,
        UInt64(0x2000000),
        UInt64(0x12345678),
        UInt64(0xFFFFFFFE),
    ]
    var archs: List[String] = ["amd64", "arm64"]
    for arch in archs:
        var section = seccomp(arch, capabilities())
        for base in bases:
            assert_true(_persona_allowed(section, base), arch + " allows the persona")
            assert_true(_persona_allowed(section, base | no_randomize), arch + " allows it without randomization")
        assert_true(_persona_allowed(section, UInt64(0xFFFFFFFF)), arch + " allows the query")
        for persona in refused:
            assert_false(_persona_allowed(section, persona), arch + " refuses " + String(persona))


# Catches: a fuse filter that is not the defaults plus the admin calls and `io_uring`, one that drops a call the defaults allow,
# one whose extra entry is not last, allowed, without errno and arguments, and a plain filter that holds `io_uring` or `bpf`.
def test_the_fuse_filter_is_the_defaults_plus_the_admin_calls_and_io_uring() raises:
    var archs: List[String] = ["amd64", "arm64"]
    var extra: List[String] = [
        "bpf",
        "fanotify_init",
        "io_uring_enter",
        "io_uring_register",
        "io_uring_setup",
        "lookup_dcookie",
        "perf_event_open",
        "quotactl",
        "setdomainname",
        "sethostname",
    ]
    for arch in archs:
        var plain = _names_with(seccomp(arch, _none()), SeccompAction.ALLOW)
        var fuse = _names_with(fuse_seccomp(arch), SeccompAction.ALLOW)
        var more = _only_in(fuse, plain)
        assert_equal(len(more), len(extra), arch)
        for i in range(len(extra)):
            assert_equal(more[i], extra[i], arch)
        assert_equal(len(_only_in(plain, fuse)), 0, arch + ": the fuse filter loses nothing")
        for n in plain:
            assert_false(n.startswith("io_uring"), arch + ": no io_uring without fuse")
        assert_false(_has(plain, "bpf"))
    var section = fuse_seccomp("amd64")
    var last = section.syscalls[len(section.syscalls) - 1].copy()
    assert_equal(len(section.syscalls), 27)
    assert_true(last.action == SeccompAction.ALLOW)
    assert_equal(len(last.names), 3)
    var calls = fuse_syscalls()
    for i in range(3):
        assert_equal(last.names[i], calls[i])
    assert_equal(calls[0], "io_uring_setup")
    assert_equal(calls[1], "io_uring_enter")
    assert_equal(calls[2], "io_uring_register")
    assert_false(Bool(last.errno_ret))
    assert_false(Bool(last.args))
    var refusal = String()
    try:
        _ = fuse_seccomp("riscv64")
    except e:
        refusal = String(e)
    assert_equal(refusal, 'the seccomp profile has no filter for architecture "riscv64"')


# Catches: a masked or read-only path lost, added or reordered (the lists are the containers/common release's).
def test_the_masked_and_readonly_paths_are_the_releases() raises:
    var masked = masked_paths()
    assert_equal(len(masked), 12)
    assert_equal(masked[0], "/proc/acpi")
    assert_equal(masked[11], "/sys/fs/selinux")
    var readonly = readonly_paths()
    assert_equal(len(readonly), 6)
    assert_equal(readonly[0], "/proc/asound")
    assert_equal(readonly[5], "/proc/sysrq-trigger")
    for i in range(1, len(masked)):
        assert_true(masked[i - 1] < masked[i], "in name order")
    for i in range(1, len(readonly)):
        assert_true(readonly[i - 1] < readonly[i], "in name order")


def main() raises:
    test_the_profile_is_the_pinned_one()
    test_the_profile_has_the_shape_the_resolver_reads()
    test_the_default_is_an_errno_and_the_architectures_follow_the_node()
    test_the_capability_set_decides_the_privileged_calls()
    test_the_seccomp_filter_is_resolved_for_no_capabilities()
    test_architecture_filters_apply()
    test_arguments_and_errnos_survive()
    test_the_capability_names_are_known()
    test_a_profile_that_cannot_be_used_says_why()
    test_an_entry_that_applies_and_cannot_be_read_is_refused()
    test_an_entry_applies_by_architecture_and_capability()
    test_the_nodes_architectures_have_a_filter()
    test_personality_allows_addr_no_randomize_and_nothing_wider()
    test_the_fuse_filter_is_the_defaults_plus_the_admin_calls_and_io_uring()
    test_the_masked_and_readonly_paths_are_the_releases()
    print("test_hardening: PASS")
