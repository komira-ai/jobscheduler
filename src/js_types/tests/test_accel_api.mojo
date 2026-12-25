# =============================================================================
# test_accel_api.mojo: the accelerator vocabulary through the public API: the
# validated tokens, the alias table and its resolution, the one way an
# accelerator is built, and the one comparison of a need with it.
#
# The ported tests of crates/js-types/tests/accel.rs. The Rust `Result<(), E>`
# of `met_by` is a raise of `AcceleratorMiss`; the helpers `_miss` and `_met`
# turn a call into the miss it raises (None when the need is met).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    ACCEL_KEYS_LEN,
    MAX_MEMORY_GIB,
    AccelError,
    CapEntry,
    Accelerator,
    AcceleratorMiss,
    AcceleratorNeed,
    FormFactor,
    Interconnect,
    Model,
    Vendor,
    accel_keys,
    accelerator_of,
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


def _repeat(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _have() raises -> Accelerator:
    """An accelerator with every field set, to vary one at a time."""
    return Accelerator(
        vendor=_vendor("nvidia"),
        model=_model("nvidia-a100"),
        variant=None,
        count=UInt32(8),
        memory_per_device=80 * GIB,
        form_factor=FormFactor.Sxm,
        interconnect=Interconnect.new("nvlink-domain", UInt32(8)),
    )


def _miss(need: AcceleratorNeed, have: Optional[Accelerator]) -> Optional[AcceleratorMiss]:
    """The first miss of `need` against `have`; None when it is met."""
    try:
        need.met_by(have)
    except e:
        return e.copy()
    return None


def _miss(need: AcceleratorNeed, have: Accelerator) -> Optional[AcceleratorMiss]:
    """The first miss of `need` against the host accelerator `have`."""
    return _miss(need, Optional[Accelerator](have.copy()))


def _is_miss(got: Optional[AcceleratorMiss], want: AcceleratorMiss) -> Bool:
    return Bool(got) and got.value() == want


def _vendor_error(text: String) -> Optional[AccelError]:
    try:
        _ = Vendor.parse(text)
    except e:
        return e.copy()
    return None


def _model_error(text: String) -> Optional[AccelError]:
    try:
        _ = Model.parse(text)
    except e:
        return e.copy()
    return None


def _form_error(text: String) -> Optional[AccelError]:
    try:
        _ = FormFactor.parse(text)
    except e:
        return e.copy()
    return None


def _interconnect_error(text: String) -> Optional[AccelError]:
    try:
        _ = Interconnect.parse(text)
    except e:
        return e.copy()
    return None


def _need_error(caps: TextMap) -> Optional[AccelError]:
    try:
        _ = AcceleratorNeed.from_capabilities(caps)
    except e:
        return e.copy()
    return None


def _entries_map(entries: List[CapEntry]) -> TextMap:
    var m = TextMap()
    for entry in entries:
        _ = m.insert(entry.key, entry.value)
    return m^


def test_a_vendor_is_a_bounded_lower_case_token() raises:
    var longest = _repeat("v", 32)
    var too_long = _repeat("v", 33)
    var good = List[String]()
    good.append(String("nvidia"))
    good.append(String("amd"))
    good.append(String("x"))
    good.append(String("a-1"))
    good.append(longest.copy())
    for text in good:
        assert_equal(Vendor.parse(text).as_str(), text)
        assert_equal(String(Vendor.parse(text)), text)
    var bad = List[String]()
    bad.append(String(""))
    bad.append(String("NVIDIA"))
    bad.append(String("nv idia"))
    bad.append(String("nv_idia"))
    bad.append(too_long.copy())
    for text in bad:
        var err = _vendor_error(text)
        assert_true(Bool(err))
        assert_true(err.value() == AccelError.BadVendor(text))
    assert_equal(
        String(AccelError.BadVendor("X")),
        "vendor must be 1 to 32 of a-z, 0-9 and '-', not \"X\"",
    )


def test_a_model_is_lower_case_words_joined_by_single_dashes() raises:
    var long = _repeat("m", 65)
    var longer = String("nvidia-") + _repeat("a", 300)
    var good = List[String]()
    good.append(String("nvidia-a100-sxm4-80gb"))
    good.append(String("a100"))
    good.append(String("x-1"))
    good.append(long.copy())
    good.append(longer.copy())
    for text in good:
        assert_equal(_model(text).as_str(), text)
        assert_equal(String(_model(text)), text)
    var bad = List[String]()
    bad.append(String(""))
    bad.append(String("-a"))
    bad.append(String("a-"))
    bad.append(String("a--b"))
    bad.append(String("A100"))
    bad.append(String("NVIDIA-A10"))
    bad.append(String("nvidia a10"))
    bad.append(String("nvidia-a10 "))
    bad.append(String("a_b"))
    bad.append(String("a.b"))
    bad.append(String("nvidia-é"))
    for text in bad:
        var err = _model_error(text)
        assert_true(Bool(err))
        assert_true(err.value() == AccelError.BadModel(text))


def test_a_form_factor_is_sxm_or_pcie() raises:
    var all = List[FormFactor]()
    all.append(FormFactor.Sxm)
    all.append(FormFactor.Pcie)
    for ff in all:
        assert_true(FormFactor.parse(ff.name()) == ff)
        assert_equal(String(ff), ff.name())
    var bad = List[String]()
    bad.append(String("SXM"))
    bad.append(String("oam"))
    bad.append(String(""))
    for text in bad:
        var err = _form_error(text)
        assert_true(Bool(err))
        assert_true(err.value() == AccelError.BadFormFactor(text))


def test_an_interconnect_is_a_kind_and_a_least_size() raises:
    var want = Interconnect.parse("nvlink-domain>=72")
    assert_equal(want.kind(), "nvlink-domain")
    assert_equal(want.size(), UInt32(72))
    assert_equal(String(want), "nvlink-domain>=72")
    assert_true(Interconnect.new("nvlink-domain", UInt32(72)).satisfies(want))
    assert_true(Interconnect.new("nvlink-domain", UInt32(144)).satisfies(want))
    assert_false(Interconnect.new("nvlink-domain", UInt32(71)).satisfies(want))
    assert_false(Interconnect.new("nvlink-domain-x", UInt32(72)).satisfies(want))
    assert_false(Interconnect.new("nvlink", UInt32(72)).satisfies(want))
    var bad = List[String]()
    bad.append(String("nvlink"))
    bad.append(String("nvlink>="))
    bad.append(String("nvlink>=x"))
    bad.append(String(">=4"))
    bad.append(String("NV>=4"))
    bad.append(String("a>=-1"))
    for text in bad:
        var err = _interconnect_error(text)
        assert_true(Bool(err))
        assert_true(err.value() == AccelError.BadInterconnect(text))
    var made = Optional[AccelError](None)
    try:
        _ = Interconnect.new("a--b", UInt32(2))
    except e:
        made = e.copy()
    assert_true(Bool(made))
    assert_true(made.value() == AccelError.BadInterconnect("a--b>=2"))
    var long = Optional[AccelError](None)
    try:
        _ = Interconnect.new(_repeat("k", 33), UInt32(1))
    except e:
        long = e.copy()
    assert_true(Bool(long))


def test_a_name_resolves_to_its_family_and_variant_or_passes_through() raises:
    var a100 = _model("nvidia-a100-sxm4-80gb").canonical()
    assert_equal(a100.model.as_str(), "nvidia-a100")
    assert_true(Bool(a100.variant))
    var variant = a100.variant.value().copy()
    assert_equal(variant.memory_per_device, 80 * GIB)
    assert_true(variant.form_factor == FormFactor.Sxm)
    assert_true(a100.known)
    var h100 = _model("nvidia-h100-80gb-hbm3").canonical()
    assert_equal(h100.model.as_str(), "nvidia-h100")
    assert_equal(h100.variant.value().memory_per_device, 80 * GIB)
    var unknown = List[String]()
    unknown.append(String("nvidia-gb300"))
    unknown.append(String("nvidia-a100-sxm4-96gb"))
    unknown.append(String("nvidia-a1000"))
    for text in unknown:
        var resolved = _model(text).canonical()
        assert_equal(resolved.model.as_str(), text)
        assert_false(Bool(resolved.variant))
        assert_false(resolved.known)


def test_the_vendor_comes_from_the_table_then_the_first_word_then_unknown() raises:
    assert_equal(vendor_of(_model("nvidia-a100-sxm4-80gb")).as_str(), "nvidia")
    assert_equal(vendor_of(_model("apple-m")).as_str(), "apple")
    assert_equal(vendor_of(_model("nvidia-gb300")).as_str(), "nvidia")
    assert_equal(vendor_of(_model("amd-mi300x")).as_str(), "amd")
    assert_equal(vendor_of(_model("a100")).as_str(), String(Vendor.UNKNOWN))
    var long = _repeat("v", 33) + "-x"
    assert_equal(vendor_of(_model(long)).as_str(), String(Vendor.UNKNOWN))


def test_memory_is_the_variants_nominal_size_else_what_was_measured() raises:
    var measured = UInt64(81559) * UInt64(1048576)
    var h100 = accelerator_of(_model("nvidia-h100-80gb-hbm3"), UInt32(8), measured)
    assert_true(h100.memory_per_device.value() == 80 * GIB)
    assert_equal(h100.model.as_str(), "nvidia-h100")
    assert_equal(h100.variant.value().as_str(), "nvidia-h100-80gb-hbm3")
    assert_equal(h100.count, UInt32(8))
    assert_true(h100.form_factor.value() == FormFactor.Sxm)
    var need = AcceleratorNeed.default()
    need.memory_per_device = 80 * GIB
    assert_false(Bool(_miss(need, h100)))
    var unknown = accelerator_of(_model("nvidia-gb300"), UInt32(4), measured)
    assert_true(unknown.memory_per_device.value() == measured)
    assert_false(Bool(unknown.variant))
    assert_false(Bool(unknown.form_factor))
    assert_true(_is_miss(_miss(need, unknown), AcceleratorMiss.Memory))
    var a10 = accelerator_of(_model("nvidia-a10"), UInt32(1), 24 * GIB)
    assert_true(a10.memory_per_device.value() == 24 * GIB)
    assert_false(Bool(a10.variant))
    assert_false(
        Bool(accelerator_of(_model("nvidia-a10"), UInt32(1), None).memory_per_device)
    )


def test_the_comparison_reports_the_first_miss_in_a_fixed_order() raises:
    var full = AcceleratorNeed(
        vendor=_vendor("nvidia"),
        model=_model("nvidia-a100"),
        count=UInt32(8),
        memory_per_device=80 * GIB,
        interconnect=Interconnect.new("nvlink-domain", UInt32(8)),
        form_factor=FormFactor.Sxm,
    )
    assert_false(Bool(_miss(full, _have())))

    var h = _have()
    h.vendor = _vendor("amd")
    assert_true(_is_miss(_miss(full, h), AcceleratorMiss.Vendor))

    h = _have()
    h.model = _model("nvidia-h100")
    assert_true(_is_miss(_miss(full, h), AcceleratorMiss.Model))

    h = _have()
    h.count = UInt32(7)
    assert_true(_is_miss(_miss(full, h), AcceleratorMiss.Count))
    h.count = UInt32(9)
    assert_false(Bool(_miss(full, h)))

    h = _have()
    h.memory_per_device = 80 * GIB - 1
    assert_true(_is_miss(_miss(full, h), AcceleratorMiss.Memory))
    h.memory_per_device = None
    assert_true(_is_miss(_miss(full, h), AcceleratorMiss.Memory))
    h.memory_per_device = 141 * GIB
    assert_false(Bool(_miss(full, h)))

    h = _have()
    h.interconnect = Interconnect.new("nvlink-domain", UInt32(7))
    assert_true(_is_miss(_miss(full, h), AcceleratorMiss.Interconnect))
    h.interconnect = None
    assert_true(_is_miss(_miss(full, h), AcceleratorMiss.Interconnect))

    h = _have()
    h.form_factor = FormFactor.Pcie
    assert_true(_is_miss(_miss(full, h), AcceleratorMiss.FormFactor))
    h.form_factor = None
    assert_true(_is_miss(_miss(full, h), AcceleratorMiss.FormFactor))

    h = _have()
    h.count = UInt32(1)
    h.memory_per_device = None
    h.form_factor = None
    assert_true(_is_miss(_miss(full, h), AcceleratorMiss.Count))

    assert_true(_is_miss(_miss(full, None), AcceleratorMiss.Vendor))
    assert_false(Bool(_miss(AcceleratorNeed.default(), None)))
    var one = AcceleratorNeed.default()
    one.count = UInt32(1)
    assert_true(_is_miss(_miss(one, None), AcceleratorMiss.Count))
    assert_false(Bool(_miss(one, _have())))


def _host(spelling: String) raises -> Accelerator:
    return accelerator_of(_model(spelling), UInt32(8), None)


def _named(spelling: String) raises -> AcceleratorNeed:
    var need = AcceleratorNeed.default()
    need.model = _model(spelling)
    need.count = UInt32(2)
    return need^


def test_a_full_spelling_need_pins_its_variant() raises:
    var sxm40 = _named("nvidia-a100-sxm4-40gb")
    assert_false(Bool(_miss(sxm40, _host("nvidia-a100-sxm4-40gb"))))
    assert_true(
        _is_miss(_miss(sxm40, _host("nvidia-a100-sxm4-80gb")), AcceleratorMiss.Memory)
    )
    assert_true(
        _is_miss(
            _miss(_named("nvidia-a100-sxm4-80gb"), _host("nvidia-a100-sxm4-40gb")),
            AcceleratorMiss.Memory,
        )
    )
    var pcie40 = Accelerator(
        vendor=_vendor("nvidia"),
        model=_model("nvidia-a100"),
        variant=None,
        count=UInt32(8),
        memory_per_device=40 * GIB,
        form_factor=FormFactor.Pcie,
        interconnect=None,
    )
    assert_true(_is_miss(_miss(sxm40, pcie40), AcceleratorMiss.FormFactor))
    # A form factor the need names is not dropped for the variant's.
    var contradicted = sxm40.copy()
    contradicted.form_factor = FormFactor.Pcie
    assert_true(
        _is_miss(
            _miss(contradicted, _host("nvidia-a100-sxm4-40gb")),
            AcceleratorMiss.FormFactor,
        )
    )
    var more = sxm40.copy()
    more.memory_per_device = 64 * GIB
    assert_true(
        _is_miss(_miss(more, _host("nvidia-a100-sxm4-40gb")), AcceleratorMiss.Memory)
    )
    var family = _named("nvidia-a100")
    assert_false(Bool(_miss(family, _host("nvidia-a100-sxm4-40gb"))))
    assert_false(Bool(_miss(family, _host("nvidia-a100-sxm4-80gb"))))
    assert_false(Bool(_miss(family, pcie40)))
    var gb300 = _named("nvidia-gb300")
    var measured = accelerator_of(_model("nvidia-gb300"), UInt32(8), 279 * GIB)
    assert_false(Bool(_miss(gb300, measured)))


def test_a_need_round_trips_through_its_capability_keys() raises:
    var need = AcceleratorNeed(
        vendor=_vendor("nvidia"),
        model=_model("nvidia-a100"),
        count=UInt32(4),
        memory_per_device=80 * GIB,
        interconnect=Interconnect.new("nvlink-domain", UInt32(72)),
        form_factor=FormFactor.Pcie,
    )
    var written = need.to_capabilities()
    var keys = accel_keys()
    assert_equal(len(written), ACCEL_KEYS_LEN)
    for i in range(len(written)):
        assert_equal(written[i].key, keys[i])
    var read = AcceleratorNeed.from_capabilities(_entries_map(written))
    assert_true(Bool(read))
    assert_true(read.value() == need)
    assert_false(Bool(AcceleratorNeed.from_capabilities(_caps("os|linux"))))
    assert_equal(len(AcceleratorNeed.default().to_capabilities()), 0)
    var odd = AcceleratorNeed.default()
    odd.memory_per_device = 80 * GIB + 1
    var odd_entries = odd.to_capabilities()
    assert_equal(len(odd_entries), 1)
    assert_equal(odd_entries[0].key, "accelerator.memory-gib")
    assert_equal(odd_entries[0].value, "81")
    var largest = String(MAX_MEMORY_GIB)
    var top = AcceleratorNeed.from_capabilities(
        _caps("accelerator.memory-gib|" + largest)
    )
    assert_true(top.value().memory_per_device.value() == MAX_MEMORY_GIB * GIB)
    var first_refused = String(MAX_MEMORY_GIB + 1)
    var refused = _need_error(_caps("accelerator.memory-gib|" + first_refused))
    assert_true(Bool(refused))
    assert_true(
        refused.value()
        == AccelError.BadNumber("accelerator.memory-gib", first_refused)
    )
    var fits = List[UInt64]()
    fits.append(UInt64(1) << 62)
    fits.append(MAX_MEMORY_GIB * GIB - 1)
    fits.append(MAX_MEMORY_GIB * GIB)
    for bytes in fits:
        var n = AcceleratorNeed.default()
        n.memory_per_device = bytes
        var back = AcceleratorNeed.from_capabilities(_entries_map(n.to_capabilities()))
        # Never read back as less than it was.
        assert_true(back.value().memory_per_device.value() >= bytes)
    var past = List[UInt64]()
    past.append(MAX_MEMORY_GIB * GIB + 1)
    past.append(UInt64.MAX)
    for bytes in past:
        var n = AcceleratorNeed.default()
        n.memory_per_device = bytes
        # Refused where it is read, never read as a smaller need.
        assert_true(Bool(_need_error(_entries_map(n.to_capabilities()))))
    var lots = _need_error(_caps("accelerator.memory-gib|lots"))
    assert_true(Bool(lots))
    assert_true(lots.value() == AccelError.BadNumber("accelerator.memory-gib", "lots"))
    assert_equal(
        String(AccelError.BadNumber("accelerator.count", "x")),
        'accelerator.count must be a whole number, not "x"',
    )


def test_a_hosts_accelerator_round_trips_through_its_report() raises:
    var host = _have()
    var read = Accelerator.from_capabilities(_entries_map(host.to_capabilities()))
    assert_true(Bool(read))
    assert_true(read.value() == host)
    var low = _have()
    low.memory_per_device = 80 * GIB - 1
    low.interconnect = None
    low.form_factor = None
    var found = False
    for entry in low.to_capabilities():
        if entry.key == "accelerator.memory-gib":
            assert_equal(entry.value, "79")
            found = True
    assert_true(found)
    var derived = Accelerator.from_capabilities(
        _caps("accelerator.model|nvidia-a100-sxm4-80gb|accelerator.count|2")
    ).value().copy()
    assert_equal(derived.vendor.as_str(), "nvidia")
    assert_equal(derived.model.as_str(), "nvidia-a100")
    assert_true(derived.variant.value() == _model("nvidia-a100-sxm4-80gb"))
    assert_equal(derived.count, UInt32(2))
    assert_false(Bool(Accelerator.from_capabilities(_caps("accelerator.count|2"))))
    assert_false(Bool(Accelerator.from_capabilities(TextMap())))
    var raised = False
    try:
        _ = Accelerator.from_capabilities(_caps("accelerator.model|A"))
    except e:
        raised = True
    assert_true(raised)


def main() raises:
    test_a_vendor_is_a_bounded_lower_case_token()
    test_a_model_is_lower_case_words_joined_by_single_dashes()
    test_a_form_factor_is_sxm_or_pcie()
    test_an_interconnect_is_a_kind_and_a_least_size()
    test_a_name_resolves_to_its_family_and_variant_or_passes_through()
    test_the_vendor_comes_from_the_table_then_the_first_word_then_unknown()
    test_memory_is_the_variants_nominal_size_else_what_was_measured()
    test_the_comparison_reports_the_first_miss_in_a_fixed_order()
    test_a_full_spelling_need_pins_its_variant()
    test_a_need_round_trips_through_its_capability_keys()
    test_a_hosts_accelerator_round_trips_through_its_report()
