# =============================================================================
# test_accel.mojo: what the accelerator vocabulary does beyond the cases of
# crates/js-types/tests/accel.rs (test_accel_api.mojo): the text of every
# error, the constants and the alias table, the need a booking states, the
# need a request states over its booking, and every refusal of the capability
# keys.
#
# crates/js-types/src/accel.rs has no `#[cfg(test)]` module; every test here is
# named for the behaviour it shows.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    ACCEL_COUNT_KEY,
    ACCEL_FORM_FACTOR_KEY,
    ACCEL_INTERCONNECT_KEY,
    ACCEL_KEYS_LEN,
    ACCEL_MEMORY_GIB_KEY,
    ACCEL_MODEL_KEY,
    ACCEL_VENDOR_KEY,
    APPLE_M,
    MAX_MEMORY_GIB,
    NVIDIA_A10,
    NVIDIA_A100,
    NVIDIA_B200,
    NVIDIA_H100,
    NVIDIA_RTX_A6000,
    AccelError,
    Accelerator,
    AcceleratorMiss,
    AcceleratorNeed,
    Alias,
    CapEntry,
    Family,
    FormFactor,
    Interconnect,
    Model,
    Resources,
    Vendor,
    accel_keys,
    accelerator_of,
    aliases,
    families,
    vendor_of,
)
from js_types.text_map import TextMap

comptime GIB: UInt64 = 1073741824


def _model(text: String) raises -> Model:
    return Model.parse(text)


def _vendor(text: String) raises -> Vendor:
    return Vendor.parse(text)


def _caps(flat: String) -> TextMap:
    """A map of `key|value|key|value|...`."""
    var pieces = List[String]()
    for piece in flat.split("|"):
        pieces.append(String(piece))
    var m = TextMap()
    var i = 0
    while i + 1 < len(pieces):
        _ = m.insert(pieces[i], pieces[i + 1])
        i += 2
    return m^


def _entries_map(entries: List[CapEntry]) -> TextMap:
    var m = TextMap()
    for entry in entries:
        _ = m.insert(entry.key, entry.value)
    return m^


def _need_error(caps: TextMap) -> Optional[AccelError]:
    try:
        _ = AcceleratorNeed.from_capabilities(caps)
    except e:
        return e.copy()
    return None


def _host_error(caps: TextMap) -> Optional[AccelError]:
    try:
        _ = Accelerator.from_capabilities(caps)
    except e:
        return e.copy()
    return None


def _requested_error(caps: TextMap, resources: Resources) -> Optional[AccelError]:
    try:
        _ = AcceleratorNeed.requested(caps, resources)
    except e:
        return e.copy()
    return None


def _booking(gpus: Int, class_name: String) raises -> Resources:
    return Resources.new(UInt64(0), UInt64(0), UInt64(gpus), class_name)


def _no_gpu() raises -> Resources:
    return Resources.new(UInt64(0), UInt64(0), UInt64(0), None)


def _is_error(got: Optional[AccelError], want: AccelError) -> Bool:
    return Bool(got) and got.value() == want


# ---- Errors -----------------------------------------------------------------


def test_every_error_prints_its_text() raises:
    assert_equal(
        String(AccelError.BadVendor("X")),
        "vendor must be 1 to 32 of a-z, 0-9 and '-', not \"X\"",
    )
    assert_equal(
        String(AccelError.BadModel("A b")),
        "model must be lower case letters and digits joined by single '-', not \"A b\"",
    )
    assert_equal(
        String(AccelError.BadInterconnect("nvlink")),
        'interconnect must be kind>=size, such as nvlink-domain>=72, not "nvlink"',
    )
    assert_equal(
        String(AccelError.BadFormFactor("oam")),
        'form factor must be sxm or pcie, not "oam"',
    )
    assert_equal(
        String(AccelError.ModelConflict("nvidia-h100", "nvidia-a100")),
        'accelerator.model "nvidia-h100" contradicts the booked gpu_class "nvidia-a100"',
    )
    assert_equal(
        String(AccelError.BadNumber("accelerator.count", "-1")),
        'accelerator.count must be a whole number, not "-1"',
    )


def test_an_error_text_quotes_its_value_as_rust_debug_does() raises:
    assert_equal(
        String(AccelError.BadVendor('a"b\\c')),
        "vendor must be 1 to 32 of a-z, 0-9 and '-', not \"a\\\"b\\\\c\"",
    )


def test_each_error_is_its_own_variant() raises:
    var vendor = AccelError.BadVendor("x")
    assert_true(vendor.is_bad_vendor())
    assert_false(vendor.is_bad_model())
    assert_true(AccelError.BadModel("x").is_bad_model())
    assert_true(AccelError.BadInterconnect("x").is_bad_interconnect())
    assert_true(AccelError.BadFormFactor("x").is_bad_form_factor())
    assert_true(AccelError.ModelConflict("a", "b").is_model_conflict())
    assert_true(AccelError.BadNumber("k", "v").is_bad_number())
    assert_false(AccelError.BadVendor("x") == AccelError.BadModel("x"))
    assert_false(AccelError.BadVendor("x") == AccelError.BadVendor("y"))
    assert_false(
        AccelError.ModelConflict("a", "b") == AccelError.ModelConflict("a", "c")
    )
    assert_false(
        AccelError.ModelConflict("a", "b") == AccelError.ModelConflict("c", "b")
    )
    assert_false(AccelError.BadNumber("k", "v") == AccelError.BadNumber("j", "v"))
    assert_false(AccelError.BadNumber("k", "v") == AccelError.BadNumber("k", "w"))


