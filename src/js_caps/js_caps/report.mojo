# =============================================================================
# report.mojo: reading a node report (the `(key, value)` entries a daemon
# sends in `Hello`) as the `NodeCaps` requests are matched against.
#
# The port of `js_caps::report` (crates/js-caps/src/report.rs). The Rust
# `NodeCaps::from_report` is the function `node_caps_from_report` here: a Mojo
# module cannot add a method to a struct of another.
#
#   - `arch` (required, once): the CPU's architecture: `x86_64` or `arm64`, and
#     `aarch64`, which an agent built before `arm64` was the one spelling
#     reports, read as `arm64`.
#   - `cpu.features` (repeated): the CPU's features; the ISA level follows from
#     them.
#   - `cpus`, `mem_gib`, `nvme_gib`, `gpu` (once each): countable capacity.
#   - `os_version` (once): the major version of the node's operating system
#     (`26`, `26.1` is 26), a least version a request is matched against; a
#     value that is no version is skipped, so the node has none.
#   - `os`, `os_image`, `cpu.model`, `page_size`, `gpu.kind`, `exec`,
#     `layered-rootfs`, `vm-mounts`, `fuse-device`, `fuse-jobs`, `fuse-uring`,
#     `mount-provider.<name>` (once each): exact values.
#   - `gpu.cores`, `gpu.metal_family` (a Mac reports them): not read.
#   - `xcode` (repeated; each value holds one or more builds joined with `,`,
#     empty pieces skipped): a set of the builds, matched by membership.
#   - `vm.image` (repeated: one per image, `<name>@sha256:<64 hex>`): a set of
#     the `sha256:<hex>` digests, matched by membership.
#   - `vm.slots`, `vm.max_cpus`, `vm.max_mem_gib` (once each): checked to be
#     whole numbers, not matched on (report-only).
#   - `drivers` (repeated: one per driver the daemon runs): the drivers.
#   - `accelerator.*` (once each): the node's accelerator, its model resolved
#     through the alias table; none without `accelerator.model`.
#   - `ios.device` (repeated: one per ready device, comma-separated `k=v`
#     fields with an `id`; a value may hold commas, never `=`): the devices, by
#     id, each with its other attributes.
#
# Every other entry (`isa_level`, a `label.<k>` an older daemon still sends,
# ...) is not matched on and is skipped. The reported `isa_level` list is not
# read: the level is computed from the features, so it can never disagree with
# them.
# =============================================================================

from js_types import AccelError, Accelerator, Arch, CapEntry, TextMap, UnknownArch, os_major
from js_types._debug import debug_quoted
from js_types.accel_vocab import parse_unsigned, same_optional

from ._text import split_once
from .cpu import CpuCaps
from .host import OS_VERSION, XCODE
from .matching import (
    Amounts,
    Consumable,
    DeviceTable,
    IOS_DEVICE_KEY,
    MemberSets,
    NodeCaps,
    contains_key,
    is_accel_key,
    is_exact_key,
    is_member_key,
    member_token,
    report_only_keys,
)
from .text_set import TextSet

# `UnknownArch` is also the name of a `ReportError` variant below.
comptime _UnknownArch = UnknownArch


