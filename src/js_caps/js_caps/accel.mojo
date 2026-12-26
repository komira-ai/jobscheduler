# =============================================================================
# accel.mojo: the accelerator vocabulary of design 3.8, as `js_caps` serves it
# to the agent, the provider packages and the server: the conversion of a
# request's accelerator into the booked GPUs and the `accelerator.*` keys.
#
# The port of `js_caps::accel` (crates/js-caps/src/accel.rs).
#
# The vocabulary itself (`Accelerator`, `AcceleratorNeed`, their comparison
# `AcceleratorNeed.met_by`, the alias table `aliases` and `families`,
# `Model.canonical`, `vendor_of`, `accelerator_of`) is defined in `js_types`,
# the lowest layer, and the root of this package re-exports it from there
# unchanged: there is no second copy. This module holds what only `js_caps`
# defines: `AcceleratorRequest`, `RequestNeed`, `RequestNeedError`,
# `request_need` and `check_stated`.
#
# `request_need` is the one conversion of a request's accelerator, the optional
# object of a lease body or a job, beside the `gpus` and `gpu_class` pair it
# may also carry, into the booked GPU count and class and the `accelerator.*`
# capability keys.
#
# What the port does differently from Rust:
#
#   - The `(&'static str, String)` pairs of the capability entries are
#     `js_types.CapEntry` values.
#   - `request_need` and `check_stated` take the optional class as an
#     `Optional[String]`, and the optional object as an
#     `Optional[AcceleratorRequest]`; the capabilities are a `TextMap`.
#   - The error of a field that is not valid holds the `AccelError`.
# =============================================================================

from js_types import (
    AccelError,
    AcceleratorNeed,
    CapEntry,
    FormFactor,
    Interconnect,
    Model,
    TextMap,
    Vendor,
)
from js_types._debug import debug_quoted

# Bytes in a GiB.
comptime _GIB: UInt64 = 1 << 30