def test_a_miss_prints_its_variant_name() raises:
    assert_equal(String(AcceleratorMiss.Vendor), "Vendor")
    assert_equal(String(AcceleratorMiss.Model), "Model")
    assert_equal(String(AcceleratorMiss.Count), "Count")
    assert_equal(String(AcceleratorMiss.Memory), "Memory")
    assert_equal(String(AcceleratorMiss.Interconnect), "Interconnect")
    assert_equal(String(AcceleratorMiss.FormFactor), "FormFactor")
    assert_true(AcceleratorMiss.Vendor < AcceleratorMiss.Model)
    assert_true(AcceleratorMiss.Interconnect < AcceleratorMiss.FormFactor)


def test_a_form_factor_and_an_interconnect_print_their_request_syntax() raises:
    assert_equal(String(FormFactor.Sxm), "sxm")
    assert_equal(String(FormFactor.Pcie), "pcie")
    assert_equal(FormFactor.Sxm.name(), "sxm")
    assert_equal(FormFactor.Pcie.name(), "pcie")
    assert_true(FormFactor.Sxm < FormFactor.Pcie)
    assert_equal(String(Interconnect.new("nvlink", UInt32(0))), "nvlink>=0")


# ---- Constants and tables ---------------------------------------------------


def test_the_capability_keys_are_the_accelerator_dotted_names() raises:
    assert_equal(ACCEL_VENDOR_KEY, "accelerator.vendor")
    assert_equal(ACCEL_MODEL_KEY, "accelerator.model")
    assert_equal(ACCEL_COUNT_KEY, "accelerator.count")
    assert_equal(ACCEL_MEMORY_GIB_KEY, "accelerator.memory-gib")
    assert_equal(ACCEL_INTERCONNECT_KEY, "accelerator.interconnect")
    assert_equal(ACCEL_FORM_FACTOR_KEY, "accelerator.form-factor")
    var keys = accel_keys()
    assert_equal(ACCEL_KEYS_LEN, 6)
    assert_equal(len(keys), 6)
    assert_equal(keys[0], String(ACCEL_VENDOR_KEY))
    assert_equal(keys[1], String(ACCEL_MODEL_KEY))
    assert_equal(keys[2], String(ACCEL_COUNT_KEY))
    assert_equal(keys[3], String(ACCEL_MEMORY_GIB_KEY))
    assert_equal(keys[4], String(ACCEL_INTERCONNECT_KEY))
    assert_equal(keys[5], String(ACCEL_FORM_FACTOR_KEY))


def test_the_largest_memory_key_is_the_most_whole_gib_that_fit_64_bits() raises:
    assert_equal(MAX_MEMORY_GIB, UInt64(17179869183))
    assert_equal(MAX_MEMORY_GIB, (UInt64(1) << 34) - 1)
    # Its bytes fit, the next GiB's do not.
    assert_true(MAX_MEMORY_GIB * GIB <= UInt64.MAX)
    assert_true(UInt64.MAX - MAX_MEMORY_GIB * GIB < GIB)


def test_the_vendor_and_family_constants_are_the_table_names() raises:
    assert_equal(String(Vendor.NVIDIA), "nvidia")
    assert_equal(String(Vendor.APPLE), "apple")
    assert_equal(String(Vendor.UNKNOWN), "unknown")
    assert_equal(String(APPLE_M), "apple-m")
    assert_equal(String(NVIDIA_A10), "nvidia-a10")
    assert_equal(String(NVIDIA_A100), "nvidia-a100")
    assert_equal(String(NVIDIA_B200), "nvidia-b200")
    assert_equal(String(NVIDIA_H100), "nvidia-h100")
    assert_equal(String(NVIDIA_RTX_A6000), "nvidia-rtx-a6000")


def test_the_family_table_is_sorted_and_names_each_vendor() raises:
    var table = families()
    assert_equal(len(table), 6)
    for i in range(len(table) - 1):
        assert_true(table[i].name < table[i + 1].name)
    assert_equal(table[0].name, String(APPLE_M))
    assert_equal(table[0].vendor, String(Vendor.APPLE))
    assert_equal(table[1].name, String(NVIDIA_A10))
    assert_equal(table[2].name, String(NVIDIA_A100))
    assert_equal(table[3].name, String(NVIDIA_B200))
    assert_equal(table[4].name, String(NVIDIA_H100))
    assert_equal(table[5].name, String(NVIDIA_RTX_A6000))
    for i in range(1, len(table)):
        assert_equal(table[i].vendor, String(Vendor.NVIDIA))


def test_the_alias_table_is_sorted_and_each_row_names_a_family() raises:
    var table = aliases()
    var names = families()
    assert_equal(len(table), 5)
    for i in range(len(table) - 1):
        assert_true(table[i].spelling < table[i + 1].spelling)
    for row in table:
        var found = False
        for family in names:
            if family.name == row.family:
                found = True
        assert_true(found)
        # A spelling is a valid model, and resolves to its own row.
        var resolved = _model(row.spelling).canonical()
        assert_equal(resolved.model.as_str(), row.family)
        assert_true(resolved.known)
        assert_equal(resolved.variant.value().memory_per_device, row.memory_gib * GIB)
        assert_true(resolved.variant.value().form_factor == row.form_factor)


