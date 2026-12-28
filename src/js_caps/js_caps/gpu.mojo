# =============================================================================
# gpu.mojo: a node's GPU count: whole GPUs, each booked by one lease at a time.
#
# The port of `js_caps::gpu` (crates/js-caps/src/gpu.rs).
#
#   - Linux: the PCI functions the kernel lists under `/sys/bus/pci/devices`,
#     each read as the text of its `class` and `vendor` files. A function
#     counts as one GPU when it is a VGA-compatible or 3D controller (class
#     `0x0300xx` or `0x0302xx`) made by NVIDIA (`0x10de`) or AMD (`0x1002`).
#     Other display functions do not count: a server's management controller
#     exposes a VGA function, and integrated graphics is not a device to hand
#     to an action.
#   - macOS: an Apple silicon Mac has one GPU, shared by the whole host. The
#     node books it as one slot (`gpu` = 1), so one GPU lease runs on a Mac at
#     a time. A Mac also reports what kind of GPU that is: `GPU_KIND_NATIVE`,
#     its core count (`gpu_cores_from_macos_ioreg`) and its Metal GPU family
#     (`metal_family_of_apple_chip`).
#
# What the port does differently from Rust: a `PciFunction` owns the text of
# its two files (the Rust one borrows them).
# =============================================================================

from ._text import (
    hex_value,
    is_ascii_hexdigit,
    is_whitespace,
    lines,
    split_once,
    strip_prefix,
    strip_suffix,
)
from js_types.accel_vocab import parse_unsigned

from .macos import features as _macos_features
from .parse_error import ParseError

# PCI vendor id whose display functions count as GPUs: NVIDIA.
comptime _NVIDIA: UInt32 = 0x10DE
# PCI vendor id whose display functions count as GPUs: AMD.
comptime _AMD: UInt32 = 0x1002
# PCI base class and subclass of a GPU: VGA-compatible controller.
comptime _VGA: UInt32 = 0x0300
# PCI base class and subclass of a GPU: 3D controller.
comptime _3D: UInt32 = 0x0302
# The value of the `gpu.kind` report entry of a Mac whose daemon runs on the
# hardware: the GPU is the host's own, not a guest's paravirtual device. A node
# in a guest never reports it, and reports no GPU.
comptime GPU_KIND_NATIVE: StaticString = "native"


@fieldwise_init
struct PciFunction(Copyable, Movable, Equatable):
    """One PCI function as sysfs shows it: the text of its `class` and
    `vendor` files."""

    # The `class` file: `0x` and six hex digits (base class, subclass,
    # interface).
    var class_: String
    # The `vendor` file: `0x` and four hex digits.
    var vendor: String

    def __eq__(self, other: Self) -> Bool:
        return self.class_ == other.class_ and self.vendor == other.vendor


def gpus_from_linux_pci(functions: List[PciFunction]) raises ParseError -> UInt64:
    """The number of GPUs among a Linux node's PCI functions; see the module
    header. Raises `ParseError.PciValue` for a `class` or `vendor` text that is
    not `0x` and hex digits of its width (a trailing newline allowed, as sysfs
    writes it)."""
    var gpus = UInt64(0)
    for i in range(len(functions)):
        var class_ = _hex(functions[i].class_, 6) >> 8
        var vendor = _hex(functions[i].vendor, 4)
        if (class_ == _VGA or class_ == _3D) and (vendor == _NVIDIA or vendor == _AMD):
            gpus += 1
    return gpus


def gpus_from_macos_sysctl(text: String) raises ParseError -> UInt64:
    """The number of GPUs of a Mac from its `sysctl hw.optional` text: one on
    Apple silicon. Raises the `ParseError` of `CpuCaps.from_macos_sysctl`
    when the text does not parse or is not from an Apple silicon Mac."""
    _ = _macos_features(text)
    return 1


def gpu_cores_from_macos_ioreg(text: String) -> Optional[UInt64]:
    """The core count of a Mac's GPU from `ioreg -r -d 1 -c AGXAccelerator`:
    the number in the first `"gpu-core-count" = <n>` line (the tree art
    `ioreg` draws before a property, `| `, is skipped). None when no such line
    has a number (a guest's paravirtual GPU, or a Mac whose `ioreg` printed
    nothing)."""
    var all = lines(text)
    for i in range(len(all)):
        var halves = split_once(all[i], "=")
        if not halves:
            continue
        # `ioreg` draws its tree in front of a node's property lines.
        var key = _trim_tree(halves.value().head)
        if key != String('"gpu-core-count"'):
            continue
        var number = parse_unsigned(String(halves.value().tail.strip()), UInt64.MAX)
        if number and number.value() > 0:
            return number
    return None


def metal_family_of_apple_chip(brand: String) -> Optional[UInt32]:
    """The Metal GPU family of an Apple silicon chip, from its name as
    `machdep.cpu.brand_string` gives it (`Apple M3 Ultra`): the N of the
    highest `MTLGPUFamilyAppleN` the chip supports. M1 is 7, M2 is 8, M3 and M4
    are 9. None for a name that is not `Apple M<n>` or a generation this table
    does not know yet: the node then reports no family, and a newer chip is
    added here."""
    var generation = strip_prefix(brand, String("Apple M"))
    if not generation:
        return None
    var bytes = generation.value().as_bytes()
    var number = UInt64(0)
    var digits = 0
    while digits < len(bytes):
        var c = bytes[digits]
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            break
        number = number * 10 + UInt64(c - UInt8(ord("0")))
        if number > UInt64(UInt32.MAX):
            return None
        digits += 1
    if digits == 0:
        return None
    if number == 1:
        return Optional[UInt32](7)
    if number == 2:
        return Optional[UInt32](8)
    if number == 3 or number == 4:
        return Optional[UInt32](9)
    return None


def _trim_tree(text: String) -> String:
    """`text` without the `|` and white space at both ends."""
    var codes = List[UInt32]()
    var widths = List[Int]()
    for c in text.codepoints():
        codes.append(c.to_u32())
        widths.append(c.utf8_byte_length())
    var lo = 0
    var hi = len(codes)
    while lo < hi and _is_tree(codes[lo]):
        lo += 1
    while hi > lo and _is_tree(codes[hi - 1]):
        hi -= 1
    var start = 0
    for i in range(lo):
        start += widths[i]
    var stop = start
    for i in range(lo, hi):
        stop += widths[i]
    return String(text[byte=start:stop])


def _is_tree(code: UInt32) -> Bool:
    """Whether `code` is `|` or white space."""
    return code == UInt32(ord("|")) or is_whitespace(code)


def _hex(text: String, digits: Int) raises ParseError -> UInt32:
    """`text` as `0x` and exactly `digits` hex digits, one trailing newline
    allowed."""
    var value = text.copy()
    var cut = strip_suffix(value, String("\n"))
    if cut:
        value = cut.take()
    var rest = strip_prefix(value, String("0x"))
    if not rest:
        raise ParseError.PciValue(text.copy())
    var body = rest.take()
    if body.byte_length() != digits:
        raise ParseError.PciValue(text.copy())
    var bytes = body.as_bytes()
    var acc = UInt32(0)
    for i in range(len(bytes)):
        if not is_ascii_hexdigit(bytes[i]):
            raise ParseError.PciValue(text.copy())
        acc = acc * 16 + hex_value(bytes[i])
    return acc
