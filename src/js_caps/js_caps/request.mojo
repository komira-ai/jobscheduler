# =============================================================================
# request.mojo: what an action requires of a node (`Request`), why a set of
# request properties is not a valid one (`RequestError`), and each requirement
# a node does not meet (`Unmet`).
#
# The second half of `js_caps::matching` (crates/js-caps/src/matching.rs); the
# node (`NodeCaps`), the consumables and the key tables are in matching.mojo.
#
# The report-only keys (`vm.slots`, `vm.max_cpus`, `vm.max_mem_gib`) are whole
# numbers a node reports about what it can run; a request that names one is
# refused (`RequestError.ReportOnly`): a request never asks for VM slots by
# count. The reserved keys (`kbf-lease`, `kbf-cpu`, `kbf-mac-admin`,
# `kbf-book-cpus`, `kbf-book-mem-gib`) ask for a kind or a size of capacity, not
# a capability; `Request.parse` skips them for the scheduler.
#
# `ios.device=1` asks for one iOS device (`docs/design/ios-devices.md`, section
# 5.3). Its attributes are `device_attributes()` (`ios.device.class=iPhone`,
# `ios.device.os_version=26.0`, ...), each compared exactly, and a node matches
# only if one device it reports satisfies all of them: two attributes met by
# two different devices are not a match. A node that reports no device matches
# no device request, so a daemon that predates devices is never given one.
# `Request.devices` names the devices that satisfy a request; the scheduler
# books one of them. Refused (`RequestError`): `ios.device` with any value but
# `1`, an attribute without `ios.device=1`, an `ios.device.<attribute>` kbf
# does not know, and `ios.device` with an `os` other than `macos`.
#
# What the port does differently from Rust:
#
#   - The properties a request is built from, and writes back, are
#     `js_types.CapEntry` values (a key and a value) in a `List`, in place of
#     an iterator of `(&str, &str)` and a `Vec<(&str, String)>`.
#   - `Unmet` borrows nothing: it holds the text it names. It is a struct with
#     one constructor function per Rust variant (`Unmet.of_arch(want)`, ...).
#   - `Request.from_platform`, which the Rust crate writes in platform.rs, is
#     the function `request_from_platform` of platform.mojo: a Mojo module
#     cannot add a method to a struct of another.
#   - A request is built with `Request()` where Rust says `Request::default()`.
# =============================================================================

from js_types import (
    ACCEL_COUNT_KEY,
    ACCEL_FORM_FACTOR_KEY,
    ACCEL_INTERCONNECT_KEY,
    ACCEL_MEMORY_GIB_KEY,
    ACCEL_MODEL_KEY,
    ACCEL_VENDOR_KEY,
    AccelError,
    AcceleratorMiss,
    AcceleratorNeed,
    Arch,
    CapEntry,
    ExecMode,
    IsaLevel,
    TextMap,
    os_major,
)
from js_types._debug import debug_quoted
from js_types.accel_vocab import parse_unsigned, same_optional

from ._text import has_whitespace, strip_prefix
from .host import EXEC
from .matching import (
    Amounts,
    Consumable,
    IOS_DEVICE_KEY,
    NodeCaps,
    contains_key,
    device_attributes,
    is_accel_key,
    is_exact_key,
    is_member_key,
    member_token,
    report_only_keys,
    reserved_keys,
)
from .text_set import TextSet