def test_the_alias_rows_state_their_memory_and_form_factor() raises:
    var table = aliases()
    assert_equal(table[0].spelling, "nvidia-a100-pcie-40gb")
    assert_equal(table[0].memory_gib, UInt64(40))
    assert_true(table[0].form_factor == FormFactor.Pcie)
    assert_equal(table[1].spelling, "nvidia-a100-sxm4-40gb")
    assert_equal(table[1].memory_gib, UInt64(40))
    assert_true(table[1].form_factor == FormFactor.Sxm)
    assert_equal(table[2].spelling, "nvidia-a100-sxm4-80gb")
    assert_equal(table[2].memory_gib, UInt64(80))
    assert_equal(table[3].spelling, "nvidia-h100-80gb-hbm3")
    assert_equal(table[3].family, String(NVIDIA_H100))
    assert_true(table[3].form_factor == FormFactor.Sxm)
    assert_equal(table[4].spelling, "nvidia-h100-pcie")
    assert_true(table[4].form_factor == FormFactor.Pcie)


def test_a_family_name_is_known_and_has_no_variant() raises:
    for family in families():
        var resolved = _model(family.name).canonical()
        assert_true(resolved.known)
        assert_false(Bool(resolved.variant))
        assert_equal(resolved.model.as_str(), family.name)
    assert_equal(vendor_of(_model("nvidia-rtx-a6000")).as_str(), "nvidia")


def test_a_name_between_two_rows_or_past_the_table_is_unknown() raises:
    var cases = List[String]()
    cases.append(String("a"))
    cases.append(String("zzz"))
    cases.append(String("nvidia-a100-pcie"))
    cases.append(String("nvidia-h100-pcie-x"))
    cases.append(String("apple"))
    for text in cases:
        var resolved = _model(text).canonical()
        assert_false(resolved.known)
        assert_false(Bool(resolved.variant))


def test_the_vendor_of_an_unknown_name_with_a_bad_first_word_is_unknown() raises:
    # A first word of 32 characters is a vendor, one of 33 is not.
    var word32 = String("")
    for _ in range(32):
        word32 += "v"
    assert_equal(vendor_of(_model(word32 + "-x")).as_str(), word32)
    assert_equal(vendor_of(_model(word32 + "v-x")).as_str(), String(Vendor.UNKNOWN))
    assert_equal(vendor_of(_model("x-y-z")).as_str(), "x")


# ---- Building an accelerator ------------------------------------------------


def test_a_family_name_builds_without_a_variant() raises:
    var a = accelerator_of(_model("nvidia-a100"), UInt32(3), None)
    assert_equal(a.model.as_str(), "nvidia-a100")
    assert_false(Bool(a.variant))
    assert_false(Bool(a.form_factor))
    assert_false(Bool(a.interconnect))
    assert_equal(a.count, UInt32(3))
    assert_equal(a.vendor.as_str(), "nvidia")


def test_a_variant_spelling_builds_with_its_pin_and_form_factor() raises:
    var a = accelerator_of(_model("nvidia-a100-pcie-40gb"), UInt32(1), None)
    assert_equal(a.model.as_str(), "nvidia-a100")
    assert_equal(a.variant.value().as_str(), "nvidia-a100-pcie-40gb")
    assert_true(a.memory_per_device.value() == 40 * GIB)
    assert_true(a.form_factor.value() == FormFactor.Pcie)


# ---- The need a booking states ----------------------------------------------


def test_a_booked_class_is_a_need_of_that_model_and_count() raises:
    var need = AcceleratorNeed.booked(_booking(2, "nvidia-a100")).value().copy()
    assert_equal(need.model.value().as_str(), "nvidia-a100")
    assert_equal(need.count, UInt32(2))
    assert_false(Bool(need.vendor))
    assert_false(Bool(need.memory_per_device))
    assert_false(Bool(need.interconnect))
    assert_false(Bool(need.form_factor))


def test_no_booked_gpu_states_no_need() raises:
    assert_false(Bool(AcceleratorNeed.booked(_no_gpu())))


def test_a_booked_class_that_is_not_a_model_name_states_no_need() raises:
    assert_false(Bool(AcceleratorNeed.booked(_booking(1, "A100"))))
    assert_false(Bool(AcceleratorNeed.booked(_booking(1, "a--b"))))
    assert_false(Bool(AcceleratorNeed.booked(_booking(1, "nvidia a100"))))


def test_a_booked_count_past_32_bits_saturates() raises:
    var need = AcceleratorNeed.booked(_booking(1, "nvidia-a100")).value().copy()
    assert_equal(need.count, UInt32(1))
    var huge = Resources.new(
        UInt64(0), UInt64(0), UInt64(1) << 32, String("nvidia-a100")
    )
    assert_equal(AcceleratorNeed.booked(huge).value().count, UInt32.MAX)
    var edge = Resources.new(
        UInt64(0), UInt64(0), UInt64(UInt32.MAX), String("nvidia-a100")
    )
    assert_equal(AcceleratorNeed.booked(edge).value().count, UInt32.MAX)


def test_a_booked_full_spelling_is_kept_as_the_model() raises:
    var need = AcceleratorNeed.booked(_booking(1, "nvidia-a100-sxm4-80gb")).value().copy()
    assert_equal(need.model.value().as_str(), "nvidia-a100-sxm4-80gb")


