# =============================================================================
# macos.mojo: `sysctl hw.optional` text from an Apple silicon Mac, read into
# kernel-named features.
#
# The port of `js_caps::macos` (crates/js-caps/src/macos.rs).
#
# The text is `hw.optional.<key>: <unsigned integer>` lines (blank lines are
# skipped). Every key whose value is 1 is a feature, under its own name with
# the `arm.` prefix removed (`FEAT_AES`, `armv8_crc32`), and, where Linux has a
# hwcap for it, under the kernel name too (`aes`), so a request for
# `cpu.feature=aes` matches a Mac and a Linux arm64 node alike.
#
# What the port does differently from Rust: the Rust constant `KERNEL_NAMES`
# (a static table) is the function `kernel_names()`, which returns the rows
# `KernelName`; the parsed keys are a `TextMap` whose values are the
# decimal text of the number read, and the table of keys is searched in order
# as the Rust table is.
# =============================================================================

from js_types import TextMap

from ._text import lines, split_once, strip_prefix
from .parse_error import ParseError
from .text_set import TextSet
from js_types.accel_vocab import parse_unsigned

comptime _PREFIX: StaticString = "hw.optional."


@fieldwise_init
struct KernelName(Copyable, Movable):
    """One row of the table of kernel names: a sysctl key (after
    `hw.optional.`) and the Linux arm64 hwcap names it stands for. A key
    without a Linux equivalent is still reported under its own name."""

    var key: String
    var names: List[String]


def _one(mut out: List[KernelName], key: String, a: String):
    """Appends a row of one kernel name."""
    var names = List[String]()
    names.append(a)
    out.append(KernelName(key, names^))


def _two(mut out: List[KernelName], key: String, a: String, b: String):
    """Appends a row of two kernel names."""
    var names = List[String]()
    names.append(a)
    names.append(b)
    out.append(KernelName(key, names^))


def kernel_names() -> List[KernelName]:
    """The sysctl keys and the Linux arm64 hwcap names they stand for, in the
    order the Rust table lists them."""
    var out = List[KernelName]()
    _one(out, "floatingpoint", "fp")
    _one(out, "AdvSIMD", "asimd")
    _one(out, "neon", "asimd")
    _one(out, "armv8_crc32", "crc32")
    _one(out, "armv8_1_atomics", "atomics")
    _one(out, "arm.FEAT_AES", "aes")
    _one(out, "arm.FEAT_PMULL", "pmull")
    _one(out, "arm.FEAT_SHA1", "sha1")
    _one(out, "arm.FEAT_SHA256", "sha2")
    _one(out, "arm.FEAT_SHA512", "sha512")
    _one(out, "arm.FEAT_SHA3", "sha3")
    _one(out, "arm.FEAT_CRC32", "crc32")
    _one(out, "arm.FEAT_LSE", "atomics")
    _one(out, "arm.FEAT_LSE2", "uscat")
    _one(out, "arm.FEAT_RDM", "asimdrdm")
    _one(out, "arm.FEAT_DotProd", "asimddp")
    _two(out, "arm.FEAT_FP16", "fphp", "asimdhp")
    _one(out, "arm.FEAT_FHM", "asimdfhm")
    _one(out, "arm.FEAT_JSCVT", "jscvt")
    _one(out, "arm.FEAT_FCMA", "fcma")
    _one(out, "arm.FEAT_LRCPC", "lrcpc")
    _one(out, "arm.FEAT_LRCPC2", "ilrcpc")
    _one(out, "arm.FEAT_DPB", "dcpop")
    _one(out, "arm.FEAT_DPB2", "dcpodp")
    _one(out, "arm.FEAT_DIT", "dit")
    _one(out, "arm.FEAT_FlagM", "flagm")
    _one(out, "arm.FEAT_FlagM2", "flagm2")
    _one(out, "arm.FEAT_FRINTTS", "frint")
    _one(out, "arm.FEAT_SB", "sb")
    _one(out, "arm.FEAT_SSBS", "ssbs")
    _one(out, "arm.FEAT_BTI", "bti")
    _two(out, "arm.FEAT_PAuth", "paca", "pacg")
    _one(out, "arm.FEAT_BF16", "bf16")
    _one(out, "arm.FEAT_I8MM", "i8mm")
    _one(out, "arm.FEAT_RPRES", "rpres")
    _one(out, "arm.FEAT_AFP", "afp")
    _one(out, "arm.FEAT_ECV", "ecv")
    _one(out, "arm.FEAT_WFxT", "wfxt")
    _one(out, "arm.FEAT_SME", "sme")
    _one(out, "arm.FEAT_SME2", "sme2")
    return out^


def _parse(text: String) raises ParseError -> TextMap:
    """Every `hw.optional` key and its value (as decimal text). Blank lines
    are skipped; any other line must be `hw.optional.<key>: <unsigned
    integer>`."""
    var keys = TextMap()
    var all = lines(text)
    for i in range(len(all)):
        var line = all[i]
        if String(line.strip()).byte_length() == 0:
            continue
        var halves = split_once(line, ": ")
        if not halves:
            raise ParseError.SysctlLine(i + 1, line.copy())
        var key = strip_prefix(halves.value().head, String(_PREFIX))
        if not key or key.value().byte_length() == 0:
            raise ParseError.SysctlLine(i + 1, line.copy())
        var number = parse_unsigned(String(halves.value().tail.strip()), UInt64.MAX)
        if not number:
            raise ParseError.SysctlLine(i + 1, line.copy())
        if keys.insert(key.value().copy(), String(number.value())):
            raise ParseError.SysctlDuplicate(String(_PREFIX) + key.value())
    return keys^


def features(text: String) raises ParseError -> TextSet:
    """The feature set of an Apple silicon Mac; see
    `CpuCaps.from_macos_sysctl`. Raises the `ParseError` of a line that is not
    a `hw.optional` entry, of a key given twice and of a text without
    `hw.optional.arm64: 1`."""
    var keys = _parse(text)
    var arm64 = keys.get(String("arm64"))
    if not arm64 or arm64.value() != String("1"):
        raise ParseError.NotArm64Mac()
    var table = kernel_names()
    var features = TextSet()
    var names = keys.keys()
    var values = keys.values()
    for i in range(len(names)):
        if values[i] != String("1"):
            continue
        var key = names[i].copy()
        var stripped = strip_prefix(key, String("arm."))
        if stripped:
            _ = features.insert(stripped.value())
        else:
            _ = features.insert(key)
        for j in range(len(table)):
            if table[j].key == key:
                for k in range(len(table[j].names)):
                    _ = features.insert(table[j].names[k])
                break
    return features^