struct RequestError(Copyable, Movable, Equatable, Writable):
    """Why a set of request properties is not a valid `Request`. Built by the
    variant functions (`RequestError.UnknownKey(key)`); each message is the
    Rust error's text. `key` is the key every variant names, `value` the value
    of `BadValue` (or the `vm.image` value of `NoImageDigest`), `error` the
    `AccelError` of `Accelerator`."""

    var _tag: UInt8
    var key: String
    var value: String
    var error: Optional[AccelError]

    def __init__(out self, tag: UInt8, var key: String, var value: String, var error: Optional[AccelError]):
        self._tag = tag
        self.key = key^
        self.value = value^
        self.error = error^

    @staticmethod
    def UnknownKey(var key: String) -> Self:
        """The key is not a capability key."""
        return Self(0, key^, String(""), None)

    @staticmethod
    def BadValue(var key: String, var value: String) -> Self:
        """The value is not valid for the key."""
        return Self(1, key^, value^, None)

    @staticmethod
    def Repeated(var key: String) -> Self:
        """A key that takes one value appears more than once."""
        return Self(2, key^, String(""), None)

    @staticmethod
    def NoImageDigest(var value: String) -> Self:
        """A `vm.image` value without a digest."""
        return Self(3, String(""), value^, None)

    @staticmethod
    def Accelerator(var error: AccelError) -> Self:
        """An `accelerator.*` key holds a value that is not valid."""
        return Self(4, String(""), String(""), Optional[AccelError](error^))

    @staticmethod
    def ReportOnly(var key: String) -> Self:
        """The key is one a node reports and a request may not name."""
        return Self(5, key^, String(""), None)

    @staticmethod
    def UnknownDeviceAttribute(var key: String) -> Self:
        """An `ios.device.<attribute>` key whose attribute is not one of
        `device_attributes()`."""
        return Self(6, key^, String(""), None)

    @staticmethod
    def DeviceAttributeAlone(var key: String) -> Self:
        """An `ios.device.<attribute>` key in a request that does not ask for
        a device (`ios.device=1`)."""
        return Self(7, key^, String(""), None)

    @staticmethod
    def DeviceNotOnMacos(var os: String) -> Self:
        """`ios.device` with an `os` other than `macos`: devices are attached
        to Macs. `value` is the `os`."""
        return Self(8, String(""), os^, None)

    def is_unknown_key(self) -> Bool:
        """Whether this is `UnknownKey`."""
        return self._tag == 0

    def is_bad_value(self) -> Bool:
        """Whether this is `BadValue`."""
        return self._tag == 1

    def is_repeated(self) -> Bool:
        """Whether this is `Repeated`."""
        return self._tag == 2

    def is_no_image_digest(self) -> Bool:
        """Whether this is `NoImageDigest`."""
        return self._tag == 3

    def is_accelerator(self) -> Bool:
        """Whether this is `Accelerator`."""
        return self._tag == 4

    def is_report_only(self) -> Bool:
        """Whether this is `ReportOnly`."""
        return self._tag == 5

    def is_unknown_device_attribute(self) -> Bool:
        """Whether this is `UnknownDeviceAttribute`."""
        return self._tag == 6

    def is_device_attribute_alone(self) -> Bool:
        """Whether this is `DeviceAttributeAlone`."""
        return self._tag == 7

    def is_device_not_on_macos(self) -> Bool:
        """Whether this is `DeviceNotOnMacos`."""
        return self._tag == 8

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self.key == other.key
            and self.value == other.value
            and same_optional(self.error, other.error)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message."""
        if self._tag == 0:
            writer.write("unknown capability key ", debug_quoted(self.key))
        elif self._tag == 1:
            writer.write(
                "invalid value ",
                debug_quoted(self.value),
                " for capability key ",
                debug_quoted(self.key),
            )
        elif self._tag == 2:
            writer.write("capability key ", debug_quoted(self.key), " appears more than once")
        elif self._tag == 3:
            writer.write(
                "vm.image ",
                debug_quoted(self.value),
                " names no digest; name an image as <name>@sha256:<64 lowercase hex digits>",
            )
        elif self._tag == 4:
            writer.write(self.error.value())
        elif self._tag == 5:
            writer.write(
                debug_quoted(self.key), " is reported by a node and cannot be requested"
            )
        elif self._tag == 6:
            writer.write(
                debug_quoted(self.key),
                " is not an iOS device attribute; a request may name ios.device.class,"
                " ios.device.product_type, ios.device.os_version and ios.device.os_build",
            )
        elif self._tag == 7:
            writer.write(
                debug_quoted(self.key),
                " names an iOS device attribute, but the request has no ios.device=1",
            )
        else:
            writer.write(
                "ios.device asks for a device attached to a Mac, but the request asks for os ",
                debug_quoted(self.value),
            )


struct Unmet(Copyable, Movable, Equatable, Writable):
    """One requirement a node does not meet. Built by the variant functions
    (`Unmet.of_arch(want)`); written as the requirement in request syntax:
    `arch=arm64`, `isa_level>=x86-64-v3`, `cpu.feature=avx2`, `os=macos`,
    `xcode=16C5032a`, `gpu>=2 (has 1)`, the `accelerator.*` key whose part is
    missed (`accelerator.memory-gib`), `ios.device=1`,
    `ios.device.os_version=26.0 (device <id> has 18.6)`.

    The fields a variant carries: `arch` (`Arch`); `level` (`IsaLevel`);
    `name` (the feature of `Feature`, the key of `Exact`, `Member` and
    `Device`'s attribute); `want` (the value asked for); `what`, `want_count`
    and `have_count` (`Consumable`); `miss` (`Accelerator`); `device` and
    `have` (`Device`: the closest device's id and its value, None if it
    reports no such attribute). A field a variant does not carry is empty."""

    var _tag: UInt8
    var arch: Arch
    var level: Optional[IsaLevel]
    var name: String
    var want: String
    var what: Consumable
    var want_count: UInt64
    var have_count: UInt64
    var miss: AcceleratorMiss
    var device: String
    var have: Optional[String]

    def __init__(
        out self,
        tag: UInt8,
        arch: Arch,
        var level: Optional[IsaLevel],
        var name: String,
        var want: String,
        what: Consumable,
        want_count: UInt64,
        have_count: UInt64,
        miss: AcceleratorMiss,
        var device: String,
        var have: Optional[String],
    ):
        self._tag = tag
        self.arch = arch
        self.level = level^
        self.name = name^
        self.want = want^
        self.what = what
        self.want_count = want_count
        self.have_count = have_count
        self.miss = miss
        self.device = device^
        self.have = have^

    @staticmethod
    def _blank(tag: UInt8) -> Self:
        return Self(
            tag,
            Arch.X86_64,
            None,
            String(""),
            String(""),
            Consumable.Cpus,
            0,
            0,
            AcceleratorMiss.Vendor,
            String(""),
            None,
        )

    @staticmethod
    def of_arch(want: Arch) -> Self:
        """The node's architecture is not `want`."""
        var out = Self._blank(0)
        out.arch = want
        return out^

    @staticmethod
    def of_isa_level(var want: IsaLevel) -> Self:
        """The node's ISA level does not reach `want`."""
        var out = Self._blank(1)
        out.level = Optional[IsaLevel](want^)
        return out^

    @staticmethod
    def of_feature(var feature: String) -> Self:
        """The node lacks a CPU feature."""
        var out = Self._blank(2)
        out.name = feature^
        return out^

    @staticmethod
    def of_exact(var key: String, var want: String) -> Self:
        """The node's value under `key` is not `want`."""
        var out = Self._blank(3)
        out.name = key^
        out.want = want^
        return out^

    @staticmethod
    def of_member(var key: String, var want: String) -> Self:
        """The node's set under `key` does not hold `want` (for `vm.image`,
        its digest)."""
        var out = Self._blank(4)
        out.name = key^
        out.want = want^
        return out^

    @staticmethod
    def of_consumable(what: Consumable, want: UInt64, have: UInt64) -> Self:
        """The node has `have` of `what`, fewer than `want`."""
        var out = Self._blank(5)
        out.what = what
        out.want_count = want
        out.have_count = have
        return out^

    @staticmethod
    def no_device() -> Self:
        """The request asks for a device (`ios.device=1`) and the node reports
        none."""
        return Self._blank(6)

    @staticmethod
    def of_accelerator(miss: AcceleratorMiss) -> Self:
        """The node's accelerators miss the request's `accelerator.*` need;
        the first part missed, in the order `AcceleratorNeed.met_by` checks."""
        var out = Self._blank(7)
        out.miss = miss
        return out^

    @staticmethod
    def of_device(
        var attribute: String,
        var want: String,
        var device: String,
        var have: Optional[String],
    ) -> Self:
        """No device the node reports has every attribute the request names.
        One entry per attribute the closest device lacks: the device with
        fewest unmet attributes, the first by id among equals. `attribute` is
        the attribute (`os_version`), `want` the value asked for, `device` the
        closest device's id, `have` its value, None if it reports no such
        attribute."""
        var out = Self._blank(8)
        out.name = attribute^
        out.want = want^
        out.device = device^
        out.have = have^
        return out^

    def is_arch(self) -> Bool:
        """Whether this is `Arch`."""
        return self._tag == 0

    def is_isa_level(self) -> Bool:
        """Whether this is `IsaLevel`."""
        return self._tag == 1

    def is_feature(self) -> Bool:
        """Whether this is `Feature`."""
        return self._tag == 2

    def is_exact(self) -> Bool:
        """Whether this is `Exact`."""
        return self._tag == 3

    def is_member(self) -> Bool:
        """Whether this is `Member`."""
        return self._tag == 4

    def is_consumable(self) -> Bool:
        """Whether this is `Consumable`."""
        return self._tag == 5

    def is_no_device(self) -> Bool:
        """Whether this is `NoDevice`."""
        return self._tag == 6

    def is_accelerator(self) -> Bool:
        """Whether this is `Accelerator`."""
        return self._tag == 7

    def is_device(self) -> Bool:
        """Whether this is `Device`."""
        return self._tag == 8

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 0:
            return self.arch == other.arch
        if self._tag == 1:
            return same_optional(self.level, other.level)
        if self._tag == 2:
            return self.name == other.name
        if self._tag == 3 or self._tag == 4:
            return self.name == other.name and self.want == other.want
        if self._tag == 5:
            return (
                self.what == other.what
                and self.want_count == other.want_count
                and self.have_count == other.have_count
            )
        if self._tag == 7:
            return self.miss == other.miss
        if self._tag == 8:
            return (
                self.name == other.name
                and self.want == other.want
                and self.device == other.device
                and same_optional(self.have, other.have)
            )
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the requirement in request syntax."""
        if self._tag == 0:
            writer.write("arch=", self.arch)
        elif self._tag == 1:
            writer.write("isa_level>=", self.level.value())
        elif self._tag == 2:
            writer.write("cpu.feature=", self.name)
        elif self._tag == 3 or self._tag == 4:
            writer.write(self.name, "=", self.want)
        elif self._tag == 5:
            writer.write(
                self.what, ">=", self.want_count, " (has ", self.have_count, ")"
            )
        elif self._tag == 6:
            writer.write(IOS_DEVICE_KEY, "=1")
        elif self._tag == 7:
            writer.write(_accelerator_key(self.miss))
        else:
            writer.write(
                IOS_DEVICE_KEY,
                ".",
                self.name,
                "=",
                self.want,
                " (device ",
                self.device,
                " ",
            )
            if self.have:
                writer.write("has ", self.have.value(), ")")
            else:
                writer.write("has none)")


struct Request(Copyable, Movable, Equatable):
    """What an action requires of a node. `Request()` is the request that
    requires nothing; `Request.parse` builds one from properties."""

    var _arch: Optional[Arch]
    var _isa_level: Optional[IsaLevel]
    var _features: TextSet
    # By key: what the request names exactly.
    var _exact: TextMap
    # By key: the value of a membership key as requested, and (in
    # `_member_tokens`) what membership compares.
    var _members: TextMap
    var _member_tokens: TextMap
    var _minimums: Amounts
    # With `ios.device=1`: the attributes one device must have, by attribute
    # name.
    var _device: Optional[TextMap]
    # The `accelerator.*` keys as requested; resolved through the alias table
    # when matched.
    var _accelerator: Optional[AcceleratorNeed]

    def __init__(out self):
        """The request that requires nothing."""
        self._arch = None
        self._isa_level = None
        self._features = TextSet()
        self._exact = TextMap()
        self._members = TextMap()
        self._member_tokens = TextMap()
        self._minimums = Amounts()
        self._device = None
        self._accelerator = None

    @staticmethod
    def parse(properties: List[CapEntry]) raises RequestError -> Self:
        """Builds a request from `(key, value)` properties; see the header of
        matching.mojo.

        `cpu.feature` may repeat; every other key may appear once. A
        membership key (`xcode`, `vm.image`) names one non-empty value; a
        `vm.image` value carries a digest. A report-only key is refused.
        `ios.device` takes `1`; an `ios.device.<attribute>` names a known
        attribute and a non-empty value, and only beside `ios.device=1`, which
        goes with no `os` but `macos`. Raises the `RequestError` of the first
        property that is refused."""
        var req = Self()
        var wants_device = False
        var attributes = TextMap()
        var accelerator = TextMap()
        var reserved = reserved_keys()
        var report_only = report_only_keys()
        for i in range(len(properties)):
            var key = properties[i].key.copy()
            var value = properties[i].value.copy()
            if contains_key(reserved, key):
                continue
            if contains_key(report_only, key):
                raise RequestError.ReportOnly(key^)
            if is_accel_key(key):
                if accelerator.insert(key.copy(), value^):
                    raise RequestError.Repeated(key^)
            elif key == String(IOS_DEVICE_KEY):
                if value != String("1"):
                    raise RequestError.BadValue(key^, value^)
                if wants_device:
                    raise RequestError.Repeated(key^)
                wants_device = True
            elif _is_device_attribute_key(key):
                var attribute = _device_attribute(key)
                if not attribute:
                    raise RequestError.UnknownDeviceAttribute(key^)
                if value.byte_length() == 0:
                    raise RequestError.BadValue(key^, value^)
                if attributes.insert(attribute.take(), value^):
                    raise RequestError.Repeated(key^)
            elif key == String("arch"):
                var arch = Optional[Arch]()
                try:
                    arch = Optional[Arch](Arch.parse(value))
                except:
                    raise RequestError.BadValue(key^, value^)
                if req._arch:
                    raise RequestError.Repeated(key^)
                req._arch = arch^
            elif key == String("isa_level"):
                var level = Optional[IsaLevel]()
                try:
                    level = Optional[IsaLevel](IsaLevel.parse(value))
                except:
                    raise RequestError.BadValue(key^, value^)
                if req._isa_level:
                    raise RequestError.Repeated(key^)
                req._isa_level = level^
            elif key == String("cpu.feature"):
                if value.byte_length() == 0 or has_whitespace(value):
                    raise RequestError.BadValue(key^, value^)
                _ = req._features.insert(value)
            elif Consumable.from_name(key):
                var what = Consumable.from_name(key).value()
                var amount = Optional[UInt64]()
                if what == Consumable.OsVersion:
                    var major = os_major(value)
                    if major:
                        amount = Optional[UInt64](UInt64(major.value()))
                else:
                    amount = parse_unsigned(value, UInt64.MAX)
                if not amount:
                    raise RequestError.BadValue(key^, value^)
                if req._minimums.insert(what, amount.value()):
                    raise RequestError.Repeated(key^)
            elif is_exact_key(key):
                if key == String(EXEC):
                    try:
                        _ = ExecMode.parse(value)
                    except:
                        raise RequestError.BadValue(key^, value^)
                if req._exact.insert(key.copy(), value^):
                    raise RequestError.Repeated(key^)
            elif is_member_key(key):
                if value.byte_length() == 0:
                    raise RequestError.BadValue(key^, value^)
                var token = member_token(key, value)
                if not token:
                    raise RequestError.NoImageDigest(value^)
                if req._members.insert(key.copy(), value^):
                    raise RequestError.Repeated(key^)
                _ = req._member_tokens.insert(key^, token.take())
            else:
                raise RequestError.UnknownKey(key^)
        # A need that asks for nothing (`accelerator.count=0` alone) is no
        # need, so the request reads back from its properties as it was
        # parsed.
        try:
            var need = AcceleratorNeed.from_capabilities(accelerator)
            if need and not (need.value() == AcceleratorNeed.default()):
                req._accelerator = need^
        except e:
            raise RequestError.Accelerator(e^)
        if not wants_device:
            if len(attributes) > 0:
                raise RequestError.DeviceAttributeAlone(
                    String(IOS_DEVICE_KEY) + "." + attributes.keys()[0]
                )
            return req^
        var os = req._exact.get(String("os"))
        if Bool(os) and os.value() != String("macos"):
            raise RequestError.DeviceNotOnMacos(os.take())
        req._device = Optional[TextMap](attributes^)
        return req^

    def exact(self, key: String) -> Optional[String]:
        """The value the request asks `key` to have exactly (`os`,
        `cpu.model`, ...), if it names one."""
        return self._exact.get(key)

    def properties(self) -> List[CapEntry]:
        """The properties that `Request.parse` reads as this request, one per
        requirement, in a fixed order: `arch`, `isa_level`, each
        `cpu.feature`, the countable keys, the exact keys, the membership keys
        (each group by key, a membership key with the value as requested), the
        `accelerator.*` keys in `accel_keys` order, then `ios.device=1` and
        each `ios.device.<attribute>` in `device_attributes()` order.
        `Request.parse(r.properties())` is `r`, so a request can be written as
        these pairs and read back."""
        var out = List[CapEntry]()
        if self._arch:
            out.append(CapEntry(String("arch"), self._arch.value().name()))
        if self._isa_level:
            out.append(CapEntry(String("isa_level"), self._isa_level.value().name()))
        var features = self._features.to_list()
        for i in range(len(features)):
            out.append(CapEntry(String("cpu.feature"), features[i].copy()))
        var whats = self._minimums.whats()
        for i in range(len(whats)):
            out.append(
                CapEntry(whats[i].name(), String(self._minimums.get(whats[i]).value()))
            )
        var keys = self._exact.keys()
        var values = self._exact.values()
        for i in range(len(keys)):
            out.append(CapEntry(keys[i].copy(), values[i].copy()))
        keys = self._members.keys()
        values = self._members.values()
        for i in range(len(keys)):
            out.append(CapEntry(keys[i].copy(), values[i].copy()))
        if self._accelerator:
            out.extend(self._accelerator.value().to_capabilities())
        if self._device:
            out.append(CapEntry(String(IOS_DEVICE_KEY), String("1")))
            var attributes = device_attributes()
            for i in range(len(attributes)):
                var have = self._device.value().get(attributes[i])
                if have:
                    out.append(
                        CapEntry(
                            String(IOS_DEVICE_KEY) + "." + attributes[i], have.take()
                        )
                    )
        return out^

    def wants_device(self) -> Bool:
        """Whether the request asks for an iOS device (`ios.device=1`)."""
        return Bool(self._device)

    def devices(self, node: NodeCaps) -> List[String]:
        """The ids of the devices `node` reports that satisfy every device
        attribute the request names, in id order: one of them is to be booked.
        Empty for a request that asks for no device."""
        var out = List[String]()
        if not self._device:
            return out^
        var ids = node.devices.ids()
        for i in range(len(ids)):
            var have = node.devices.get(ids[i]).value().copy()
            if len(_device_unmet(self._device.value(), have)) == 0:
                out.append(ids[i].copy())
        return out^

    def unmet(self, node: NodeCaps) -> List[Unmet]:
        """Every requirement the node does not meet, in a stable order. Empty
        means the node matches."""
        var unmet = List[Unmet]()
        if Bool(self._arch) and node.cpu.arch() != self._arch.value():
            unmet.append(Unmet.of_arch(self._arch.value()))
        if self._isa_level:
            var level = node.cpu.level()
            if not level or not level.value().satisfies(self._isa_level.value()):
                unmet.append(Unmet.of_isa_level(self._isa_level.value().copy()))
        var features = self._features.to_list()
        for i in range(len(features)):
            if not node.cpu.has(features[i]):
                unmet.append(Unmet.of_feature(features[i].copy()))
        var keys = self._exact.keys()
        for i in range(len(keys)):
            var want = self._exact.get(keys[i]).value()
            var have = node.exact.get(keys[i])
            if not have or have.value() != want:
                unmet.append(Unmet.of_exact(keys[i].copy(), want^))
        keys = self._members.keys()
        for i in range(len(keys)):
            var token = self._member_tokens.get(keys[i]).value()
            if not node.members.contains(keys[i], token):
                unmet.append(Unmet.of_member(keys[i].copy(), self._members.get(keys[i]).value()))
        var whats = self._minimums.whats()
        for i in range(len(whats)):
            var want = self._minimums.get(whats[i]).value()
            var have = UInt64(0)
            var counted = node.consumables.get(whats[i])
            if counted:
                have = counted.value()
            if have < want:
                unmet.append(Unmet.of_consumable(whats[i], want, have))
        if self._accelerator:
            try:
                self._accelerator.value().met_by(node.accelerator.copy())
            except miss:
                unmet.append(Unmet.of_accelerator(miss))
        if self._device:
            unmet.extend(_closest_device(self._device.value(), node))
        return unmet^

    def accelerator(self) -> Optional[AcceleratorNeed]:
        """The accelerators the request's `accelerator.*` keys ask for, as
        requested. None: it names none."""
        return self._accelerator.copy()

    def matches(self, node: NodeCaps) -> Bool:
        """Whether the node meets every requirement."""
        return len(self.unmet(node)) == 0

    def __eq__(self, other: Self) -> Bool:
        return (
            same_optional(self._arch, other._arch)
            and same_optional(self._isa_level, other._isa_level)
            and self._features == other._features
            and self._exact == other._exact
            and self._members == other._members
            and self._member_tokens == other._member_tokens
            and self._minimums == other._minimums
            and same_optional(self._device, other._device)
            and same_optional(self._accelerator, other._accelerator)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _is_device_attribute_key(key: String) -> Bool:
    """Whether `key` is `ios.device.<anything>`: a device key but not
    `ios.device` itself."""
    var rest = strip_prefix(key, String(IOS_DEVICE_KEY))
    return Bool(rest) and rest.value().startswith(".")


def _device_attribute(key: String) -> Optional[String]:
    """For a device key (`ios.device.<anything>`): the attribute when it is a
    known one, else None."""
    var rest = strip_prefix(key, String(IOS_DEVICE_KEY) + ".")
    if not rest:
        return None
    if contains_key(device_attributes(), rest.value()):
        return rest
    return None


def _device_unmet(want: TextMap, have: TextMap) -> List[CapEntry]:
    """The attributes in `want` that the device with attributes `have` does
    not have, as `(attribute, value)` in attribute order."""
    var out = List[CapEntry]()
    var keys = want.keys()
    var values = want.values()
    for i in range(len(keys)):
        var got = have.get(keys[i])
        if not got or got.value() != values[i]:
            out.append(CapEntry(keys[i].copy(), values[i].copy()))
    return out^


def _closest_device(want: TextMap, node: NodeCaps) -> List[Unmet]:
    """What a device request `want` lacks on `node`: `Unmet.NoDevice` if it
    reports no device, nothing if one device has every attribute, else the
    attributes the closest device lacks."""
    var ids = node.devices.ids()
    if len(ids) == 0:
        var out = List[Unmet]()
        out.append(Unmet.no_device())
        return out^
    var best = 0
    var best_unmet = _device_unmet(want, node.devices.get(ids[0]).value().copy())
    for i in range(1, len(ids)):
        var lacks = _device_unmet(want, node.devices.get(ids[i]).value().copy())
        if len(lacks) < len(best_unmet):
            best = i
            best_unmet = lacks^
    var have = node.devices.get(ids[best]).value().copy()
    var out = List[Unmet]()
    for i in range(len(best_unmet)):
        out.append(
            Unmet.of_device(
                best_unmet[i].key.copy(),
                best_unmet[i].value.copy(),
                ids[best].copy(),
                have.get(best_unmet[i].key),
            )
        )
    return out^


def _accelerator_key(miss: AcceleratorMiss) -> String:
    """The request key of the part of an accelerator need that `miss` names."""
    if miss == AcceleratorMiss.Vendor:
        return String(ACCEL_VENDOR_KEY)
    if miss == AcceleratorMiss.Model:
        return String(ACCEL_MODEL_KEY)
    if miss == AcceleratorMiss.Count:
        return String(ACCEL_COUNT_KEY)
    if miss == AcceleratorMiss.Memory:
        return String(ACCEL_MEMORY_GIB_KEY)
    if miss == AcceleratorMiss.Interconnect:
        return String(ACCEL_INTERCONNECT_KEY)
    return String(ACCEL_FORM_FACTOR_KEY)