struct ReportError(Copyable, Movable, Equatable, Writable):
    """Why a node report does not describe a node. Built by the variant
    functions (`ReportError.NoArch()`); each message is the Rust error's text.
    `key` is the key `Repeated` and `NotANumber` name, `value` the value of
    `NoImageDigest`, `BadDevice` and `NotANumber` (and the device id of
    `RepeatedDevice`), `arch` the `UnknownArch` and `accelerator` the
    `AccelError` of the variants of those names."""

    var _tag: UInt8
    var key: String
    var value: String
    var arch: Optional[_UnknownArch]
    var accelerator: Optional[AccelError]

    def __init__(
        out self,
        tag: UInt8,
        var key: String,
        var value: String,
        var arch: Optional[_UnknownArch],
        var accelerator: Optional[AccelError],
    ):
        self._tag = tag
        self.key = key^
        self.value = value^
        self.arch = arch^
        self.accelerator = accelerator^

    @staticmethod
    def NoArch() -> Self:
        """The report has no `arch` entry."""
        return Self(0, String(""), String(""), None, None)

    @staticmethod
    def UnknownArch(var error: _UnknownArch) -> Self:
        """The `arch` entry names no architecture kbf knows."""
        return Self(1, String(""), String(""), Optional[_UnknownArch](error^), None)

    @staticmethod
    def Repeated(var key: String) -> Self:
        """An entry that takes one value appears more than once."""
        return Self(2, key^, String(""), None, None)

    @staticmethod
    def NoImageDigest(var value: String) -> Self:
        """A `vm.image` entry without a digest."""
        return Self(3, String(""), value^, None, None)

    @staticmethod
    def BadDevice(var value: String) -> Self:
        """An `ios.device` entry that is not comma-separated `k=v` fields,
        each key once, every key and value non-empty, no `=` in a value, with
        an `id`."""
        return Self(4, String(""), value^, None, None)

    @staticmethod
    def RepeatedDevice(var id: String) -> Self:
        """Two `ios.device` entries name one device id (`value`)."""
        return Self(5, String(""), id^, None, None)

    @staticmethod
    def Accelerator(var error: AccelError) -> Self:
        """An `accelerator.*` entry holds a value that is not valid."""
        return Self(6, String(""), String(""), None, Optional[AccelError](error^))

    @staticmethod
    def NotANumber(var key: String, var value: String) -> Self:
        """A countable entry is not a whole number."""
        return Self(7, key^, value^, None, None)

    def is_no_arch(self) -> Bool:
        """Whether this is `NoArch`."""
        return self._tag == 0

    def is_unknown_arch(self) -> Bool:
        """Whether this is `UnknownArch`."""
        return self._tag == 1

    def is_repeated(self) -> Bool:
        """Whether this is `Repeated`."""
        return self._tag == 2

    def is_no_image_digest(self) -> Bool:
        """Whether this is `NoImageDigest`."""
        return self._tag == 3

    def is_bad_device(self) -> Bool:
        """Whether this is `BadDevice`."""
        return self._tag == 4

    def is_repeated_device(self) -> Bool:
        """Whether this is `RepeatedDevice`."""
        return self._tag == 5

    def is_accelerator(self) -> Bool:
        """Whether this is `Accelerator`."""
        return self._tag == 6

    def is_not_a_number(self) -> Bool:
        """Whether this is `NotANumber`."""
        return self._tag == 7

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self.key == other.key
            and self.value == other.value
            and same_optional(self.arch, other.arch)
            and same_optional(self.accelerator, other.accelerator)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message."""
        if self._tag == 0:
            writer.write('the node report has no "arch" entry')
        elif self._tag == 1:
            writer.write(self.arch.value())
        elif self._tag == 2:
            writer.write("node report entry ", debug_quoted(self.key), " appears more than once")
        elif self._tag == 3:
            writer.write(
                "node report entry vm.image=",
                debug_quoted(self.value),
                " names no digest; the form is <name>@sha256:<64 lowercase hex digits>",
            )
        elif self._tag == 4:
            writer.write(
                "node report entry ios.device=",
                debug_quoted(self.value),
                " is not a comma-separated list of k=v fields with an id",
            )
        elif self._tag == 5:
            writer.write("node report names iOS device ", debug_quoted(self.value), " twice")
        elif self._tag == 6:
            writer.write(self.accelerator.value())
        else:
            writer.write(
                "node report entry ",
                self.key,
                "=",
                debug_quoted(self.value),
                " is not a whole number",
            )


def node_caps_from_report(entries: List[CapEntry]) raises ReportError -> NodeCaps:
    """The capabilities a node report describes; see the module header.
    Raises the `ReportError` of: no `arch`, an unknown one, a single-valued
    entry repeated, a countable or report-only entry that is not a whole
    number, a `vm.image` entry without a digest, an `ios.device` entry that is
    malformed or names a device id again, or an `accelerator.*` entry that is
    not valid."""
    var arch = Optional[String]()
    var features = TextSet()
    var exact = TextMap()
    var members = MemberSets()
    var consumables = Amounts()
    var report_only = TextSet()
    var report_only_names = report_only_keys()
    # Whether `os_version` was seen: a value that is no version is not kept,
    # and is still the one entry the key may have.
    var os_version_seen = False
    var drivers = TextSet()
    var devices = DeviceTable()
    var accelerator = TextMap()
    for i in range(len(entries)):
        var key = entries[i].key.copy()
        var value = entries[i].value.copy()
        if is_accel_key(key):
            if accelerator.insert(key.copy(), value^):
                raise ReportError.Repeated(key^)
        elif key == String("arch"):
            if arch:
                raise ReportError.Repeated(key^)
            arch = Optional[String](value^)
        elif key == String("cpu.features"):
            _ = features.insert(value)
        elif key == String("drivers"):
            _ = drivers.insert(value)
        elif key == String(IOS_DEVICE_KEY):
            var found = _device(value)
            if not found:
                raise ReportError.BadDevice(value^)
            var id = found.value().head.copy()
            if devices.contains(id):
                raise ReportError.RepeatedDevice(id^)
            devices.insert(id, found.value().attributes.copy())
        elif key == String(XCODE):
            members.ensure(key)
            for build in value.split(","):
                if build.byte_length() > 0:
                    _ = members.insert(key, String(build))
        elif is_member_key(key):
            var token = member_token(key, value)
            if not token:
                raise ReportError.NoImageDigest(value^)
            _ = members.insert(key, token.take())
        elif contains_key(report_only_names, key):
            _ = _number(key, value)
            if not report_only.insert(key):
                raise ReportError.Repeated(key^)
        elif key == String(OS_VERSION):
            if os_version_seen:
                raise ReportError.Repeated(key^)
            os_version_seen = True
            var major = os_major(value)
            if major:
                _ = consumables.insert(Consumable.OsVersion, UInt64(major.value()))
        elif Consumable.from_name(key):
            var amount = _number(key, value)
            if consumables.insert(Consumable.from_name(key).value(), amount):
                raise ReportError.Repeated(key^)
        elif is_exact_key(key):
            if exact.insert(key.copy(), value^):
                raise ReportError.Repeated(key^)
    if not arch:
        raise ReportError.NoArch()
    var parsed = Arch.X86_64
    try:
        parsed = Arch.parse(arch.value())
    except e:
        raise ReportError.UnknownArch(e^)
    var node = NodeCaps(CpuCaps(parsed, features^))
    try:
        node.accelerator = Accelerator.from_capabilities(accelerator)
    except e:
        raise ReportError.Accelerator(e^)
    node.exact = exact^
    node.members = members^
    node.consumables = consumables^
    node.drivers = drivers^
    node.devices = devices^
    return node^


def _number(key: String, value: String) raises ReportError -> UInt64:
    """`value` as a whole number, or the `ReportError.NotANumber` naming
    `key`."""
    var parsed = parse_unsigned(value, UInt64.MAX)
    if not parsed:
        raise ReportError.NotANumber(key.copy(), value.copy())
    return parsed.value()


@fieldwise_init
struct _Device(Copyable, Movable):
    """An `ios.device` entry read: its id (`head`) and its other fields."""

    var head: String
    var attributes: TextMap


def _device(value: String) -> Optional[_Device]:
    """An `ios.device` entry's id and its other fields, or None if it is
    malformed (see `ReportError.BadDevice`). A field is `<key>=<value>`,
    fields are separated by commas, and a value may hold commas but no `=`:
    Apple's model identifiers do (`product_type=iPhone17,3`), so a comma starts
    a new field only where `=` follows before the next comma. Fields kbf does
    not match on are kept: a request can name only `device_attributes()`, so
    they never decide a match."""
    var names = List[String]()
    var values = List[String]()
    for piece in value.split(","):
        var text = String(piece)
        var halves = split_once(text, "=")
        if halves:
            var head = halves.value().head.copy()
            var tail = halves.value().tail.copy()
            if head.byte_length() == 0 or tail.find("=").or_else(-1) >= 0:
                return None
            names.append(head^)
            values.append(tail^)
        else:
            # A comma inside the value of the field before.
            if len(values) == 0:
                return None
            values[len(values) - 1] = values[len(values) - 1] + "," + text
    var map = TextMap()
    for i in range(len(names)):
        if values[i].byte_length() == 0:
            return None
        if map.insert(names[i].copy(), values[i].copy()):
            return None
    var id = map.remove(String("id"))
    if not id:
        return None
    return Optional[_Device](_Device(id.take(), map^))
