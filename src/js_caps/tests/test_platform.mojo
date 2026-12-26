# =============================================================================
# test_platform.mojo: reading REAPI platforms as requests, node reports as
# capabilities, and how an unmet requirement reads.
#
# The ported tests of crates/js-caps/tests/platform.rs:
# os_family_becomes_the_reports_os, isa_becomes_arch_and_level,
# a_platform_no_daemon_runs_is_never_served,
# own_keys_pass_through_and_others_are_left_alone,
# a_label_property_is_a_name_kbf_does_not_read,
# property_names_are_read_in_any_case, malformed_platforms_are_invalid,
# a_report_becomes_node_caps, a_report_lists_every_xcode,
# booking_keys_are_reserved_in_any_case, unmet_requirements_read_as_requests.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import (
    Arch,
    ArmVersion,
    Consumable,
    CpuCaps,
    IsaLevel,
    UnknownArch,
    X86Level,
    property_name,
    reapi_keys,
    reserved_keys,
)

from js_caps import (
    CapEntry,
    FromPlatformError,
    NodeCaps,
    ReportError,
    Request,
    RequestError,
    TextMap,
    Unmet,
    detected_keys,
    node_caps_from_report,
    request_from_platform,
)


def _pairs(items: List[String]) -> List[CapEntry]:
    """The properties `items` spell: key, value, key, value, ..."""
    var out = List[CapEntry]()
    var i = 0
    while i + 1 < len(items):
        out.append(CapEntry(items[i].copy(), items[i + 1].copy()))
        i += 2
    return out^


def _map(items: List[String]) -> TextMap:
    """The map `items` spell: key, value, key, value, ..."""
    var out = TextMap()
    var i = 0
    while i + 1 < len(items):
        _ = out.insert(items[i].copy(), items[i + 1].copy())
        i += 2
    return out^


def _req(items: List[String]) raises RequestError -> Request:
    """The request `items` make."""
    return Request.parse(_pairs(items))


def _request_error(items: List[String]) -> Optional[RequestError]:
    """The error `Request.parse` raises for `items`, or None."""
    try:
        _ = Request.parse(_pairs(items))
    except e:
        return Optional[RequestError](e^)
    return None


def _report(entries: List[String]) raises ReportError -> NodeCaps:
    """The node a report of exactly `entries` describes."""
    return node_caps_from_report(_pairs(entries))


def _node(entries: List[String]) raises ReportError -> NodeCaps:
    """A node reporting `entries` beside an `x86_64` arch."""
    var report = _pairs(["arch", "x86_64"])
    report.extend(_pairs(entries))
    return node_caps_from_report(report)


def _report_error(entries: List[String]) -> Optional[ReportError]:
    """The error a report of exactly `entries` raises, or None."""
    try:
        _ = node_caps_from_report(_pairs(entries))
    except e:
        return Optional[ReportError](e^)
    return None


def _node_error(entries: List[String]) -> Optional[ReportError]:
    """The error a report of `entries` beside an `x86_64` arch raises, or
    None."""
    var report = _pairs(["arch", "x86_64"])
    report.extend(_pairs(entries))
    try:
        _ = node_caps_from_report(report)
    except e:
        return Optional[ReportError](e^)
    return None


def _from(items: List[String]) raises FromPlatformError -> Request:
    """The request the platform `items` make."""
    return request_from_platform(_pairs(items))


def _from_error(items: List[String]) -> Optional[FromPlatformError]:
    """The error `request_from_platform` raises for `items`, or None."""
    try:
        _ = request_from_platform(_pairs(items))
    except e:
        return Optional[FromPlatformError](e^)
    return None


def _only(unmet: List[Unmet], want: Unmet) -> Bool:
    """Whether `unmet` is exactly the one requirement `want`."""
    return len(unmet) == 1 and unmet[0] == want


def _shown(unmet: List[Unmet]) -> List[String]:
    """Each requirement of `unmet` as it reads in request syntax."""
    var out = List[String]()
    for i in range(len(unmet)):
        out.append(String(unmet[i]))
    return out^


def _is(err: Optional[RequestError], want: RequestError) -> Bool:
    """Whether `err` holds the error `want`."""
    return Bool(err) and err.value() == want


def _is_report(err: Optional[ReportError], want: ReportError) -> Bool:
    """Whether `err` holds the error `want`."""
    return Bool(err) and err.value() == want


