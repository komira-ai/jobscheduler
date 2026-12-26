# =============================================================================
# matching.mojo: what a node offers (`NodeCaps`), the countable resources a
# request asks a minimum of (`Consumable`), and the tables of request keys by
# the comparison each takes.
#
# The first half of `js_caps::matching` (crates/js-caps/src/matching.rs); the
# request itself (`Request`, `RequestError`, `Unmet`) is in request.mojo, a
# second module so that each Mojo file stays below 1000 lines.
#
# Each request key has one typed comparison:
#
#   - `arch`: exact, in the one spelling: `x86_64` or `arm64` (`aarch64` is
#     read as `arm64`).
#   - `isa_level`: at least, within the family (`x86-64-v3` is served by v3
#     and v4).
#   - `cpu.feature` (repeatable): subset: every requested feature is present.
#   - `cpus`, `mem_gib`, `nvme_gib`, `disk-gib`, `gpu`: countable: the node has
#     at least the amount.
#   - `os_version`: at least, by major version: the request names a version
#     (`26`, or `26.1` read as 26) and the node reports one of that major or
#     later; a node that reports none has none.
#   - `os`, `os_image`, `cpu.model`, `page_size`, `gpu.kind`, `exec`,
#     `layered-rootfs`, `vm-mounts`, `fuse-device`, `fuse-jobs`, `fuse-uring`,
#     `unix-sockets`, `local-mounts`, `mount-provider.<name>`: exact.
#   - `xcode`: membership: the node reports a set (its builds) and the request
#     names one.
#   - `vm.image`: membership on the digest: the request names
#     `<name>@sha256:<64 hex>`, the node reports one entry in that form per
#     image it holds, and only the `sha256:<hex>` parts are compared.
#   - `ios.device` (`1`) with `ios.device.<attribute>`: one device: the node
#     reports one `ios.device` entry per ready device, and one of them must
#     satisfy every attribute (exact).
#
# What the port does differently from Rust:
#
#   - `BTreeMap<Consumable, u64>` is `Amounts`, six optional counts read in
#     the order of `Consumable`; `BTreeMap<String, BTreeSet<String>>` is
#     `MemberSets` and `BTreeMap<String, BTreeMap<String, String>>` is
#     `DeviceTable`, each kept in ascending key order.
#   - The Rust `pub const` arrays `REPORT_ONLY_KEYS`, `RESERVED_KEYS` and
#     `DEVICE_ATTRIBUTES` are the functions `report_only_keys()`,
#     `reserved_keys()` and `device_attributes()`.
#   - A `pub(crate)` Rust item is a function of this module that the root does
#     not re-export.
# =============================================================================

from js_types import Accelerator, TextMap
from js_types import accel_keys as _accel_keys
from js_types.accel_vocab import same_optional

from .cpu import CpuCaps
from .host import (
    DISK_GIB,
    EXEC,
    FUSE_DEVICE,
    FUSE_JOBS,
    FUSE_URING,
    LAYERED_ROOTFS,
    LOCAL_MOUNTS,
    OS_VERSION,
    UNIX_SOCKETS,
    VM_MOUNTS,
    XCODE,
    is_mount_provider_key,
)
from ._text import is_whitespace, split_once, strip_prefix
from .text_set import TextSet

# The VM image key: membership on the `sha256:<hex>` part of the value.
comptime VM_IMAGE_KEY: StaticString = "vm.image"
# The iOS device key: a request entry `ios.device=1`, and a report entry per
# ready device. Every `ios.device.<attribute>` key begins with it and a `.`.
comptime IOS_DEVICE_KEY: StaticString = "ios.device"