# ---- The need a request states ----------------------------------------------


def test_a_request_with_no_keys_and_no_gpu_states_no_need() raises:
    assert_false(Bool(AcceleratorNeed.requested(TextMap(), _no_gpu())))
    assert_false(Bool(AcceleratorNeed.requested(_caps("os|linux"), _no_gpu())))


def test_a_request_with_no_keys_states_its_booking() raises:
    var need = AcceleratorNeed.requested(TextMap(), _booking(2, "nvidia-h100")).value().copy()
    assert_equal(need.model.value().as_str(), "nvidia-h100")
    assert_equal(need.count, UInt32(2))


def test_a_request_with_keys_and_no_gpu_states_its_keys() raises:
    var need = AcceleratorNeed.requested(
        _caps("accelerator.vendor|nvidia|accelerator.count|4"), _no_gpu()
    ).value().copy()
    assert_equal(need.vendor.value().as_str(), "nvidia")
    assert_equal(need.count, UInt32(4))
    assert_false(Bool(need.model))


def test_a_key_narrows_the_booking_and_a_vendor_alone_keeps_its_variant_pin() raises:
    var need = AcceleratorNeed.requested(
        _caps("accelerator.vendor|nvidia"), _booking(2, "nvidia-a100-sxm4-80gb")
    ).value().copy()
    assert_equal(need.vendor.value().as_str(), "nvidia")
    assert_equal(need.model.value().as_str(), "nvidia-a100-sxm4-80gb")
    assert_equal(need.count, UInt32(2))


def test_the_count_is_the_larger_of_the_key_and_the_booking() raises:
    var booked = _booking(2, "nvidia-a100")
    var more = AcceleratorNeed.requested(_caps("accelerator.count|8"), booked).value().copy()
    assert_equal(more.count, UInt32(8))
    var zero = AcceleratorNeed.requested(_caps("accelerator.count|0"), booked).value().copy()
    assert_equal(zero.count, UInt32(2))
    var equal = AcceleratorNeed.requested(_caps("accelerator.count|2"), booked).value().copy()
    assert_equal(equal.count, UInt32(2))


def test_the_narrower_of_two_models_of_one_family_is_the_variant() raises:
    # A booked full spelling over the family the key names.
    var over_family = AcceleratorNeed.requested(
        _caps("accelerator.model|nvidia-a100"), _booking(1, "nvidia-a100-sxm4-80gb")
    ).value().copy()
    assert_equal(over_family.model.value().as_str(), "nvidia-a100-sxm4-80gb")
    # The full spelling the key names over the booked family.
    var over_booked = AcceleratorNeed.requested(
        _caps("accelerator.model|nvidia-a100-sxm4-80gb"), _booking(1, "nvidia-a100")
    ).value().copy()
    assert_equal(over_booked.model.value().as_str(), "nvidia-a100-sxm4-80gb")
    # Two families, or two spellings of the same variant, keep the stated one.
    var same_family = AcceleratorNeed.requested(
        _caps("accelerator.model|nvidia-a100"), _booking(1, "nvidia-a100")
    ).value().copy()
    assert_equal(same_family.model.value().as_str(), "nvidia-a100")
    var same_variant = AcceleratorNeed.requested(
        _caps("accelerator.model|nvidia-a100-sxm4-80gb"),
        _booking(1, "nvidia-a100-sxm4-80gb"),
    ).value().copy()
    assert_equal(same_variant.model.value().as_str(), "nvidia-a100-sxm4-80gb")


def test_a_key_model_of_another_family_than_the_booking_is_a_conflict() raises:
    var err = _requested_error(
        _caps("accelerator.model|nvidia-h100"), _booking(1, "nvidia-a100")
    )
    assert_true(_is_error(err, AccelError.ModelConflict("nvidia-h100", "nvidia-a100")))
    assert_equal(
        String(err.value()),
        'accelerator.model "nvidia-h100" contradicts the booked gpu_class "nvidia-a100"',
    )


def test_two_different_variants_of_one_family_are_a_conflict() raises:
    var err = _requested_error(
        _caps("accelerator.model|nvidia-a100-sxm4-40gb"),
        _booking(1, "nvidia-a100-sxm4-80gb"),
    )
    assert_true(
        _is_error(
            err,
            AccelError.ModelConflict("nvidia-a100-sxm4-40gb", "nvidia-a100-sxm4-80gb"),
        )
    )


def test_a_model_the_table_does_not_know_conflicts_with_another_name() raises:
    var err = _requested_error(
        _caps("accelerator.model|nvidia-gb300"), _booking(1, "nvidia-gb301")
    )
    assert_true(Bool(err) and err.value().is_model_conflict())
    var same = AcceleratorNeed.requested(
        _caps("accelerator.model|nvidia-gb300"), _booking(1, "nvidia-gb300")
    ).value().copy()
    assert_equal(same.model.value().as_str(), "nvidia-gb300")


def test_a_bad_key_of_a_request_is_refused_before_the_booking_is_read() raises:
    var err = _requested_error(_caps("accelerator.vendor|NVIDIA"), _no_gpu())
    assert_true(_is_error(err, AccelError.BadVendor("NVIDIA")))
    var booked = _requested_error(
        _caps("accelerator.count|many"), _booking(1, "nvidia-a100")
    )
    assert_true(_is_error(booked, AccelError.BadNumber("accelerator.count", "many")))