def _same_pairs(got: List[CapEntry], want: List[String]) -> Bool:
    """Whether the properties `got` are exactly the pairs `want` spell."""
    var expected = _pairs(want)
    if len(got) != len(expected):
        return False
    for i in range(len(expected)):
        if not (got[i] == expected[i]):
            return False
    return True


def _detected(key: String) -> Bool:
    """Whether `key` is one of the detected keys."""
    var keys = detected_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False
# The fixture apple_m3_ultra.sysctl of the Rust crate, as the text the OS prints.
comptime SYSCTL: StaticString = """hw.optional.arm.FEAT_FlagM: 1
hw.optional.arm.FEAT_FlagM2: 1
hw.optional.arm.FEAT_FHM: 1
hw.optional.arm.FEAT_DotProd: 1
hw.optional.arm.FEAT_SHA3: 1
hw.optional.arm.FEAT_RDM: 1
hw.optional.arm.FEAT_LSE: 1
hw.optional.arm.FEAT_SHA256: 1
hw.optional.arm.FEAT_SHA512: 1
hw.optional.arm.FEAT_SHA1: 1
hw.optional.arm.FEAT_AES: 1
hw.optional.arm.FEAT_PMULL: 1
hw.optional.arm.FEAT_SPECRES: 0
hw.optional.arm.FEAT_SB: 1
hw.optional.arm.FEAT_FRINTTS: 1
hw.optional.arm.FEAT_LRCPC: 1
hw.optional.arm.FEAT_LRCPC2: 1
hw.optional.arm.FEAT_FCMA: 1
hw.optional.arm.FEAT_JSCVT: 1
hw.optional.arm.FEAT_PAuth: 1
hw.optional.arm.FEAT_PAuth2: 1
hw.optional.arm.FEAT_FPAC: 1
hw.optional.arm.FEAT_DPB: 1
hw.optional.arm.FEAT_DPB2: 1
hw.optional.arm.FEAT_BF16: 1
hw.optional.arm.FEAT_I8MM: 1
hw.optional.arm.FEAT_WFxT: 0
hw.optional.arm.FEAT_RPRES: 1
hw.optional.arm.FEAT_ECV: 1
hw.optional.arm.FEAT_AFP: 1
hw.optional.arm.FEAT_LSE2: 1
hw.optional.arm.FEAT_CSV2: 1
hw.optional.arm.FEAT_CSV3: 1
hw.optional.arm.FEAT_DIT: 1
hw.optional.arm.FEAT_FP16: 1
hw.optional.arm.FEAT_SSBS: 1
hw.optional.arm.FEAT_BTI: 1
hw.optional.arm.FEAT_SME: 0
hw.optional.arm.FEAT_SME2: 0
hw.optional.arm.SME_F32F32: 0
hw.optional.arm.SME_BI32I32: 0
hw.optional.arm.SME_B16F32: 0
hw.optional.arm.SME_F16F32: 0
hw.optional.arm.SME_I8I32: 0
hw.optional.arm.SME_I16I32: 0
hw.optional.arm.FEAT_SME_F64F64: 0
hw.optional.arm.FEAT_SME_I16I64: 0
hw.optional.arm.FP_SyncExceptions: 1
hw.optional.arm.FEAT_CRC32: 1
hw.optional.floatingpoint: 1
hw.optional.AdvSIMD: 1
hw.optional.AdvSIMD_HPFPCvt: 1
hw.optional.ucnormal_mem: 1
hw.optional.arm64: 1
hw.optional.armv8_1_atomics: 1
hw.optional.armv8_2_fhm: 1
hw.optional.armv8_2_sha512: 1
hw.optional.armv8_2_sha3: 1
hw.optional.armv8_3_compnum: 1
hw.optional.armv8_crc32: 1
hw.optional.armv8_gpi: 1
hw.optional.neon: 1
hw.optional.neon_hpfp: 1
hw.optional.neon_fp16: 1
hw.optional.watchpoint: 4
hw.optional.breakpoint: 6
"""


def _linux_v3() raises -> NodeCaps:
    """A Linux x86-64 v3 node, as its daemon reports it."""
    var entries = _pairs(["arch", "x86_64", "os", "linux", "cpus", "8"])
    var levels = X86Level.all()
    for l in range(3):
        var adds = levels[l].adds()
        for f in range(len(adds)):
            entries.append(CapEntry(String("cpu.features"), adds[f].copy()))
    return node_caps_from_report(entries)