@fieldwise_init
struct AcceleratorRequest(Copyable, Movable, Equatable):
    """A request's accelerator as its sender wrote it: the optional object of
    a lease body or a job. Every field is optional; a field left out matches
    anything."""

    # The vendor (`nvidia`).
    var vendor: Optional[String]
    # The model: a family (`nvidia-a100`) or a full spelling
    # (`nvidia-a100-sxm4-80gb`).
    var model: Optional[String]
    # The least number of devices.
    var count: Optional[UInt32]
    # The least memory per device, in whole GiB.
    var memory_per_device_gib: Optional[UInt32]
    # The least interconnect, `kind>=size`.
    var interconnect: Optional[String]
    # The form factor, `sxm` or `pcie`.
    var form_factor: Optional[String]

    @staticmethod
    def default() -> Self:
        """The object that names nothing."""
        return Self(
            vendor=None,
            model=None,
            count=None,
            memory_per_device_gib=None,
            interconnect=None,
            form_factor=None,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            _same(self.vendor, other.vendor)
            and _same(self.model, other.model)
            and _same(self.count, other.count)
            and _same(self.memory_per_device_gib, other.memory_per_device_gib)
            and _same(self.interconnect, other.interconnect)
            and _same(self.form_factor, other.form_factor)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct RequestNeed(Copyable, Movable, Equatable):
    """What a request books and requires once its accelerator is converted."""

    # The GPUs it books.
    var gpus: UInt64
    # The class of those GPUs, set exactly when `gpus` is above zero.
    var gpu_class: Optional[String]
    # The `accelerator.*` capability entries that state its need; empty when
    # it carries no accelerator object.
    var capabilities: List[CapEntry]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.gpus == other.gpus
            and _same(self.gpu_class, other.gpu_class)
            and self.capabilities == other.capabilities
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RequestNeedError(Copyable, Movable, Equatable, Writable):
    """Why a request's accelerator cannot be converted. Each names
    `accelerator`, the field a client sends. Built by the variant functions
    (`RequestNeedError.Field(error)`); each message is the Rust error's
    text."""

    var _tag: UInt8
    var _field: Optional[AccelError]
    # The model of `ModelDisagrees` the object names, or the model's text.
    var accelerator: String
    # The class of `ModelDisagrees` the pair names.
    var gpu_class: String
    # The count of `CountDisagrees` the object names.
    var count: UInt32
    # The count of `CountDisagrees` the pair books.
    var gpus: UInt64

    def __init__(
        out self,
        tag: UInt8,
        var field: Optional[AccelError],
        var accelerator: String,
        var gpu_class: String,
        count: UInt32,
        gpus: UInt64,
    ):
        self._tag = tag
        self._field = field^
        self.accelerator = accelerator^
        self.gpu_class = gpu_class^
        self.count = count
        self.gpus = gpus

    @staticmethod
    def Field(var error: AccelError) -> Self:
        """A field of the object is not valid."""
        return Self(0, Optional[AccelError](error^), String(""), String(""), 0, 0)

    @staticmethod
    def CountWithoutModel() -> Self:
        """The object asks for devices and names no model, so the GPUs it
        books would have no class."""
        return Self(1, None, String(""), String(""), 0, 0)

    @staticmethod
    def ModelDisagrees(var accelerator: String, var gpu_class: String) -> Self:
        """The object names another model than `gpu_class`."""
        return Self(2, None, accelerator^, gpu_class^, 0, 0)

    @staticmethod
    def CountDisagrees(accelerator: UInt32, gpus: UInt64) -> Self:
        """The object asks for another count than `gpus`."""
        return Self(3, None, String(""), String(""), accelerator, gpus)

    def is_field(self) -> Bool:
        """Whether this is `Field`."""
        return self._tag == 0

    def is_count_without_model(self) -> Bool:
        """Whether this is `CountWithoutModel`."""
        return self._tag == 1

    def is_model_disagrees(self) -> Bool:
        """Whether this is `ModelDisagrees`."""
        return self._tag == 2

    def is_count_disagrees(self) -> Bool:
        """Whether this is `CountDisagrees`."""
        return self._tag == 3

    def field(self) -> Optional[AccelError]:
        """The `AccelError` of `Field`; None for any other variant."""
        return self._field.copy()

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 0:
            return _same(self._field, other._field)
        if self._tag == 2:
            return (
                self.accelerator == other.accelerator
                and self.gpu_class == other.gpu_class
            )
        if self._tag == 3:
            return self.count == other.count and self.gpus == other.gpus
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message."""
        if self._tag == 0:
            writer.write("accelerator: ", self._field.value())
        elif self._tag == 1:
            writer.write(
                "accelerator.model is required when accelerator.count is above zero"
            )
        elif self._tag == 2:
            writer.write(
                "accelerator.model ",
                debug_quoted(self.accelerator),
                " names another model than gpu_class ",
                debug_quoted(self.gpu_class),
            )
        else:
            writer.write(
                "accelerator.count ",
                self.count,
                " differs from gpus ",
                self.gpus,
            )


def request_need(
    gpus: UInt64,
    gpu_class: Optional[String],
    body: Optional[AcceleratorRequest],
) raises RequestNeedError -> RequestNeed:
    """The need a request states, from the `gpus` and `gpu_class` pair it
    books and the accelerator object it may also carry:

    - Neither (no GPU, no object): nothing booked, no capability entry, as
      before.
    - The pair only: booked as it is, with no capability entry, so the request
      is stored and compared exactly as the previous release stores it.
      Matching derives the need from the pair (`AcceleratorNeed.booked`): the
      class is the model and `gpus` the count, so a full spelling pins its
      variant and a family matches every variant.
    - The object only: it books its count of its model (the class is the
      model as spelt); a count above zero needs a model.
    - Both: they must agree, the model by family and variant after resolution
      and the count exactly; the pair stays what is booked.

    Raises the `RequestNeedError` naming the field that is not valid or the
    disagreement."""
    if not body:
        return _booked(gpus, gpu_class)
    var need = _parse_object(body.value())
    var pair = gpus > 0 or Bool(gpu_class)
    if not pair:
        if need.count > 0 and not need.model:
            raise RequestNeedError.CountWithoutModel()
        var class_ = Optional[String]()
        if need.count > 0:
            class_ = Optional[String](String(need.model.value()))
        return RequestNeed(
            gpus=UInt64(need.count),
            gpu_class=class_^,
            capabilities=need.to_capabilities(),
        )
    var class_text = String("")
    if gpu_class:
        class_text = gpu_class.value()
    var booked_model = _model_of(class_text)
    if need.model:
        var model = need.model.value().copy()
        if not booked_model:
            raise RequestNeedError.ModelDisagrees(String(model), class_text.copy())
        if not (model.canonical() == booked_model.value().canonical()):
            raise RequestNeedError.ModelDisagrees(String(model), class_text.copy())
    elif booked_model:
        need.model = booked_model^
    var asked = body.value().count
    if Bool(asked) and UInt64(asked.value()) != gpus:
        raise RequestNeedError.CountDisagrees(asked.value(), gpus)
    if gpus > UInt64(UInt32.MAX):
        need.count = UInt32.MAX
    else:
        need.count = UInt32(gpus)
    return RequestNeed(
        gpus=gpus, gpu_class=gpu_class.copy(), capabilities=need.to_capabilities()
    )


def check_stated(
    capabilities: TextMap, gpus: UInt64, gpu_class: Optional[String]
) raises RequestNeedError:
    """Whether the `accelerator.*` capabilities a request names itself agree
    with the GPUs it books as `gpus` and `gpu_class`: by the rules of
    `request_need` for an object beside the pair, the stated model by family
    and variant and the stated count exactly. A request that books no GPU, or
    names no such capability, agrees. Raises the `RequestNeedError` naming a
    capability that is not valid or the disagreement."""
    var read = Optional[AcceleratorNeed]()
    try:
        read = AcceleratorNeed.from_capabilities(capabilities)
    except e:
        raise RequestNeedError.Field(e^)
    if not read:
        return
    var stated = read.take()
    var body = AcceleratorRequest.default()
    if stated.model:
        body.model = Optional[String](String(stated.model.value()))
    if stated.count > 0:
        body.count = Optional[UInt32](stated.count)
    if gpus > 0 or Bool(gpu_class):
        _ = request_need(gpus, gpu_class, Optional[AcceleratorRequest](body^))


def _booked(gpus: UInt64, gpu_class: Optional[String]) -> RequestNeed:
    """The need of a request that carries no body: the pair as it is."""
    return RequestNeed(
        gpus=gpus, gpu_class=gpu_class.copy(), capabilities=List[CapEntry]()
    )


def _model_of(text: String) -> Optional[Model]:
    """The model named `text`, or None when it is not a model name."""
    try:
        return Optional[Model](Model.parse(text))
    except:
        return None


def _parse_object(body: AcceleratorRequest) raises RequestNeedError -> AcceleratorNeed:
    """The need the object states, each field validated."""
    try:
        var need = AcceleratorNeed.default()
        if body.vendor:
            need.vendor = Optional[Vendor](Vendor.parse(body.vendor.value()))
        if body.model:
            need.model = Optional[Model](Model.parse(body.model.value()))
        if body.count:
            need.count = body.count.value()
        if body.memory_per_device_gib:
            need.memory_per_device = Optional[UInt64](
                UInt64(body.memory_per_device_gib.value()) * _GIB
            )
        if body.interconnect:
            need.interconnect = Optional[Interconnect](
                Interconnect.parse(body.interconnect.value())
            )
        if body.form_factor:
            need.form_factor = Optional[FormFactor](
                FormFactor.parse(body.form_factor.value())
            )
        return need^
    except e:
        raise RequestNeedError.Field(e^)


def _same[T: Equatable & Copyable & Movable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether both are None, or both hold equal values."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()
