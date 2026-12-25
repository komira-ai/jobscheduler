# =============================================================================
# accel.mojo: the accelerator vocabulary a request, an offer and a hello share
# (design 3.8): what a host or an offer has (`Accelerator`), what a request
# asks for (`AcceleratorNeed`), and the one comparison between them
# (`AcceleratorNeed.met_by`).
#
# The port of `js_types::accel` (crates/js-types/src/accel.rs). The validated
# tokens (`Vendor`, `Model`, `FormFactor`, `Interconnect`), `AccelError`, the
# alias table (`families`, `aliases`, `Model.canonical`) and `vendor_of` are in
# accel_vocab.mojo, which this module imports: the Rust file is split in two
# to keep each Mojo file under 1000 lines.
#
# An `Accelerator` is built resolved, by `accelerator_of`;
# `AcceleratorNeed.met_by` resolves the need's model itself, so a family
# matches every variant and a full spelling pins its own.
#
# A request carries its need as capability keys
# (`AcceleratorNeed.from_capabilities`, `AcceleratorNeed.to_capabilities`), as
# it carries `disk-gib`, `exec` and `isa_level`.
#
# What the port does differently from Rust:
#
#   - The Rust constant `ACCEL_KEYS` is a static array of strings; it is the
#     function `accel_keys()`, with `ACCEL_KEYS_LEN` for its length.
#   - `Capabilities` (a `BTreeMap<String, String>`) is a `TextMap`, imported
#     from `text_map` so that this module stays below `shape`.
#   - The `(&'static str, String)` pairs `to_capabilities` returns are
#     `CapEntry` values.
#   - `met_by` raises the `AcceleratorMiss` it would return as an error.
# =============================================================================

from .accel_vocab import (
    AccelError,
    FormFactor,
    Interconnect,
    Model,
    Resolved,
    Variant,
    Vendor,
    parse_unsigned,
    same_optional,
    vendor_of,
)
from .resources import Resources
from .text_map import TextMap

# The capability key of the vendor a request asks for.
comptime ACCEL_VENDOR_KEY: StaticString = "accelerator.vendor"
# The capability key of the model a request asks for: a family or a full
# spelling.
comptime ACCEL_MODEL_KEY: StaticString = "accelerator.model"
# The capability key of the least number of devices a request asks for.
comptime ACCEL_COUNT_KEY: StaticString = "accelerator.count"
# The capability key of the least memory per device a request asks for, in
# whole GiB.
comptime ACCEL_MEMORY_GIB_KEY: StaticString = "accelerator.memory-gib"
# The capability key of the interconnect a request asks for, as `kind>=size`.
comptime ACCEL_INTERCONNECT_KEY: StaticString = "accelerator.interconnect"
# The capability key of the form factor a request asks for.
comptime ACCEL_FORM_FACTOR_KEY: StaticString = "accelerator.form-factor"
# How many accelerator capability keys there are (the length of `accel_keys`).
comptime ACCEL_KEYS_LEN: Int = 6

# Bytes in a GiB.
comptime _GIB: UInt64 = 1073741824
# The largest `accelerator.memory-gib`: the most whole GiB whose bytes fit 64
# bits (2^34 - 1).
comptime MAX_MEMORY_GIB: UInt64 = 17179869183


def accel_keys() -> List[String]:
    """Every accelerator capability key, in the order
    `AcceleratorNeed.to_capabilities` writes them."""
    var out = List[String]()
    out.append(String(ACCEL_VENDOR_KEY))
    out.append(String(ACCEL_MODEL_KEY))
    out.append(String(ACCEL_COUNT_KEY))
    out.append(String(ACCEL_MEMORY_GIB_KEY))
    out.append(String(ACCEL_INTERCONNECT_KEY))
    out.append(String(ACCEL_FORM_FACTOR_KEY))
    return out^


@fieldwise_init
struct CapEntry(Copyable, Movable, Equatable):
    """One capability entry: a `key` and its `value`. What
    `to_capabilities` returns, in key order."""

    var key: String
    var value: String

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value


