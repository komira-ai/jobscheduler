# =============================================================================
# test_requirements_accel_api.mojo: a job's accelerator need as `Requirements`
# reads it from a request: the `accelerator.*` keys over the GPUs the request
# books, the refusals, and the lenient read.
#
# The ported cases of crates/js-types/tests/requirements_accel.rs, through the
# package root only.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    AccelError,
    AcceleratorNeed,
    Capabilities,
    ClassId,
    FormFactor,
    HostId,
    Interconnect,
    Model,
    Request,
    RequestError,
    Requirements,
    RequirementsError,
    Resources,
    Shape,
    Vendor,
)

comptime GIB = UInt64(1) << 30
comptime TIB = UInt64(1) << 40


def _caps(flat: List[String]) -> Capabilities:
    """The capabilities of a flat list of key, value, key, value, ..."""
    var out = Capabilities()
    var i = 0
    while i + 1 < len(flat):
        _ = out.insert(flat[i], flat[i + 1])
        i += 2
    return out^


def _request(flat: List[String]) raises -> Request:
    """A request for one `nvidia-a10` naming these capabilities."""
    return Request(
        class_=ClassId.new("whole-node"),
        resources=Resources.new(4000, 8, 1, Optional[String]("nvidia-a10")),
        capabilities=_caps(flat),
        max_wall_ns=UInt64(60_000_000_000),
        labels=Capabilities(),
        validation_run=Optional[String](),
        probe_host=Optional[HostId](),
    )


def _a10() raises -> AcceleratorNeed:
    """The need the test request's booked GPU states: one `nvidia-a10`."""
    var need = AcceleratorNeed.default()
    need.model = Optional[Model](Model.parse("nvidia-a10"))
    need.count = 1
    return need^


def _booking(
    gpus: UInt64, gpu_class: Optional[String], flat: List[String]
) raises -> Request:
    """A request booking `gpus` GPUs of `gpu_class` (none when it is None) and
    naming these capabilities."""
    var asked = _request(flat)
    asked.resources = Resources.new(4000, 8, gpus, gpu_class)
    return asked^


def _need_of(asked: Request) raises -> AcceleratorNeed:
    """The accelerator need `try_from_request` reads; the request must have one."""
    var read = Requirements.try_from_request(asked)
    assert_true(read.accelerator is not None, "the request states no need")
    return read.accelerator.value().copy()


def _model_is(need: AcceleratorNeed, text: String) -> Bool:
    return need.model is not None and String(need.model.value().as_str()) == text


def _refusal(asked: Request) -> Optional[RequirementsError]:
    try:
        _ = Requirements.try_from_request(asked)
    except e:
        return Optional[RequirementsError](e.copy())
    return Optional[RequirementsError]()


def _validation_refusal(asked: Request) -> Optional[RequestError]:
    try:
        _ = asked.validate()
    except e:
        return Optional[RequestError](e.copy())
    return Optional[RequestError]()


def _expect(asked: Request, want: RequirementsError) raises:
    var got = _refusal(asked)
    assert_true(got is not None, "the request was accepted")
    assert_equal(got.value(), want)


def _same_need(got: Optional[AcceleratorNeed], want: AcceleratorNeed) -> Bool:
    if not got:
        return False
    return got.value() == want


def _gpu_host(class_: String) raises -> Shape:
    var resources = Resources.new(64_000, TIB, 8, Optional[String](class_))
    return Shape.new(resources^, Capabilities())