struct Consumable(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable
):
    """A countable resource a request asks a minimum of: `Consumable.Cpus`,
    `MemGib`, `NvmeGib`, `DiskGib` (free GiB of the volume jobs work on),
    `Gpus` (whole GPUs) and `OsVersion` (the major version of the node's
    operating system, a least version, never booked). Ordered as listed.
    Written as its request key."""

    var _v: UInt8

    comptime Cpus = Consumable(0)
    comptime MemGib = Consumable(1)
    comptime NvmeGib = Consumable(2)
    comptime DiskGib = Consumable(3)
    comptime Gpus = Consumable(4)
    comptime OsVersion = Consumable(5)

    def __init__(out self, v: UInt8):
        self._v = v

    @staticmethod
    def all() -> List[Consumable]:
        """Every consumable, in order."""
        var out = List[Consumable]()
        for v in range(6):
            out.append(Consumable(UInt8(v)))
        return out^

    @staticmethod
    def from_name(key: String) -> Optional[Consumable]:
        """The consumable whose key is `key`, if any."""
        for c in Consumable.all():
            if c.name() == key:
                return Optional[Consumable](c)
        return None

    def index(self) -> Int:
        """The position of this consumable in `Consumable.all`."""
        return Int(self._v)

    def name(self) -> String:
        """The request key."""
        if self._v == 0:
            return String("cpus")
        if self._v == 1:
            return String("mem_gib")
        if self._v == 2:
            return String("nvme_gib")
        if self._v == 3:
            return String(DISK_GIB)
        if self._v == 4:
            return String("gpu")
        return String(OS_VERSION)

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
        """Writes the request key."""
        writer.write(self.name())


struct Amounts(Copyable, Movable, Equatable):
    """A count for some of the consumables: what a node offers
    (`NodeCaps.consumables`) or a request asks a minimum of. A consumable
    with no count is not in the map; it is read in the order of
    `Consumable`."""

    var _counts: List[Optional[UInt64]]

    def __init__(out self):
        """No count."""
        self._counts = List[Optional[UInt64]]()
        for _ in range(6):
            self._counts.append(None)

    def get(self, what: Consumable) -> Optional[UInt64]:
        """The count of `what`, if it has one."""
        return self._counts[what.index()]

    def insert(mut self, what: Consumable, count: UInt64) -> Optional[UInt64]:
        """Set the count of `what`; the count it replaced, or None when it had
        none."""
        var old = self._counts[what.index()]
        self._counts[what.index()] = Optional[UInt64](count)
        return old

    def is_empty(self) -> Bool:
        """Whether no consumable has a count."""
        for i in range(6):
            if self._counts[i]:
                return False
        return True

    def whats(self) -> List[Consumable]:
        """The consumables that have a count, in order."""
        var out = List[Consumable]()
        for i in range(6):
            if self._counts[i]:
                out.append(Consumable(UInt8(i)))
        return out^

    def __eq__(self, other: Self) -> Bool:
        for i in range(6):
            if not same_optional(self._counts[i], other._counts[i]):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _index_of(keys: List[String], key: String) -> Int:
    """The position of `key` in the ascending `keys`, or -1."""
    for i in range(len(keys)):
        if keys[i] == key:
            return i
    return -1


def _insert_at(keys: List[String], key: String) -> Int:
    """The position at which `key` goes into the ascending `keys`."""
    var at = 0
    while at < len(keys) and keys[at] < key:
        at += 1
    return at