# ---- Reading the capability keys --------------------------------------------


def test_a_count_key_alone_states_a_need_of_that_count() raises:
    var need = AcceleratorNeed.from_capabilities(_caps("accelerator.count|3")).value().copy()
    assert_equal(need.count, UInt32(3))
    assert_false(Bool(need.vendor))
    assert_false(Bool(need.model))
    assert_false(Bool(need.memory_per_device))


def test_a_need_without_a_count_key_asks_for_none() raises:
    var need = AcceleratorNeed.from_capabilities(
        _caps("accelerator.vendor|nvidia")
    ).value().copy()
    assert_equal(need.count, UInt32(0))


def test_each_key_is_read_into_its_field() raises:
    var need = AcceleratorNeed.from_capabilities(
        _caps(
            "accelerator.vendor|amd|accelerator.model|amd-mi300x|accelerator.count|1"
            + "|accelerator.memory-gib|192|accelerator.interconnect|xgmi>=8"
            + "|accelerator.form-factor|sxm"
        )
    ).value().copy()
    assert_equal(need.vendor.value().as_str(), "amd")
    assert_equal(need.model.value().as_str(), "amd-mi300x")
    assert_equal(need.count, UInt32(1))
    assert_true(need.memory_per_device.value() == 192 * GIB)
    assert_equal(String(need.interconnect.value()), "xgmi>=8")
    assert_true(need.form_factor.value() == FormFactor.Sxm)


def test_a_count_is_a_whole_number_of_32_bits() raises:
    var top = AcceleratorNeed.from_capabilities(
        _caps("accelerator.count|4294967295")
    ).value().copy()
    assert_equal(top.count, UInt32.MAX)
    var bad = List[String]()
    bad.append(String("4294967296"))
    bad.append(String("-1"))
    bad.append(String(""))
    bad.append(String("1.5"))
    bad.append(String("x"))
    for text in bad:
        var m = TextMap()
        _ = m.insert(String("accelerator.count"), text)
        assert_true(_is_error(_need_error(m), AccelError.BadNumber("accelerator.count", text)))


def test_a_memory_key_is_whole_gib() raises:
    var zero = AcceleratorNeed.from_capabilities(
        _caps("accelerator.memory-gib|0")
    ).value().copy()
    assert_true(zero.memory_per_device.value() == UInt64(0))
    var bad = List[String]()
    bad.append(String("-1"))
    bad.append(String(""))
    bad.append(String("1.5"))
    bad.append(String("18446744073709551616"))
    for text in bad:
        var m = TextMap()
        _ = m.insert(String("accelerator.memory-gib"), text)
        assert_true(
            _is_error(_need_error(m), AccelError.BadNumber("accelerator.memory-gib", text))
        )


def test_each_key_refuses_its_own_bad_value() raises:
    assert_true(
        _is_error(
            _need_error(_caps("accelerator.vendor|")), AccelError.BadVendor("")
        )
    )
    assert_true(
        _is_error(
            _need_error(_caps("accelerator.model|A--b")), AccelError.BadModel("A--b")
        )
    )
    assert_true(
        _is_error(
            _need_error(_caps("accelerator.interconnect|nvlink")),
            AccelError.BadInterconnect("nvlink"),
        )
    )
    assert_true(
        _is_error(
            _need_error(_caps("accelerator.form-factor|oam")),
            AccelError.BadFormFactor("oam"),
        )
    )


def test_the_first_bad_key_is_the_one_refused() raises:
    # The memory is read first, then the vendor, the model, the count, the
    # interconnect and the form factor.
    var both = _need_error(
        _caps("accelerator.vendor|X|accelerator.count|y|accelerator.memory-gib|z")
    )
    assert_true(_is_error(both, AccelError.BadNumber("accelerator.memory-gib", "z")))
    var vendor_first = _need_error(
        _caps("accelerator.vendor|X|accelerator.count|y")
    )
    assert_true(_is_error(vendor_first, AccelError.BadVendor("X")))


# ---- Writing the capability keys --------------------------------------------


def test_a_need_writes_only_what_it_states() raises:
    var need = AcceleratorNeed.default()
    need.count = UInt32(1)
    var entries = need.to_capabilities()
    assert_equal(len(entries), 1)
    assert_equal(entries[0].key, "accelerator.count")
    assert_equal(entries[0].value, "1")
    need.form_factor = FormFactor.Sxm
    need.interconnect = Interconnect.new("nvlink-domain", UInt32(72))
    need.vendor = _vendor("nvidia")
    need.model = _model("nvidia-a100")
    var all = need.to_capabilities()
    assert_equal(len(all), 5)
    assert_equal(all[0].key, "accelerator.vendor")
    assert_equal(all[0].value, "nvidia")
    assert_equal(all[1].key, "accelerator.model")
    assert_equal(all[1].value, "nvidia-a100")
    assert_equal(all[2].key, "accelerator.count")
    assert_equal(all[3].key, "accelerator.interconnect")
    assert_equal(all[3].value, "nvlink-domain>=72")
    assert_equal(all[4].key, "accelerator.form-factor")
    assert_equal(all[4].value, "sxm")