def test_the_accelerator_comes_from_its_keys_or_the_booked_gpus() raises:
    var full = Requirements.try_from_request(
        _booking(
            4,
            Optional[String]("nvidia-a100-sxm4-80gb"),
            [
                "accelerator.vendor", "nvidia",
                "accelerator.model", "nvidia-a100-sxm4-80gb",
                "accelerator.count", "4",
                "accelerator.memory-gib", "80",
                "accelerator.interconnect", "nvlink-domain>=72",
                "accelerator.form-factor", "sxm",
            ],
        )
    )
    var want = AcceleratorNeed(
        vendor=Optional[Vendor](Vendor.parse("nvidia")),
        model=Optional[Model](Model.parse("nvidia-a100-sxm4-80gb")),
        count=UInt32(4),
        memory_per_device=Optional[UInt64](UInt64(80) * GIB),
        interconnect=Optional[Interconnect](Interconnect.new("nvlink-domain", 72)),
        form_factor=Optional[FormFactor](FormFactor.Sxm),
    )
    assert_true(_same_need(full.accelerator, want))
    var vendor_only = Requirements.try_from_request(
        _booking(0, Optional[String](), ["accelerator.vendor", "nvidia"])
    )
    var only = AcceleratorNeed.default()
    only.vendor = Optional[Vendor](Vendor.parse("nvidia"))
    assert_true(_same_need(vendor_only.accelerator, only))
    var read = Requirements.try_from_request(_request(List[String]()))
    assert_true(_same_need(read.accelerator, _a10()))
    var cpu_only = _request(List[String]())
    cpu_only.resources = Resources.new(1000, 1, 0, Optional[String]())
    assert_true(Requirements.from_request(cpu_only).accelerator is None)
    var odd_class = _request(List[String]())
    odd_class.resources = Resources.new(1000, 1, 2, Optional[String]("A100_X"))
    # A class that is not a model name is matched by the class alone.
    assert_true(Requirements.from_request(odd_class).accelerator is None)


def test_keys_beside_a_booking_narrow_its_need_and_keep_its_model() raises:
    var spelling = "nvidia-a100-sxm4-80gb"
    var booked = AcceleratorNeed.default()
    booked.model = Optional[Model](Model.parse(spelling))
    booked.count = 2
    var with_vendor = booked.copy()
    with_vendor.vendor = Optional[Vendor](Vendor.parse("nvidia"))
    assert_true(
        _need_of(
            _booking(2, Optional[String](spelling), ["accelerator.vendor", "nvidia"])
        )
        == with_vendor
    )
    var with_memory = booked.copy()
    with_memory.memory_per_device = Optional[UInt64](UInt64(80) * GIB)
    assert_true(
        _need_of(
            _booking(
                2, Optional[String](spelling), ["accelerator.memory-gib", "80"]
            )
        )
        == with_memory
    )
    assert_true(
        _need_of(
            _booking(2, Optional[String](spelling), ["accelerator.count", "2"])
        )
        == booked
    )
    assert_true(
        _need_of(
            _booking(2, Optional[String](spelling), ["accelerator.count", "0"])
        )
        == booked
    )
    assert_true(
        _need_of(_booking(2, Optional[String](spelling), List[String]())) == booked
    )


def test_a_model_key_never_widens_the_booked_model() raises:
    var a80 = String("nvidia-a100-sxm4-80gb")
    var a40 = String("nvidia-a100-sxm4-40gb")
    var family: List[String] = ["accelerator.model", "nvidia-a100"]
    var pinned = _booking(2, Optional[String](a80), family)
    _ = pinned.validate()
    assert_true(_model_is(_need_of(pinned), a80))
    assert_true(
        _gpu_host(a80).satisfies(pinned.resources, pinned.capabilities)
    )
    # The family key does not widen the booked 80 GiB variant.
    assert_false(
        _gpu_host(a40).satisfies(pinned.resources, pinned.capabilities)
    )
    var narrowed = _booking(
        2, Optional[String]("nvidia-a100"), ["accelerator.model", a80]
    )
    assert_true(_model_is(_need_of(narrowed), a80))
    assert_false(
        _gpu_host(a40).satisfies(narrowed.resources, narrowed.capabilities)
    )
    var booked_texts: List[String] = [String(a80), String("nvidia-a100")]
    var key_texts: List[String] = [String(a40), String("nvidia-h100")]
    for i in range(len(booked_texts)):
        var booked = booked_texts[i]
        var key = key_texts[i]
        var contradicted = _booking(
            2, Optional[String](booked), ["accelerator.model", key]
        )
        var conflict = AccelError.ModelConflict(key, booked)
        _expect(contradicted, RequirementsError.BadAccelerator(conflict.copy()))
        var refused = _validation_refusal(contradicted)
        assert_true(refused is not None)
        assert_equal(
            refused.value(),
            RequestError.Requirements(
                RequirementsError.BadAccelerator(conflict.copy())
            ),
        )
        assert_false(
            _gpu_host(booked).satisfies(
                contradicted.resources, contradicted.capabilities
            )
        )
        assert_equal(
            String(conflict),
            String("accelerator.model ")
            + String('"')
            + key
            + String('" contradicts the booked gpu_class ')
            + String('"')
            + booked
            + String('"'),
        )
    var same = _booking(2, Optional[String](a80), ["accelerator.model", a80])
    assert_true(_model_is(_need_of(same), a80))