def _mac() raises -> NodeCaps:
    """An Apple silicon Mac, as its daemon reports it."""
    var cpu = CpuCaps.from_macos_sysctl(String(SYSCTL))
    var entries = _pairs(["arch", "arm64", "os", "macos"])
    var features = cpu.features().to_list()
    for f in range(len(features)):
        entries.append(CapEntry(String("cpu.features"), features[f].copy()))
    return node_caps_from_report(entries)


def test_os_family_becomes_the_reports_os() raises:
    for linux in ["linux", "Linux", "LINUX"]:
        assert_true(_from(["OSFamily", String(linux)]) == _req(["os", "linux"]))
    for mac in ["darwin", "Darwin", "macos", "MacOSX", "osx"]:
        assert_true(_from(["OSFamily", String(mac)]) == _req(["os", "macos"]))
    var linux = _from(["OSFamily", "Linux"])
    assert_true(linux.matches(_linux_v3()))
    assert_true(
        _only(linux.unmet(_mac()), Unmet.of_exact(String("os"), String("linux")))
    )


def test_isa_becomes_arch_and_level() raises:
    var table: List[String] = [
        "ISA", "x86-64", "x86_64",
        "ISA", "X86_64", "x86_64",
        "Arch", "amd64", "x86_64",
        "ISA", "arm-a64", "arm64",
        "Arch", "arm64", "arm64",
        "ISA", "AArch64", "arm64",
    ]
    for i in range(6):
        assert_true(
            _from([table[3 * i], table[3 * i + 1]]) == _req(["arch", table[3 * i + 2]])
        )
    assert_true(
        _from(["ISA", "x86-64-v3"]) == _req(["arch", "x86_64", "isa_level", "x86-64-v3"])
    )
    assert_true(
        _from(["Arch", "ARMv8.2-A"]) == _req(["arch", "arm64", "isa_level", "armv8.2-a"])
    )
    var arm = _from(["ISA", "arm-a64"])
    assert_true(arm.matches(_mac()))
    assert_true(_only(arm.unmet(_linux_v3()), Unmet.of_arch(Arch.Arm64)))
    assert_true(_from(["ISA", "x86-64-v3"]).matches(_linux_v3()))
    assert_false(_from(["ISA", "x86-64-v4"]).matches(_linux_v3()))


def test_a_platform_no_daemon_runs_is_never_served() raises:
    var props: List[String] = [
        "OSFamily", "Windows",
        "os", "freebsd",
        "ISA", "x86-32",
        "Arch", "power-isa-le",
    ]
    for i in range(4):
        var found = _from_error([props[2 * i], props[2 * i + 1]])
        assert_true(found.value().is_never_served())
        var why = String(found.value()).lower()
        assert_true(props[2 * i + 1].lower() in why)


def test_own_keys_pass_through_and_others_are_left_alone() raises:
    var props: List[String] = [
        "os", "linux",
        "isa_level", "x86-64-v2",
        "cpu.feature", "avx2",
        "cpus", "4",
        "gpu", "1",
        "container-image", "docker://img@sha256:00",
        "kbf-lease", "whole_machine",
        "Pool", "default",
    ]
    assert_true(
        _from(props)
        == _req(["os", "linux", "isa_level", "x86-64-v2", "cpu.feature", "avx2", "cpus", "4"])
    )
    assert_true(_from([]) == Request())


def test_a_label_property_is_a_name_kbf_does_not_read() raises:
    assert_true(
        _from(
            [
                "OSFamily", "Linux",
                "label.pool", "mac",
                "Label.Pool", "mac",
                "label.rack", "r1",
            ]
        )
        == _req(["os", "linux"])
    )