def test_a_need_memory_rounds_up_to_whole_gib() raises:
    var cases = List[UInt64]()
    cases.append(UInt64(0))
    cases.append(UInt64(1))
    cases.append(GIB - 1)
    cases.append(GIB)
    cases.append(GIB + 1)
    var want = List[String]()
    want.append(String("0"))
    want.append(String("1"))
    want.append(String("1"))
    want.append(String("1"))
    want.append(String("2"))
    for i in range(len(cases)):
        var need = AcceleratorNeed.default()
        need.memory_per_device = cases[i]
        assert_equal(need.to_capabilities()[0].value, want[i])
    var most = AcceleratorNeed.default()
    most.memory_per_device = UInt64.MAX
    assert_equal(most.to_capabilities()[0].value, String(MAX_MEMORY_GIB + 1))


def test_a_host_reports_every_known_field_in_key_order() raises:
    var host = Accelerator(
        vendor=_vendor("nvidia"),
        model=_model("nvidia-a100"),
        variant=_model("nvidia-a100-sxm4-80gb"),
        count=UInt32(0),
        memory_per_device=80 * GIB + 5,
        form_factor=FormFactor.Pcie,
        interconnect=Interconnect.new("nvlink-domain", UInt32(8)),
    )
    var entries = host.to_capabilities()
    var keys = accel_keys()
    assert_equal(len(entries), 6)
    for i in range(6):
        assert_equal(entries[i].key, keys[i])
    assert_equal(entries[0].value, "nvidia")
    assert_equal(entries[1].value, "nvidia-a100")
    # A count of zero is still reported: a host states how many it has.
    assert_equal(entries[2].value, "0")
    # Memory rounds down: a host never claims more than it has.
    assert_equal(entries[3].value, "80")
    assert_equal(entries[4].value, "nvlink-domain>=8")
    assert_equal(entries[5].value, "pcie")


def test_a_host_leaves_out_what_it_does_not_know() raises:
    var host = accelerator_of(_model("nvidia-gb300"), UInt32(4), None)
    var entries = host.to_capabilities()
    assert_equal(len(entries), 3)
    assert_equal(entries[0].key, "accelerator.vendor")
    assert_equal(entries[1].key, "accelerator.model")
    assert_equal(entries[2].key, "accelerator.count")
    assert_equal(entries[2].value, "4")


# ---- Reading a host's report ------------------------------------------------


def test_a_report_with_no_model_states_no_accelerator() raises:
    assert_false(
        Bool(
            Accelerator.from_capabilities(
                _caps("accelerator.vendor|nvidia|accelerator.memory-gib|80")
            )
        )
    )


def test_a_report_with_a_bad_entry_is_refused_naming_it() raises:
    assert_true(
        _is_error(
            _host_error(_caps("accelerator.model|nvidia-a100|accelerator.count|x")),
            AccelError.BadNumber("accelerator.count", "x"),
        )
    )
    assert_true(
        _is_error(
            _host_error(_caps("accelerator.form-factor|oam")),
            AccelError.BadFormFactor("oam"),
        )
    )


def test_a_report_takes_a_known_variants_facts_before_its_own_entries() raises:
    var host = Accelerator.from_capabilities(
        _caps(
            "accelerator.model|nvidia-a100-sxm4-80gb|accelerator.memory-gib|10"
            + "|accelerator.form-factor|pcie"
        )
    ).value().copy()
    assert_true(host.memory_per_device.value() == 80 * GIB)
    assert_true(host.form_factor.value() == FormFactor.Sxm)


def test_a_report_of_a_family_or_unknown_name_keeps_its_own_entries() raises:
    var host = Accelerator.from_capabilities(
        _caps(
            "accelerator.model|nvidia-gb300|accelerator.memory-gib|279"
            + "|accelerator.form-factor|pcie|accelerator.interconnect|nvlink-domain>=72"
            + "|accelerator.count|4"
        )
    ).value().copy()
    assert_equal(host.model.as_str(), "nvidia-gb300")
    assert_false(Bool(host.variant))
    assert_true(host.memory_per_device.value() == 279 * GIB)
    assert_true(host.form_factor.value() == FormFactor.Pcie)
    assert_equal(String(host.interconnect.value()), "nvlink-domain>=72")
    assert_equal(host.vendor.as_str(), "nvidia")
    var family = Accelerator.from_capabilities(
        _caps("accelerator.model|nvidia-a100|accelerator.count|1")
    ).value().copy()
    assert_false(Bool(family.variant))
    assert_false(Bool(family.memory_per_device))
    assert_false(Bool(family.form_factor))


def test_a_report_vendor_entry_wins_over_the_derived_one_and_count_defaults_to_zero() raises:
    var host = Accelerator.from_capabilities(
        _caps("accelerator.model|nvidia-a100|accelerator.vendor|other")
    ).value().copy()
    assert_equal(host.vendor.as_str(), "other")
    assert_equal(host.count, UInt32(0))


def test_a_report_of_an_undashed_class_has_vendor_unknown() raises:
    var host = Accelerator.from_capabilities(_caps("accelerator.model|a100")).value().copy()
    assert_equal(host.vendor.as_str(), String(Vendor.UNKNOWN))


# ---- Comparison edges -------------------------------------------------------


def test_an_accelerator_equals_one_with_the_same_fields() raises:
    var a = accelerator_of(_model("nvidia-a100-sxm4-80gb"), UInt32(2), None)
    var b = accelerator_of(_model("nvidia-a100-sxm4-80gb"), UInt32(2), None)
    assert_true(a == b)
    b.count = UInt32(3)
    assert_false(a == b)