def test_a_count_without_a_model_or_a_bad_key_is_refused() raises:
    var count_only: List[String] = [String("accelerator.count"), String("4")]
    _expect(
        _booking(0, Optional[String](), count_only),
        RequirementsError.CountWithoutModel(),
    )
    assert_equal(
        String(RequirementsError.CountWithoutModel()),
        "accelerator.model is required when accelerator.count is above zero",
    )
    var unbooked: List[String] = [String("accelerator.model"), String("nvidia-a100"), String("accelerator.count"), String("4")]
    _expect(
        _booking(0, Optional[String](), unbooked),
        RequirementsError.CountNotBooked(UInt32(4), UInt64(0)),
    )
    _expect(
        _request(count_only), RequirementsError.CountNotBooked(UInt32(4), UInt64(1))
    )
    assert_equal(
        String(RequirementsError.CountNotBooked(UInt32(4), UInt64(1))),
        "accelerator.count 4 is more than the 1 gpus the request books",
    )
    _ = Requirements.try_from_request(
        _booking(4, Optional[String]("nvidia-a100"), unbooked)
    )
    _ = Requirements.try_from_request(_request(["accelerator.count", "0"]))
    var keys: List[String] = [String("accelerator.vendor"), String("accelerator.model"), String("accelerator.count"), String("accelerator.memory-gib"), String("accelerator.interconnect"), String("accelerator.form-factor")]
    var values: List[String] = [String("NVIDIA"), String("a--b"), String("four"), String("-1"), String("nvlink"), String("oam")]
    var why: List[AccelError] = [AccelError.BadVendor("NVIDIA"), AccelError.BadModel("a--b"), AccelError.BadNumber(String("accelerator.count"), String("four")), AccelError.BadNumber(String("accelerator.memory-gib"), String("-1")), AccelError.BadInterconnect("nvlink"), AccelError.BadFormFactor("oam")]
    for i in range(len(keys)):
        _expect(
            _request([keys[i], values[i]]),
            RequirementsError.BadAccelerator(why[i].copy()),
        )
        assert_equal(
            String(RequirementsError.BadAccelerator(why[i].copy())),
            String("accelerator: ") + String(why[i]),
        )
        var lenient = Requirements.from_request(_request([keys[i], values[i]]))
        assert_true(_same_need(lenient.accelerator, _a10()), keys[i])
    var lenient = Requirements.from_request(_request(count_only))
    assert_true(_same_need(lenient.accelerator, _a10()))


def main() raises:
    test_the_accelerator_comes_from_its_keys_or_the_booked_gpus()
    test_keys_beside_a_booking_narrow_its_need_and_keep_its_model()
    test_a_model_key_never_widens_the_booked_model()
    test_a_count_without_a_model_or_a_bad_key_is_refused()
    print("test_requirements_accel_api: PASS")