def test_property_names_are_read_in_any_case() raises:
    var names: List[String] = [
        "OSFamily", "OSFamily",
        "osfamily", "OSFamily",
        "OSFAMILY", "OSFamily",
        "isa", "ISA",
        "Isa", "ISA",
        "Arch", "Arch",
        "ARCH", "Arch",
        "arch", "arch",
        "OS", "os",
        "Os_Image", "os_image",
        "ISA_Level", "isa_level",
        "CPU.Feature", "cpu.feature",
        "Cpus", "cpus",
        "GPU", "gpu",
        "gpu", "gpu",
        "KBF-Lease", "kbf-lease",
    ]
    for i in range(len(names) // 2):
        assert_equal(property_name(names[2 * i]).value(), names[2 * i + 1])
    var ignored: List[String] = [
        "container-image", "Pool", "dockerNetwork", "label.pool", "Label.Pool",
        "LABEL.x", "LABEL.", "label.", "labels", "Label", "", "ÖS", "labeléx",
    ]
    for i in range(len(ignored)):
        assert_false(Bool(property_name(ignored[i])))
    var reapi = reapi_keys()
    assert_equal(len(reapi), 3)
    assert_equal(reapi[0], "OSFamily")
    assert_equal(reapi[1], "ISA")
    assert_equal(reapi[2], "Arch")

    # Read as requests: each spelling asks for what the canonical one asks for.
    assert_true(_from(["osfamily", "darwin"]) == _req(["os", "macos"]))
    assert_true(_from(["OSFAMILY", "Linux"]) == _req(["os", "linux"]))
    assert_true(_from(["isa", "arm-a64"]) == _req(["arch", "arm64"]))
    assert_true(_from(["ARCH", "amd64"]) == _req(["arch", "x86_64"]))
    assert_true(
        _from(["Isa", "x86-64-v3"]) == _req(["arch", "x86_64", "isa_level", "x86-64-v3"])
    )
    assert_true(_from(["OS", "macos"]) == _req(["os", "macos"]))
    assert_true(_from(["Label.Pool", "darwin"]) == Request())
    assert_true(_from(["CPUS", "4", "GPU", "1"]) == _req(["cpus", "4"]))
    var mac_only = _from(["osfamily", "darwin"])
    assert_true(mac_only.matches(_mac()))
    assert_false(mac_only.matches(_linux_v3()))
    assert_false(_from(["isa", "arm-a64"]).matches(_linux_v3()))

    # In another case, a value no daemon runs is still never served, and named
    # as sent.
    var never = _from_error(["isa", "x86-32"])
    assert_true(never.value().is_never_served())
    assert_true('isa="x86-32"' in String(never.value()))
    assert_true(_from_error(["osfamily", "Windows"]).value().is_never_served())

    # One name in two spellings is one key given twice.
    var twice: List[String] = [
        "OSFamily", "linux", "osfamily", "linux",
        "os", "linux", "OS", "linux",
        "ISA", "arm-a64", "arch", "arm64",
    ]
    for i in range(3):
        var found = _from_error(
            [twice[4 * i], twice[4 * i + 1], twice[4 * i + 2], twice[4 * i + 3]]
        )
        assert_true(found.value().is_invalid())
        assert_true(found.value().invalid.value().is_repeated())


def test_malformed_platforms_are_invalid() raises:
    assert_true(
        _from_error(["OSFamily", "linux", "os", "linux"]).value()
        == FromPlatformError.Invalid(RequestError.Repeated(String("os")))
    )
    assert_true(
        _from_error(["ISA", "x86-64", "arch", "x86_64"]).value()
        == FromPlatformError.Invalid(RequestError.Repeated(String("arch")))
    )
    var bad = _from_error(["cpus", "many"])
    assert_true(bad.value().is_invalid())
    assert_true(bad.value().invalid.value().is_bad_value())
    assert_true("many" in String(bad.value()))


def test_a_report_becomes_node_caps() raises:
    var node = _report(
        [
            "arch", "x86_64",
            "cpu.features", "avx2",
            "cpu.features", "sse2",
            "os", "linux",
            "cpus", "16",
            "mem_gib", "64",
            "gpu", "2",
            "isa_level", "x86-64-v1",
            "drivers", "container",
        ]
    )
    assert_true(node.cpu.arch() == Arch.X86_64)
    assert_true(node.cpu.has("avx2") and node.cpu.has("sse2"))
    assert_equal(node.exact.get(String("os")).value(), "linux")
    assert_false(node.exact.contains(String("drivers")))
    var drivers = node.drivers.to_list()
    assert_equal(len(drivers), 1)
    assert_equal(drivers[0], "container")
    assert_equal(node.consumables.get(Consumable.Gpus).value(), UInt64(2))
    assert_equal(node.consumables.get(Consumable.MemGib).value(), UInt64(64))
    assert_true(
        _req(["cpus", "16", "os", "linux", "cpu.feature", "avx2"]).matches(node)
    )

    var arm = _report(["arch", "arm64"])
    assert_false(Bool(arm.cpu.level()))
    assert_true(_mac().cpu.level().value().satisfies(IsaLevel.Arm64(ArmVersion.V8_0)))

    assert_true(_is_report(_report_error(["os", "linux"]), ReportError.NoArch()))
    assert_true(
        _is_report(
            _report_error(["arch", "riscv64"]),
            ReportError.UnknownArch(UnknownArch(String("riscv64"))),
        )
    )
    assert_true(
        _is_report(
            _report_error(["arch", "arm64", "arch", "arm64"]),
            ReportError.Repeated(String("arch")),
        )
    )
    assert_true(
        _is_report(
            _report_error(["arch", "arm64", "cpus", "1", "cpus", "2"]),
            ReportError.Repeated(String("cpus")),
        )
    )
    assert_true(
        _is_report(
            _report_error(["arch", "arm64", "os", "linux", "os", "macos"]),
            ReportError.Repeated(String("os")),
        )
    )
    var nan = _report_error(["arch", "arm64", "gpu", "one"])
    assert_true(_is_report(nan, ReportError.NotANumber(String("gpu"), String("one"))))
    assert_equal(
        String(nan.value()), 'node report entry gpu="one" is not a whole number'
    )
    assert_true("arch" in String(ReportError.NoArch()))


def test_a_report_lists_every_xcode() raises:
    var node = _report(
        [
            "arch", "arm64",
            "os", "macos",
            "xcode", "16E140",
            "xcode", "16C5032a",
            "xcode", "16E140",
        ]
    )
    var xcodes = node.members.get(String("xcode")).value().to_list()
    assert_equal(len(xcodes), 2)
    assert_equal(xcodes[0], "16C5032a")
    assert_equal(xcodes[1], "16E140")
    assert_false(node.exact.contains(String("xcode")))
    for build in ["16C5032a", "16E140"]:
        var wants = _from(["OSFamily", "darwin", "xcode", String(build)])
        assert_true(wants.matches(node))
    var empty = _from_error(["xcode", ""])
    assert_true(empty.value().invalid.value().is_bad_value())
    assert_true(
        _from_error(["xcode", "16E140", "Xcode", "16C5032a"]).value()
        == FromPlatformError.Invalid(RequestError.Repeated(String("xcode")))
    )
    var other = _from(["xcode", "15F31d"])
    assert_false(other.matches(node))
    assert_false(other.matches(_mac()))


def test_booking_keys_are_reserved_in_any_case() raises:
    var sent: List[String] = [
        "kbf-book-cpus", "kbf-book-cpus",
        "KBF-Book-CPUs", "kbf-book-cpus",
        "kbf-book-mem-gib", "kbf-book-mem-gib",
        "Kbf-Book-Mem-GiB", "kbf-book-mem-gib",
    ]
    for i in range(4):
        assert_equal(property_name(sent[2 * i]).value(), sent[2 * i + 1])
        assert_true(_from([sent[2 * i], "8"]) == Request())
    var reserved = reserved_keys()
    var has_cpus = False
    var has_mem = False
    for i in range(len(reserved)):
        if reserved[i] == "kbf-book-cpus":
            has_cpus = True
        if reserved[i] == "kbf-book-mem-gib":
            has_mem = True
    assert_true(has_cpus and has_mem)


def test_unmet_requirements_read_as_requests() raises:
    var unmet = List[Unmet]()
    unmet.append(Unmet.of_arch(Arch.Arm64))
    unmet.append(Unmet.of_isa_level(IsaLevel.X86_64(X86Level.V3)))
    unmet.append(Unmet.of_feature(String("avx2")))
    unmet.append(Unmet.of_exact(String("os"), String("macos")))
    unmet.append(Unmet.of_member(String("xcode"), String("16E140")))
    unmet.append(Unmet.of_consumable(Consumable.Gpus, UInt64(2), UInt64(1)))
    var shown = _shown(unmet)
    var want: List[String] = [
        "arch=arm64",
        "isa_level>=x86-64-v3",
        "cpu.feature=avx2",
        "os=macos",
        "xcode=16E140",
        "gpu>=2 (has 1)",
    ]
    assert_equal(len(shown), len(want))
    for i in range(len(want)):
        assert_equal(shown[i], want[i])


def main() raises:
    test_os_family_becomes_the_reports_os()
    test_isa_becomes_arch_and_level()
    test_a_platform_no_daemon_runs_is_never_served()
    test_own_keys_pass_through_and_others_are_left_alone()
    test_a_label_property_is_a_name_kbf_does_not_read()
    test_property_names_are_read_in_any_case()
    test_malformed_platforms_are_invalid()
    test_a_report_becomes_node_caps()
    test_a_report_lists_every_xcode()
    test_booking_keys_are_reserved_in_any_case()
    test_unmet_requirements_read_as_requests()
    print("test_platform: PASS")