def test_a_vendor_and_a_model_order_by_their_text() raises:
    assert_true(_vendor("amd") < _vendor("nvidia"))
    assert_true(_model("a") < _model("b"))
    assert_true(_vendor("a") == _vendor("a"))
    assert_false(_model("a") == _model("b"))


def test_a_need_equals_one_with_the_same_fields() raises:
    var a = AcceleratorNeed.default()
    var b = AcceleratorNeed.default()
    assert_true(a == b)
    b.count = UInt32(1)
    assert_false(a == b)
    assert_equal(a.count, UInt32(0))
    assert_false(Bool(a.vendor))


# ---- Whole numbers, orderings and table rows --------------------------------


def test_a_whole_number_may_carry_one_leading_plus_as_rust_reads_it() raises:
    var plus = AcceleratorNeed.from_capabilities(_caps("accelerator.count|+3")).value().copy()
    assert_equal(plus.count, UInt32(3))
    var gib = AcceleratorNeed.from_capabilities(
        _caps("accelerator.memory-gib|+2")
    ).value().copy()
    assert_true(gib.memory_per_device.value() == 2 * GIB)
    var size = Interconnect.parse("nvlink>=+8")
    assert_equal(size.size(), UInt32(8))
    var bad = List[String]()
    bad.append(String("+"))
    bad.append(String("++1"))
    bad.append(String("+-1"))
    bad.append(String(" 1"))
    for text in bad:
        var m = TextMap()
        _ = m.insert(String("accelerator.count"), text)
        assert_true(_is_error(_need_error(m), AccelError.BadNumber("accelerator.count", text)))


def test_an_interconnect_orders_by_kind_then_size() raises:
    var a8 = Interconnect.new("a", UInt32(8))
    var a9 = Interconnect.new("a", UInt32(9))
    var b1 = Interconnect.new("b", UInt32(1))
    assert_true(a8 < a9)
    assert_true(a9 < b1)
    assert_true(a8 <= a8)
    assert_true(b1 > a9)
    assert_true(b1 >= b1)
    assert_false(a9 < a8)
    assert_true(a8 != a9)
    assert_true(a8 == Interconnect.new("a", UInt32(8)))


def test_vendors_models_and_form_factors_compare_in_every_direction() raises:
    assert_true(_vendor("a") <= _vendor("a"))
    assert_true(_vendor("b") > _vendor("a"))
    assert_true(_vendor("b") >= _vendor("a"))
    assert_true(_vendor("a") != _vendor("b"))
    assert_true(_model("b") > _model("a"))
    assert_true(_model("b") >= _model("b"))
    assert_true(_model("a") <= _model("b"))
    assert_true(_model("a") != _model("b"))
    assert_true(FormFactor.Pcie > FormFactor.Sxm)
    assert_true(FormFactor.Pcie >= FormFactor.Pcie)
    assert_true(FormFactor.Sxm <= FormFactor.Pcie)
    assert_true(FormFactor.Sxm != FormFactor.Pcie)
    assert_true(AcceleratorMiss.Count > AcceleratorMiss.Model)
    assert_true(AcceleratorMiss.Count >= AcceleratorMiss.Count)
    assert_true(AcceleratorMiss.Count <= AcceleratorMiss.Memory)
    assert_true(AcceleratorMiss.Count != AcceleratorMiss.Memory)
    assert_true(AcceleratorMiss.Count == AcceleratorMiss.Count)


def test_table_rows_and_entries_compare_by_every_field() raises:
    var rows = aliases()
    var other = rows[0].copy()
    assert_true(rows[0] == other)
    other.memory_gib = UInt64(41)
    assert_false(rows[0] == other)
    other = rows[0].copy()
    other.form_factor = FormFactor.Sxm
    assert_false(rows[0] == other)
    other = rows[0].copy()
    other.family = String("x")
    assert_false(rows[0] == other)
    other = rows[0].copy()
    other.spelling = String("x")
    assert_false(rows[0] == other)
    var fams = families()
    assert_true(fams[0] == fams[0].copy())
    assert_false(fams[0] == fams[1])
    var apple = Family(String("a"), String("v"))
    assert_false(apple == Family(String("a"), String("w")))
    assert_true(CapEntry(String("k"), String("v")) == CapEntry(String("k"), String("v")))
    assert_false(CapEntry(String("k"), String("v")) == CapEntry(String("k"), String("w")))
    assert_false(CapEntry(String("k"), String("v")) == CapEntry(String("j"), String("v")))


def test_a_resolved_name_equals_one_with_the_same_facts() raises:
    var a = _model("nvidia-a100-sxm4-80gb").canonical()
    var b = _model("nvidia-a100-sxm4-80gb").canonical()
    assert_true(a == b)
    assert_false(a == _model("nvidia-a100-sxm4-40gb").canonical())
    assert_false(a == _model("nvidia-a100").canonical())
    assert_false(a == _model("nvidia-gb300").canonical())
    var pcie = _model("nvidia-a100-pcie-40gb").canonical()
    var sxm = _model("nvidia-a100-sxm4-40gb").canonical()
    assert_false(pcie.variant.value() == sxm.variant.value())