@fieldwise_init
struct Accelerator(Copyable, Movable, Equatable):
    """The accelerators a host or an offer has, resolved: one model, a count
    of devices of it and the facts of that model's variant.

    `vendor` is who makes it. `model` is the canonical family
    (`nvidia-a100`), or the name as read when the alias table does not know
    it. `variant` is the full spelling the source gave
    (`nvidia-a100-sxm4-80gb`), when it is not the family name itself. `count`
    is how many devices. `memory_per_device` is the memory of one device, in
    bytes: the variant's nominal memory when the alias table knows the
    variant, else what was measured; None: not known. `form_factor` is how
    the devices are built in, when the variant says; None: not known.
    `interconnect` is how the devices are linked; None: not known."""

    var vendor: Vendor
    var model: Model
    var variant: Optional[Model]
    var count: UInt32
    var memory_per_device: Optional[UInt64]
    var form_factor: Optional[FormFactor]
    var interconnect: Optional[Interconnect]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.vendor == other.vendor
            and self.model == other.model
            and same_optional(self.variant, other.variant)
            and self.count == other.count
            and same_optional(self.memory_per_device, other.memory_per_device)
            and same_optional(self.form_factor, other.form_factor)
            and same_optional(self.interconnect, other.interconnect)
        )

    def to_capabilities(self) -> List[CapEntry]:
        """The `accelerator.*` capability entries a host reports for these
        accelerators, in `accel_keys` order: vendor, the canonical model,
        count, memory per device in whole GiB (rounded down, so a host never
        claims more than it has), interconnect and form factor, leaving out
        what is not known."""
        var out = List[CapEntry]()
        out.append(CapEntry(String(ACCEL_VENDOR_KEY), String(self.vendor)))
        out.append(CapEntry(String(ACCEL_MODEL_KEY), String(self.model)))
        out.append(CapEntry(String(ACCEL_COUNT_KEY), String(self.count)))
        if self.memory_per_device:
            out.append(
                CapEntry(
                    String(ACCEL_MEMORY_GIB_KEY),
                    String(self.memory_per_device.value() // _GIB),
                )
            )
        if self.interconnect:
            out.append(
                CapEntry(
                    String(ACCEL_INTERCONNECT_KEY), String(self.interconnect.value())
                )
            )
        if self.form_factor:
            out.append(
                CapEntry(
                    String(ACCEL_FORM_FACTOR_KEY), self.form_factor.value().name()
                )
            )
        return out^

    @staticmethod
    def from_capabilities(
        capabilities: TextMap,
    ) raises AccelError -> Optional[Self]:
        """The accelerators a host's report states through its
        `accelerator.*` entries, or None when it names no model. The model is
        resolved as `accelerator_of` resolves it: a known variant's nominal
        memory and form factor come first, the entries' own after. A vendor
        left out is derived from the model (`vendor_of`); a count left out is
        zero. Raises the `AccelError` of the first entry whose value is not
        valid."""
        var read = AcceleratorNeed.from_capabilities(capabilities)
        if not read:
            return None
        var stated = read.value().copy()
        if not stated.model:
            return None
        var model = stated.model.value().copy()
        var resolved = model.canonical()
        var vendor = vendor_of(model)
        if stated.vendor:
            vendor = stated.vendor.value().copy()
        var memory = stated.memory_per_device
        var form_factor = stated.form_factor
        if resolved.variant:
            memory = Optional[UInt64](resolved.variant.value().memory_per_device)
            form_factor = Optional[FormFactor](resolved.variant.value().form_factor)
        return Optional[Self](
            Self(
                vendor=vendor^,
                model=resolved.model.copy(),
                variant=resolved.variant_spelling(model),
                count=stated.count,
                memory_per_device=memory,
                form_factor=form_factor,
                interconnect=stated.interconnect.copy(),
            )
        )


@fieldwise_init
struct AcceleratorMiss(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """The first part of an `AcceleratorNeed` that an `Accelerator` fails, in
    the order `AcceleratorNeed.met_by` checks them. Written as its variant
    name."""

    var _v: UInt8

    # Another vendor, or no accelerator.
    comptime Vendor = AcceleratorMiss(0)
    # Another model, or no accelerator.
    comptime Model = AcceleratorMiss(1)
    # Fewer devices.
    comptime Count = AcceleratorMiss(2)
    # Less memory per device, or memory not known.
    comptime Memory = AcceleratorMiss(3)
    # Another interconnect kind, a smaller domain, or none known.
    comptime Interconnect = AcceleratorMiss(4)
    # Another form factor, or none known.
    comptime FormFactor = AcceleratorMiss(5)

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
        """Writes the variant name."""
        if self._v == 0:
            writer.write("Vendor")
        elif self._v == 1:
            writer.write("Model")
        elif self._v == 2:
            writer.write("Count")
        elif self._v == 3:
            writer.write("Memory")
        elif self._v == 4:
            writer.write("Interconnect")
        else:
            writer.write("FormFactor")


@fieldwise_init
struct AcceleratorNeed(Copyable, Movable, Equatable):
    """What a request asks of the accelerators of its host. A field that is
    None matches anything; `count` is at least, and zero asks for none.

    `vendor` is the vendor. `model` is a family, or a full spelling that the
    alias table resolves to its family and pins to its variant. `count` is
    the least number of devices. `memory_per_device` is the least memory per
    device, in bytes. `interconnect` is the least interconnect.
    `form_factor` is the form factor."""

    var vendor: Optional[Vendor]
    var model: Optional[Model]
    var count: UInt32
    var memory_per_device: Optional[UInt64]
    var interconnect: Optional[Interconnect]
    var form_factor: Optional[FormFactor]

    @staticmethod
    def default() -> Self:
        """The need that states nothing: every field None, a count of zero."""
        return Self(
            vendor=None,
            model=None,
            count=UInt32(0),
            memory_per_device=None,
            interconnect=None,
            form_factor=None,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            same_optional(self.vendor, other.vendor)
            and same_optional(self.model, other.model)
            and self.count == other.count
            and same_optional(self.memory_per_device, other.memory_per_device)
            and same_optional(self.interconnect, other.interconnect)
            and same_optional(self.form_factor, other.form_factor)
        )

    def met_by(self, have: Optional[Accelerator]) raises AcceleratorMiss:
        """Whether `have` (already resolved, as `accelerator_of` builds it)
        serves this need, comparing in a fixed order (the order is part of the
        contract: the first miss is reported to clients): vendor (equal),
        model (the need's model resolved through the alias table, equal by
        canonical family), count (at least), memory per device (at least; an
        unknown memory fails a need that fixes one), interconnect (same kind,
        domain at least), form factor (equal). A field the need leaves None is
        not compared, so a need with nothing set and a count of zero is met by
        any host, with or without accelerators.

        A need whose model is a full spelling pins that variant: the memory
        per device must be exactly the variant's (and at least any memory the
        need also asks for), and the form factor the variant's (a form factor
        the need also names must match too, so a need naming another is met by
        nothing), so it is met only by that variant of the family, never by a
        larger or smaller one.

        Raises the first `AcceleratorMiss`."""
        var resolved = Optional[Resolved]()
        if self.model:
            resolved = Optional[Resolved](self.model.value().canonical())
        var pin = Optional[Variant]()
        if resolved:
            pin = resolved.value().variant.copy()

        var present = Bool(have)
        var have_count = UInt32(0)
        var have_memory = Optional[UInt64]()
        var have_form_factor = Optional[FormFactor]()
        var have_interconnect = Optional[Interconnect]()
        if present:
            have_count = have.value().count
            have_memory = have.value().memory_per_device
            have_form_factor = have.value().form_factor
            have_interconnect = have.value().interconnect.copy()

        if self.vendor:
            if not present or have.value().vendor != self.vendor.value():
                raise AcceleratorMiss.Vendor
        if resolved:
            if not present or have.value().model != resolved.value().model:
                raise AcceleratorMiss.Model
        if self.count > have_count:
            raise AcceleratorMiss.Count
        if self.memory_per_device:
            if not have_memory or have_memory.value() < self.memory_per_device.value():
                raise AcceleratorMiss.Memory
        if pin:
            if not have_memory or have_memory.value() != pin.value().memory_per_device:
                raise AcceleratorMiss.Memory
        if self.interconnect:
            if not have_interconnect or not have_interconnect.value().satisfies(
                self.interconnect.value()
            ):
                raise AcceleratorMiss.Interconnect
        if pin:
            if not have_form_factor or have_form_factor.value() != pin.value().form_factor:
                raise AcceleratorMiss.FormFactor
        if self.form_factor:
            if not have_form_factor or have_form_factor.value() != self.form_factor.value():
                raise AcceleratorMiss.FormFactor

    @staticmethod
    def booked(resources: Resources) -> Optional[Self]:
        """The need a booked GPU count and class state: that many devices of
        that model, the class resolved through the alias table when the need
        is compared. None when no GPU is booked or the class is not a model
        name (it is then matched by the class alone)."""
        var class_name = resources.gpu_class()
        if not class_name:
            return None
        var model = _model_or_none(class_name.value())
        if not model:
            return None
        var need = Self.default()
        need.model = model^
        var gpus = resources.gpus()
        if gpus > UInt64(UInt32.MAX):
            need.count = UInt32.MAX
        else:
            need.count = UInt32(gpus)
        return Optional[Self](need^)

    @staticmethod
    def requested(
        capabilities: TextMap, resources: Resources
    ) raises AccelError -> Optional[Self]:
        """The need a request states: its `accelerator.*` keys over the need
        its booked GPUs state (`booked`). A key narrows the booked need and
        never widens it: a model and a count the keys leave out are the
        booking's (so a booked full spelling keeps its variant pin beside
        `accelerator.vendor` alone); when both name a model, the narrower is
        kept (a booked full spelling over the family named by the key, and the
        reverse); and the count is the larger of the two (an
        `accelerator.count` of zero asks for no fewer than the booking).

        Raises the `AccelError` of the first key whose value is not valid, or
        `AccelError.ModelConflict` when the key's model and the booked class
        are of different families, or are two different variants of one."""
        var stated = Self.from_capabilities(capabilities)
        var booked = Self.booked(resources)
        if not stated:
            return booked^
        if not booked:
            return stated^
        var need = stated.value().copy()
        var narrowed = _narrower(need.model, booked.value().model)
        need.model = narrowed^
        if booked.value().count > need.count:
            need.count = booked.value().count
        return Optional[Self](need^)

    @staticmethod
    def from_capabilities(
        capabilities: TextMap,
    ) raises AccelError -> Optional[Self]:
        """The need the `accelerator.*` keys of `capabilities` state, or None
        when they name none. `accelerator.memory-gib` is whole GiB, at most
        `MAX_MEMORY_GIB`. Raises the `AccelError` of the first key whose value
        is not valid (the memory is read first, then the vendor, the model,
        the count, the interconnect and the form factor)."""
        var any_key = False
        for key in accel_keys():
            if capabilities.contains(key):
                any_key = True
        if not any_key:
            return None
        var memory = Optional[UInt64]()
        var memory_text = capabilities.get(String(ACCEL_MEMORY_GIB_KEY))
        if memory_text:
            var gib = parse_unsigned(memory_text.value(), UInt64.MAX)
            if not gib or gib.value() > MAX_MEMORY_GIB:
                raise AccelError.BadNumber(
                    String(ACCEL_MEMORY_GIB_KEY), memory_text.value().copy()
                )
            memory = Optional[UInt64](gib.value() * _GIB)
        var need = Self.default()
        need.memory_per_device = memory
        var vendor = capabilities.get(String(ACCEL_VENDOR_KEY))
        if vendor:
            need.vendor = Optional[Vendor](Vendor.parse(vendor.value()))
        var model = capabilities.get(String(ACCEL_MODEL_KEY))
        if model:
            need.model = Optional[Model](Model.parse(model.value()))
        var count = capabilities.get(String(ACCEL_COUNT_KEY))
        if count:
            var number = parse_unsigned(count.value(), UInt64(UInt32.MAX))
            if not number:
                raise AccelError.BadNumber(
                    String(ACCEL_COUNT_KEY), count.value().copy()
                )
            need.count = UInt32(number.value())
        var interconnect = capabilities.get(String(ACCEL_INTERCONNECT_KEY))
        if interconnect:
            need.interconnect = Optional[Interconnect](
                Interconnect.parse(interconnect.value())
            )
        var form_factor = capabilities.get(String(ACCEL_FORM_FACTOR_KEY))
        if form_factor:
            need.form_factor = Optional[FormFactor](
                FormFactor.parse(form_factor.value())
            )
        return Optional[Self](need^)

    def to_capabilities(self) -> List[CapEntry]:
        """The `accelerator.*` capability entries that state this need, in
        `accel_keys` order, leaving out every field that is None and a count
        of zero. Memory is written in whole GiB, rounded up, so it never asks
        for less than the need. A memory above `MAX_MEMORY_GIB` GiB, which no
        key can state, is written as the GiB it needs, which
        `from_capabilities` refuses: such a need is refused where it is read,
        never read as a smaller one."""
        var out = List[CapEntry]()
        if self.vendor:
            out.append(CapEntry(String(ACCEL_VENDOR_KEY), String(self.vendor.value())))
        if self.model:
            out.append(CapEntry(String(ACCEL_MODEL_KEY), String(self.model.value())))
        if self.count > 0:
            out.append(CapEntry(String(ACCEL_COUNT_KEY), String(self.count)))
        if self.memory_per_device:
            var bytes = self.memory_per_device.value()
            var gib = bytes // _GIB
            if bytes % _GIB != 0:
                gib += 1
            out.append(CapEntry(String(ACCEL_MEMORY_GIB_KEY), String(gib)))
        if self.interconnect:
            out.append(
                CapEntry(
                    String(ACCEL_INTERCONNECT_KEY), String(self.interconnect.value())
                )
            )
        if self.form_factor:
            out.append(
                CapEntry(
                    String(ACCEL_FORM_FACTOR_KEY), self.form_factor.value().name()
                )
            )
        return out^



def _model_or_none(text: String) -> Optional[Model]:
    """The model named `text`, or None when it is not a model name."""
    try:
        return Optional[Model](Model.parse(text))
    except:
        return None


def _narrower(
    stated: Optional[Model], booked: Optional[Model]
) raises AccelError -> Optional[Model]:
    """The narrower of a model a request's key names and the model its booked
    class names: either alone is kept; of one family, the one that spells a
    variant (the stated one when neither does or both spell the same variant).
    Raises `AccelError.ModelConflict` when they are of different families or
    name two different variants."""
    if not stated or not booked:
        if stated:
            return stated.copy()
        return booked.copy()
    var want = stated.value().canonical()
    var have = booked.value().canonical()
    var pins_differ = (
        Bool(want.variant)
        and Bool(have.variant)
        and want.variant.value() != have.variant.value()
    )
    if want.model != have.model or pins_differ:
        raise AccelError.ModelConflict(
            String(stated.value()), String(booked.value())
        )
    if not want.variant:
        return booked.copy()
    return stated.copy()



def accelerator_of(
    spelling: Model, count: UInt32, measured: Optional[UInt64]
) -> Accelerator:
    """The accelerators of `count` devices that a source spells `spelling`:
    the one way a host's, a hello's and an offer's accelerator is built. The
    model is the canonical family, the vendor is `vendor_of`, and the memory
    per device is the variant's nominal memory when the table knows the
    variant, else `measured` (the least any device reported; None when
    nothing was measured)."""
    var resolved = spelling.canonical()
    var memory = measured
    var form_factor = Optional[FormFactor]()
    if resolved.variant:
        memory = Optional[UInt64](resolved.variant.value().memory_per_device)
        form_factor = Optional[FormFactor](resolved.variant.value().form_factor)
    return Accelerator(
        vendor=vendor_of(spelling),
        model=resolved.model.copy(),
        variant=resolved.variant_spelling(spelling),
        count=count,
        memory_per_device=memory,
        form_factor=form_factor,
        interconnect=None,
    )