struct MemberSets(Copyable, Movable, Equatable):
    """The sets a node reports and a request names one member of, by request
    key (`xcode`: every installed build; `vm.image`: the `sha256:<hex>` digest
    of every image), in ascending key order."""

    var _keys: List[String]
    var _sets: List[TextSet]

    def __init__(out self):
        """No set."""
        self._keys = List[String]()
        self._sets = List[TextSet]()

    def __len__(self) -> Int:
        """The number of sets."""
        return len(self._keys)

    def is_empty(self) -> Bool:
        """Whether the node reports no set."""
        return len(self._keys) == 0

    def keys(self) -> List[String]:
        """Every key that has a set, in ascending order."""
        return self._keys.copy()

    def get(self, key: String) -> Optional[TextSet]:
        """The set under `key`, if the node reports one (it may be empty)."""
        var at = _index_of(self._keys, key)
        if at < 0:
            return None
        return Optional[TextSet](self._sets[at].copy())

    def ensure(mut self, key: String):
        """Make `key` hold a set, empty when it held none."""
        if _index_of(self._keys, key) >= 0:
            return
        var at = _insert_at(self._keys, key)
        self._keys.insert(at, key.copy())
        self._sets.insert(at, TextSet())

    def insert(mut self, key: String, member: String) -> Bool:
        """Add `member` to the set under `key`; True when it was not in it."""
        self.ensure(key)
        return self._sets[_index_of(self._keys, key)].insert(member)

    def contains(self, key: String, member: String) -> Bool:
        """Whether the set under `key` holds `member`."""
        var at = _index_of(self._keys, key)
        return at >= 0 and self._sets[at].contains(member)

    def __eq__(self, other: Self) -> Bool:
        if len(self._keys) != len(other._keys):
            return False
        for i in range(len(self._keys)):
            if self._keys[i] != other._keys[i] or self._sets[i] != other._sets[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct DeviceTable(Copyable, Movable, Equatable):
    """The ready iOS devices of a node, from its report's `ios.device`
    entries: by device id (the UDID), each device's other attributes (`class`,
    `os_version`, ...), in ascending id order."""

    var _ids: List[String]
    var _attributes: List[TextMap]

    def __init__(out self):
        """No device."""
        self._ids = List[String]()
        self._attributes = List[TextMap]()

    def __len__(self) -> Int:
        """The number of devices."""
        return len(self._ids)

    def is_empty(self) -> Bool:
        """Whether the node reports no device."""
        return len(self._ids) == 0

    def ids(self) -> List[String]:
        """Every device id, in ascending order."""
        return self._ids.copy()

    def contains(self, id: String) -> Bool:
        """Whether the node reports the device `id`."""
        return _index_of(self._ids, id) >= 0

    def get(self, id: String) -> Optional[TextMap]:
        """The attributes of the device `id`, if the node reports it."""
        var at = _index_of(self._ids, id)
        if at < 0:
            return None
        return Optional[TextMap](self._attributes[at].copy())

    def insert(mut self, id: String, var attributes: TextMap):
        """Set the attributes of the device `id`, replacing any."""
        var at = _index_of(self._ids, id)
        if at >= 0:
            self._attributes[at] = attributes^
            return
        at = _insert_at(self._ids, id)
        self._ids.insert(at, id.copy())
        self._attributes.insert(at, attributes^)

    def __eq__(self, other: Self) -> Bool:
        if len(self._ids) != len(other._ids):
            return False
        for i in range(len(self._ids)):
            if self._ids[i] != other._ids[i] or self._attributes[i] != other._attributes[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def exact_keys() -> List[String]:
    """The keys compared as exact strings (a mount provider's key is one too:
    see `is_exact_key`)."""
    var out = List[String]()
    out.append(String("os"))
    out.append(String("os_image"))
    out.append(String("cpu.model"))
    out.append(String("page_size"))
    out.append(String("gpu.kind"))
    out.append(String(EXEC))
    out.append(String(LAYERED_ROOTFS))
    out.append(String(LOCAL_MOUNTS))
    out.append(String(VM_MOUNTS))
    out.append(String(FUSE_DEVICE))
    out.append(String(FUSE_JOBS))
    out.append(String(FUSE_URING))
    out.append(String(UNIX_SOCKETS))
    return out^


def report_only_keys() -> List[String]:
    """Keys a node reports and a request may not name: whole numbers about the
    VMs a node can run."""
    var out = List[String]()
    out.append(String("vm.slots"))
    out.append(String("vm.max_cpus"))
    out.append(String("vm.max_mem_gib"))
    return out^


def reserved_keys() -> List[String]:
    """Reserved keys: they ask for a kind or a size of capacity, not a
    capability, and are read by the front, not matched. `kbf-mac-admin` is
    reserved and has no meaning: no Mac lease user is ever an administrator."""
    var out = List[String]()
    out.append(String("kbf-lease"))
    out.append(String("kbf-cpu"))
    out.append(String("kbf-mac-admin"))
    out.append(String("kbf-book-cpus"))
    out.append(String("kbf-book-mem-gib"))
    return out^


def device_attributes() -> List[String]:
    """The device attributes a request may name, as
    `ios.device.<attribute>`, each compared exactly with the attribute of that
    name in a device's report entry."""
    var out = List[String]()
    out.append(String("class"))
    out.append(String("product_type"))
    out.append(String("os_version"))
    out.append(String("os_build"))
    return out^


def contains_key(keys: List[String], key: String) -> Bool:
    """Whether `key` is one of `keys`."""
    return _index_of(keys, key) >= 0


def is_ios_device_key(key: String) -> Bool:
    """Whether `key` is `ios.device` or `ios.device.<anything>`. `ios.devices`
    and `ios.simulator` are not device keys."""
    var rest = strip_prefix(key, String(IOS_DEVICE_KEY))
    if not rest:
        return False
    return rest.value().byte_length() == 0 or rest.value().startswith(".")


def is_exact_key(key: String) -> Bool:
    """Whether `key` is compared as an exact string: one of the exact keys, or
    a mount provider's key."""
    return contains_key(exact_keys(), key) or is_mount_provider_key(key)


def is_member_key(key: String) -> Bool:
    """Whether `key` names a set the node reports, matched by membership."""
    return key == String(XCODE) or key == String(VM_IMAGE_KEY)


def member_token(key: String, value: String) -> Optional[String]:
    """What membership compares for a value of member key `key`: the
    `sha256:<hex>` part of a `vm.image` value (None if it has none), and any
    other key's whole value."""
    if key == String(VM_IMAGE_KEY):
        return _image_digest(value)
    return Optional[String](value.copy())


def _image_digest(value: String) -> Optional[String]:
    """The `sha256:<hex>` part of `<name>@sha256:<hex>`: a non-empty name with
    no `@` or white space, and exactly 64 lowercase hex digits."""
    var halves = split_once(value, "@")
    if not halves:
        return None
    var hex = strip_prefix(halves.value().tail, String("sha256:"))
    if not hex:
        return None
    var name = halves.value().head.copy()
    if name.byte_length() == 0:
        return None
    for c in name.codepoints():
        if is_whitespace(c.to_u32()):
            return None
    var bytes = hex.value().as_bytes()
    if len(bytes) != 64:
        return None
    for i in range(64):
        var b = bytes[i]
        var digit = b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
        var lower = b >= UInt8(ord("a")) and b <= UInt8(ord("f"))
        if not (digit or lower):
            return None
    return Optional[String](halves.value().tail.copy())


def is_capability_key(key: String) -> Bool:
    """Whether `Request.parse` reads `key` as a capability (reserved keys are
    not)."""
    return (
        key == String("arch")
        or key == String("isa_level")
        or key == String("cpu.feature")
        or Bool(Consumable.from_name(key))
        or is_exact_key(key)
        or is_member_key(key)
    )


def is_own_key(key: String) -> Bool:
    """Whether `key` is one of kbf's own platform keys: a capability key, an
    iOS device key, a reserved key `Request.parse` skips, or a report-only key
    it refuses. Every `ios.device.<anything>` key is one, so an attribute kbf
    does not know reaches `Request.parse` and is refused there rather than
    ignored."""
    return (
        is_capability_key(key)
        or contains_key(reserved_keys(), key)
        or contains_key(report_only_keys(), key)
        or is_ios_device_key(key)
    )


def is_accel_key(key: String) -> Bool:
    """Whether `key` is one of the six `accelerator.*` capability keys."""
    return contains_key(_accel_keys(), key)


struct NodeCaps(Copyable, Movable, Equatable):
    """What a node offers, as the scheduler sees it."""

    # Detected CPU capabilities.
    var cpu: CpuCaps
    # Values compared exactly, by request key (`os`, `cpu.model`, `os_image`,
    # ...).
    var exact: TextMap
    # Sets a request names one member of, by request key (`xcode`: every
    # installed build; `vm.image`: the `sha256:<hex>` digest of every image).
    var members: MemberSets
    # Countable capacity. A missing entry counts as zero.
    var consumables: Amounts
    # The drivers the node's daemon runs (`container`, `native`, ...), from
    # its report's `drivers` entries. No request key matches them; the
    # scheduler reads them to place a lease kind only where a driver serves it.
    var drivers: TextSet
    # The ready iOS devices, from its report's `ios.device` entries: by device
    # id (the UDID), each device's other attributes (`class`, `os_version`,
    # ...).
    var devices: DeviceTable
    # The node's accelerators, from its report's `accelerator.*` entries,
    # resolved through the alias table. None: it reports none.
    var accelerator: Optional[Accelerator]

    def __init__(out self, var cpu: CpuCaps):
        """A node with only CPU capabilities: no exact values, no sets, no
        capacity, no driver, no device."""
        self.cpu = cpu^
        self.exact = TextMap()
        self.members = MemberSets()
        self.consumables = Amounts()
        self.drivers = TextSet()
        self.devices = DeviceTable()
        self.accelerator = None

    def with_drivers(var self, drivers: List[String]) -> Self:
        """This node, running `drivers` as well."""
        for i in range(len(drivers)):
            _ = self.drivers.insert(drivers[i])
        return self^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu == other.cpu
            and self.exact == other.exact
            and self.members == other.members
            and self.consumables == other.consumables
            and self.drivers == other.drivers
            and self.devices == other.devices
            and same_optional(self.accelerator, other.accelerator)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