def test_every_field_of_an_accelerator_and_a_need_counts_in_equality() raises:
    var a = _have()
    var b = _have()
    assert_true(a == b)
    b.vendor = _vendor("amd")
    assert_false(a == b)
    b = _have()
    b.model = _model("nvidia-h100")
    assert_false(a == b)
    b = _have()
    b.variant = _model("nvidia-a100-sxm4-80gb")
    assert_false(a == b)
    b = _have()
    b.memory_per_device = UInt64(1)
    assert_false(a == b)
    b = _have()
    b.form_factor = FormFactor.Pcie
    assert_false(a == b)
    b = _have()
    b.interconnect = None
    assert_false(a == b)
    var x = AcceleratorNeed.default()
    var y = AcceleratorNeed.default()
    y.vendor = _vendor("a")
    assert_false(x == y)
    y = AcceleratorNeed.default()
    y.model = _model("a")
    assert_false(x == y)
    y = AcceleratorNeed.default()
    y.memory_per_device = UInt64(1)
    assert_false(x == y)
    y = AcceleratorNeed.default()
    y.interconnect = Interconnect.new("a", UInt32(1))
    assert_false(x == y)
    y = AcceleratorNeed.default()
    y.form_factor = FormFactor.Sxm
    assert_false(x == y)


def _have() raises -> Accelerator:
    return Accelerator(
        vendor=_vendor("nvidia"),
        model=_model("nvidia-a100"),
        variant=None,
        count=UInt32(8),
        memory_per_device=80 * GIB,
        form_factor=FormFactor.Sxm,
        interconnect=Interconnect.new("nvlink-domain", UInt32(8)),
    )


def main() raises:
    test_every_error_prints_its_text()
    test_an_error_text_quotes_its_value_as_rust_debug_does()
    test_each_error_is_its_own_variant()
    test_a_miss_prints_its_variant_name()
    test_a_form_factor_and_an_interconnect_print_their_request_syntax()
    test_the_capability_keys_are_the_accelerator_dotted_names()
    test_the_largest_memory_key_is_the_most_whole_gib_that_fit_64_bits()
    test_the_vendor_and_family_constants_are_the_table_names()
    test_the_family_table_is_sorted_and_names_each_vendor()
    test_the_alias_table_is_sorted_and_each_row_names_a_family()
    test_the_alias_rows_state_their_memory_and_form_factor()
    test_a_family_name_is_known_and_has_no_variant()
    test_a_name_between_two_rows_or_past_the_table_is_unknown()
    test_the_vendor_of_an_unknown_name_with_a_bad_first_word_is_unknown()
    test_a_family_name_builds_without_a_variant()
    test_a_variant_spelling_builds_with_its_pin_and_form_factor()
    test_a_booked_class_is_a_need_of_that_model_and_count()
    test_no_booked_gpu_states_no_need()
    test_a_booked_class_that_is_not_a_model_name_states_no_need()
    test_a_booked_count_past_32_bits_saturates()
    test_a_booked_full_spelling_is_kept_as_the_model()
    test_a_request_with_no_keys_and_no_gpu_states_no_need()
    test_a_request_with_no_keys_states_its_booking()
    test_a_request_with_keys_and_no_gpu_states_its_keys()
    test_a_key_narrows_the_booking_and_a_vendor_alone_keeps_its_variant_pin()
    test_the_count_is_the_larger_of_the_key_and_the_booking()
    test_the_narrower_of_two_models_of_one_family_is_the_variant()
    test_a_key_model_of_another_family_than_the_booking_is_a_conflict()
    test_two_different_variants_of_one_family_are_a_conflict()
    test_a_model_the_table_does_not_know_conflicts_with_another_name()
    test_a_bad_key_of_a_request_is_refused_before_the_booking_is_read()
    test_a_count_key_alone_states_a_need_of_that_count()
    test_a_need_without_a_count_key_asks_for_none()
    test_each_key_is_read_into_its_field()
    test_a_count_is_a_whole_number_of_32_bits()
    test_a_memory_key_is_whole_gib()
    test_each_key_refuses_its_own_bad_value()
    test_the_first_bad_key_is_the_one_refused()
    test_a_need_writes_only_what_it_states()
    test_a_need_memory_rounds_up_to_whole_gib()
    test_a_host_reports_every_known_field_in_key_order()
    test_a_host_leaves_out_what_it_does_not_know()
    test_a_report_with_no_model_states_no_accelerator()
    test_a_report_with_a_bad_entry_is_refused_naming_it()
    test_a_report_takes_a_known_variants_facts_before_its_own_entries()
    test_a_report_of_a_family_or_unknown_name_keeps_its_own_entries()
    test_a_report_vendor_entry_wins_over_the_derived_one_and_count_defaults_to_zero()
    test_a_report_of_an_undashed_class_has_vendor_unknown()
    test_an_accelerator_equals_one_with_the_same_fields()
    test_a_vendor_and_a_model_order_by_their_text()
    test_a_need_equals_one_with_the_same_fields()
    test_a_whole_number_may_carry_one_leading_plus_as_rust_reads_it()
    test_an_interconnect_orders_by_kind_then_size()
    test_vendors_models_and_form_factors_compare_in_every_direction()
    test_table_rows_and_entries_compare_by_every_field()
    test_a_resolved_name_equals_one_with_the_same_facts()
    test_every_field_of_an_accelerator_and_a_need_counts_in_equality()
