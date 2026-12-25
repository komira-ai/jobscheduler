# =============================================================================
# test_accel.mojo: the accelerator vocabulary as `js_caps` serves it: the alias
# table's rows, the one conversion of a request's accelerator (`request_need`),
# and the `accelerator.*` keys a request and a node report are matched on.
#
# The ported tests of crates/js-caps/tests/accel.rs:
# every_alias_row_is_well_formed, an_unknown_name_matches_only_an_identical_one,
# a_node_reports_its_accelerator_and_a_request_names_its_need,
# accelerator_keys_are_validated_and_round_trip,
# todays_pair_converts_to_the_same_booking_and_its_keys,
# stated_capabilities_must_agree_with_the_booked_pair,
# the_object_converts_to_its_booking_and_keys,
# a_pair_and_an_object_must_agree.
#
# Not ported: no_canonical_name_is_defined_outside_js_caps, which reads the
# source files of every member of the Rust workspace.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import (
    AccelError,
    AcceleratorMiss,
    AcceleratorNeed,
    AcceleratorRequest,
    CapEntry,
    CpuCaps,
    Model,
    NodeCaps,
    ReportError,
    Request,
    RequestError,
    RequestNeed,
    RequestNeedError,
    TextMap,
    Unmet,
    Vendor,
    aliases,
    check_stated,
    families,
    node_caps_from_report,
    request_need,
)
from js_types import Resources

# The fixture skylake_sp_platinum_8180.cpuinfo of the Rust crate, as the text the OS prints.
comptime SKYLAKE: StaticString = """processor\t: 0
vendor_id\t: GenuineIntel
cpu family\t: 6
model\t\t: 85
model name\t: Intel(R) Xeon(R) Platinum 8180 CPU @ 2.50GHz
stepping\t: 4
microcode\t: 0xb000040
cpu MHz\t\t: 2500.000
cache size\t: 39424 KB
physical id\t: 0
siblings\t: 56
core id\t\t: 0
cpu cores\t: 28
apicid\t\t: 0
initial apicid\t: 0
fpu\t\t: yes
fpu_exception\t: yes
cpuid level\t: 20
wp\t\t: yes
flags\t\t: fpu vme de pse tsc msr pae mce cx8 apic sep mtrr pge mca cmov pat pse36 clflush dts acpi mmx fxsr sse sse2 ss ht tm pbe syscall nx pdpe1gb rdtscp lm constant_tsc art arch_perfmon pebs bts rep_good nopl xtopology nonstop_tsc cpuid aperfmperf pni pclmulqdq dtes64 monitor ds_cpl vmx smx est tm2 ssse3 sdbg fma cx16 xtpr pdcm pcid dca sse4_1 sse4_2 x2apic movbe popcnt tsc_deadline_timer aes xsave avx f16c rdrand lahf_lm abm 3dnowprefetch cpuid_fault epb cat_l3 cdp_l3 invpcid_single pti intel_ppin ssbd mba ibrs ibpb stibp tpr_shadow flexpriority ept vpid ept_ad fsgsbase tsc_adjust bmi1 hle avx2 smep bmi2 erms invpcid rtm cqm mpx rdt_a avx512f avx512dq rdseed adx smap clflushopt clwb intel_pt avx512cd avx512bw avx512vl xsaveopt xsavec xgetbv1 xsaves cqm_llc cqm_occup_llc cqm_mbm_total cqm_mbm_local dtherm ida arat pln pts hwp hwp_act_window hwp_epp hwp_pkg_req vnmi pku ospke md_clear flush_l1d arch_capabilities
vmx flags\t: vnmi preemption_timer posted_intr invvpid ept_x_only ept_ad ept_1gb flexpriority apicv tsc_offset vtpr mtf vapic ept vpid unrestricted_guest vapic_reg vid ple shadow_vmcs pml
bugs\t\t: cpu_meltdown spectre_v1 spectre_v2 spec_store_bypass l1tf mds swapgs taa itlb_multihit mmio_stale_data retbleed
bogomips\t: 5000.00
clflush size\t: 64
cache_alignment\t: 64
address sizes\t: 46 bits physical, 48 bits virtual
power management:

processor\t: 1
vendor_id\t: GenuineIntel
cpu family\t: 6
model\t\t: 85
model name\t: Intel(R) Xeon(R) Platinum 8180 CPU @ 2.50GHz
stepping\t: 4
microcode\t: 0xb000040
cpu MHz\t\t: 2500.000
cache size\t: 39424 KB
physical id\t: 0
siblings\t: 56
core id\t\t: 1
cpu cores\t: 28
apicid\t\t: 2
initial apicid\t: 2
fpu\t\t: yes
fpu_exception\t: yes
cpuid level\t: 20
wp\t\t: yes
flags\t\t: fpu vme de pse tsc msr pae mce cx8 apic sep mtrr pge mca cmov pat pse36 clflush dts acpi mmx fxsr sse sse2 ss ht tm pbe syscall nx pdpe1gb rdtscp lm constant_tsc art arch_perfmon pebs bts rep_good nopl xtopology nonstop_tsc cpuid aperfmperf pni pclmulqdq dtes64 monitor ds_cpl vmx smx est tm2 ssse3 sdbg fma cx16 xtpr pdcm pcid dca sse4_1 sse4_2 x2apic movbe popcnt tsc_deadline_timer aes xsave avx f16c rdrand lahf_lm abm 3dnowprefetch cpuid_fault epb cat_l3 cdp_l3 invpcid_single pti intel_ppin ssbd mba ibrs ibpb stibp tpr_shadow flexpriority ept vpid ept_ad fsgsbase tsc_adjust bmi1 hle avx2 smep bmi2 erms invpcid rtm cqm mpx rdt_a avx512f avx512dq rdseed adx smap clflushopt clwb intel_pt avx512cd avx512bw avx512vl xsaveopt xsavec xgetbv1 xsaves cqm_llc cqm_occup_llc cqm_mbm_total cqm_mbm_local dtherm ida arat pln pts hwp hwp_act_window hwp_epp hwp_pkg_req vnmi pku ospke md_clear flush_l1d arch_capabilities
vmx flags\t: vnmi preemption_timer posted_intr invvpid ept_x_only ept_ad ept_1gb flexpriority apicv tsc_offset vtpr mtf vapic ept vpid unrestricted_guest vapic_reg vid ple shadow_vmcs pml
bugs\t\t: cpu_meltdown spectre_v1 spectre_v2 spec_store_bypass l1tf mds swapgs taa itlb_multihit mmio_stale_data retbleed
bogomips\t: 5000.00
clflush size\t: 64
cache_alignment\t: 64
address sizes\t: 46 bits physical, 48 bits virtual
power management:

"""


def _pairs(items: List[String]) -> List[CapEntry]:
    """The properties `items` spell: key, value, key, value, ..."""
    var out = List[CapEntry]()
    var i = 0
    while i + 1 < len(items):
        out.append(CapEntry(items[i].copy(), items[i + 1].copy()))
        i += 2
    return out^


def _request(items: List[String]) raises RequestError -> Request:
    return Request.parse(_pairs(items))


def _request_error(items: List[String]) -> Optional[RequestError]:
    """The error `Request.parse` raises for `items`, or None."""
    try:
        _ = Request.parse(_pairs(items))
    except e:
        return Optional[RequestError](e^)
    return None


def _report_error(entries: List[String]) -> Optional[ReportError]:
    """The error a node report of `entries` raises, or None."""
    var report = _pairs(["arch", "x86_64"])
    report.extend(_pairs(entries))
    try:
        _ = node_caps_from_report(report)
    except e:
        return Optional[ReportError](e^)
    return None


def _check_error(
    stated: TextMap, gpus: UInt64, class_: Optional[String]
) -> Optional[RequestNeedError]:
    """The error `check_stated` raises, or None when the pair agrees."""
    try:
        check_stated(stated, gpus, class_)
    except e:
        return Optional[RequestNeedError](e^)
    return None


def _node(entries: List[String]) raises ReportError -> NodeCaps:
    """A node reporting `entries` beside an `x86_64` CPU."""
    var report = _pairs(["arch", "x86_64"])
    report.extend(_pairs(entries))
    return node_caps_from_report(report)


def _gpu_node(spelling: String) raises ReportError -> NodeCaps:
    """A node of eight GPUs reported as `spelling`, as the server renders a
    host whose agent reported that class."""
    return _node(["accelerator.model", spelling, "accelerator.count", "8"])


def _only(unmet: List[Unmet], want: Unmet) -> Bool:
    """Whether `unmet` is exactly the one requirement `want`."""
    return len(unmet) == 1 and unmet[0] == want


def _stated(items: List[String]) -> TextMap:
    var out = TextMap()
    var i = 0
    while i + 1 < len(items):
        _ = out.insert(items[i].copy(), items[i + 1].copy())
        i += 2
    return out^


def _object(
    vendor: Optional[String] = None,
    model: Optional[String] = None,
    count: Optional[UInt32] = None,
    memory: Optional[UInt32] = None,
    interconnect: Optional[String] = None,
    form_factor: Optional[String] = None,
) -> AcceleratorRequest:
    return AcceleratorRequest(
        vendor=vendor.copy(),
        model=model.copy(),
        count=count,
        memory_per_device_gib=memory,
        interconnect=interconnect.copy(),
        form_factor=form_factor.copy(),
    )


def _convert(
    gpus: UInt64, class_: Optional[String], body: Optional[AcceleratorRequest]
) raises RequestNeedError -> RequestNeed:
    return request_need(gpus, class_, body)


def _refused(
    gpus: UInt64, class_: Optional[String], body: Optional[AcceleratorRequest]
) -> Optional[RequestNeedError]:
    """The error `request_need` raises, or None when it converts."""
    try:
        _ = request_need(gpus, class_, body)
    except e:
        return Optional[RequestNeedError](e^)
    return None


def _entries_are(need: RequestNeed, want: List[String]) -> Bool:
    """Whether the capability entries of `need` are the pairs `want`."""
    var expected = _pairs(want)
    if len(need.capabilities) != len(expected):
        return False
    for i in range(len(expected)):
        if not (need.capabilities[i] == expected[i]):
            return False
    return True


def test_every_alias_row_is_well_formed() raises:
    var family_rows = families()
    var alias_rows = aliases()
    for i in range(len(family_rows) - 1):
        assert_true(family_rows[i].name < family_rows[i + 1].name)
    for i in range(len(alias_rows) - 1):
        assert_true(alias_rows[i].spelling < alias_rows[i + 1].spelling)
    for i in range(len(family_rows)):
        _ = Vendor.parse(family_rows[i].vendor)
        var resolved = Model.parse(family_rows[i].name).canonical()
        assert_equal(resolved.model.as_str(), family_rows[i].name)
        assert_false(Bool(resolved.variant))
        assert_true(resolved.known)
    for i in range(len(alias_rows)):
        var row = alias_rows[i].copy()
        var resolved = Model.parse(row.spelling).canonical()
        assert_equal(resolved.model.as_str(), row.family)
        assert_true(resolved.known)
        var in_table = False
        var is_family = False
        for f in range(len(family_rows)):
            if family_rows[f].name == row.family:
                in_table = True
            if family_rows[f].name == row.spelling:
                is_family = True
        assert_true(in_table)
        assert_false(is_family)
        var twins = 0
        for j in range(len(alias_rows)):
            if (
                alias_rows[j].family == row.family
                and alias_rows[j].memory_gib == row.memory_gib
                and alias_rows[j].form_factor == row.form_factor
            ):
                twins += 1
        assert_equal(twins, 1)


def test_an_unknown_name_matches_only_an_identical_one() raises:
    var family = _request(["accelerator.model", "nvidia-a100"])
    assert_true(family.matches(_gpu_node("nvidia-a100-sxm4-80gb")))
    assert_true(family.matches(_gpu_node("nvidia-a100-sxm4-40gb")))
    var full = _request(["accelerator.model", "nvidia-a100-sxm4-80gb"])
    assert_true(full.matches(_gpu_node("nvidia-a100-sxm4-80gb")))
    assert_true(
        _only(
            full.unmet(_gpu_node("nvidia-a100-sxm4-40gb")),
            Unmet.of_accelerator(AcceleratorMiss.Memory),
        )
    )
    var gb300 = _request(["accelerator.model", "nvidia-gb300"])
    assert_true(gb300.matches(_gpu_node("nvidia-gb300")))
    for other in ["nvidia-a100-sxm4-80gb", "nvidia-gb300-x", "nvidia-gb30"]:
        assert_true(
            _only(
                gb300.unmet(_gpu_node(String(other))),
                Unmet.of_accelerator(AcceleratorMiss.Model),
            )
        )
    assert_false(family.matches(_gpu_node("nvidia-a100x")))
    var shown_misses = [
        AcceleratorMiss.Vendor,
        AcceleratorMiss.Model,
        AcceleratorMiss.Count,
        AcceleratorMiss.Memory,
        AcceleratorMiss.Interconnect,
        AcceleratorMiss.FormFactor,
    ]
    var shown_keys: List[String] = [
        "accelerator.vendor",
        "accelerator.model",
        "accelerator.count",
        "accelerator.memory-gib",
        "accelerator.interconnect",
        "accelerator.form-factor",
    ]
    for i in range(6):
        assert_equal(String(Unmet.of_accelerator(shown_misses[i])), shown_keys[i])
    assert_false(family.matches(_gpu_node("nvidia-gb300")))
    assert_false(
        _request(["accelerator.model", "nvidia-a1"]).matches(
            _gpu_node("nvidia-a100-sxm4-80gb")
        )
    )


def test_a_node_reports_its_accelerator_and_a_request_names_its_need() raises:
    var host = _node(
        [
            "accelerator.model", "nvidia-h100-80gb-hbm3",
            "accelerator.count", "8",
            "accelerator.interconnect", "nvlink-domain>=8",
        ]
    )
    var accel = host.accelerator.value().copy()
    assert_equal(accel.model.as_str(), "nvidia-h100")
    assert_equal(String(accel.vendor), "nvidia")
    assert_true(
        _request(["accelerator.count", "8", "accelerator.vendor", "nvidia"]).matches(host)
    )
    var cases: List[String] = [
        "accelerator.count", "9", "count",
        "accelerator.vendor", "amd", "vendor",
        "accelerator.memory-gib", "81", "memory",
        "accelerator.interconnect", "nvlink-domain>=72", "interconnect",
        "accelerator.form-factor", "pcie", "form",
    ]
    var misses = [
        AcceleratorMiss.Count,
        AcceleratorMiss.Vendor,
        AcceleratorMiss.Memory,
        AcceleratorMiss.Interconnect,
        AcceleratorMiss.FormFactor,
    ]
    for i in range(5):
        var key = cases[3 * i].copy()
        var asked = _request([key, cases[3 * i + 1]])
        var unmet = asked.unmet(host)
        assert_true(_only(unmet, Unmet.of_accelerator(misses[i])))
        assert_equal(String(unmet[0]), key)
    assert_true(_request(["accelerator.memory-gib", "80"]).matches(host))
    var bare = NodeCaps(CpuCaps.from_linux_cpuinfo(String(SKYLAKE)))
    assert_false(Bool(bare.accelerator))
    var nothing = _request(["accelerator.count", "0"])
    assert_true(nothing.matches(bare))
    assert_false(Bool(nothing.accelerator()))
    assert_true(Request.parse(nothing.properties()) == nothing)
    assert_true(
        _only(
            _request(["accelerator.vendor", "nvidia"]).unmet(bare),
            Unmet.of_accelerator(AcceleratorMiss.Vendor),
        )
    )
    assert_true(
        _only(
            _request(["accelerator.model", "nvidia-a100"]).unmet(bare),
            Unmet.of_accelerator(AcceleratorMiss.Model),
        )
    )


def test_accelerator_keys_are_validated_and_round_trip() raises:
    var pairs: List[String] = [
        "accelerator.vendor", "nvidia",
        "accelerator.model", "nvidia-a100",
        "accelerator.count", "4",
        "accelerator.memory-gib", "80",
        "accelerator.interconnect", "nvlink-domain>=72",
        "accelerator.form-factor", "sxm",
    ]
    var request = _request(pairs)
    var written = request.properties()
    var want = _pairs(pairs)
    assert_equal(len(written), len(want))
    for i in range(len(want)):
        assert_true(written[i] == want[i])
    assert_true(Request.parse(written) == request)
    assert_equal(request.accelerator().value().count, UInt32(4))
    assert_false(Bool(_request(["arch", "x86_64"]).accelerator()))
    var twice = _request_error(["accelerator.count", "1", "accelerator.count", "2"])
    assert_true(twice.value() == RequestError.Repeated(String("accelerator.count")))
    assert_equal(
        String(twice.value()), 'capability key "accelerator.count" appears more than once'
    )
    var oam = _request_error(["accelerator.form-factor", "oam"])
    assert_true(
        oam.value() == RequestError.Accelerator(AccelError.BadFormFactor(String("oam")))
    )
    var repeated = _report_error(["accelerator.model", "a", "accelerator.model", "b"])
    assert_true(repeated.value() == ReportError.Repeated(String("accelerator.model")))
    var bad = _report_error(["accelerator.model", "A100"])
    assert_true(
        bad.value() == ReportError.Accelerator(AccelError.BadModel(String("A100")))
    )
    assert_false(Bool(_node(["accelerator.count", "8"]).accelerator))


def test_todays_pair_converts_to_the_same_booking_and_its_keys() raises:
    var none = _convert(0, None, None)
    assert_equal(none.gpus, UInt64(0))
    assert_false(Bool(none.gpu_class))
    assert_equal(len(none.capabilities), 0)
    var full = _convert(2, String("nvidia-a100-sxm4-80gb"), None)
    assert_equal(full.gpus, UInt64(2))
    assert_equal(full.gpu_class.value(), "nvidia-a100-sxm4-80gb")
    assert_equal(len(full.capabilities), 0)
    var booked = Resources.new(1000, 1, 2, full.gpu_class.copy())
    var need = AcceleratorNeed.booked(booked).value().copy()
    assert_equal(need.model.value().as_str(), "nvidia-a100-sxm4-80gb")
    assert_equal(need.count, UInt32(2))
    var odd = _convert(1, String("A100_X"), None)
    assert_equal(odd.gpus, UInt64(1))
    assert_equal(odd.gpu_class.value(), "A100_X")
    assert_equal(len(odd.capabilities), 0)
    var odd_resources = Resources.new(1000, 1, 1, String("A100_X"))
    assert_false(Bool(AcceleratorNeed.booked(odd_resources)))
    assert_false(Bool(AcceleratorNeed.booked(Resources.new(1000, 1, 0, None))))


def test_stated_capabilities_must_agree_with_the_booked_pair() raises:
    var class_ = Optional[String](String("nvidia-a100-sxm4-80gb"))
    assert_false(Bool(_check_error(_stated([]), 4, class_)))
    assert_false(
        Bool(_check_error(_stated(["accelerator.model", "nvidia-a100-sxm4-80gb"]), 4, class_))
    )
    assert_false(Bool(_check_error(_stated(["accelerator.count", "4"]), 4, class_)))
    assert_false(Bool(_check_error(_stated(["accelerator.vendor", "nvidia"]), 4, class_)))
    var other_model = _check_error(_stated(["accelerator.model", "nvidia-a100"]), 4, class_)
    assert_true(
        other_model.value()
        == RequestNeedError.ModelDisagrees(
            String("nvidia-a100"), String("nvidia-a100-sxm4-80gb")
        )
    )
    var other_count = _check_error(_stated(["accelerator.count", "8"]), 4, class_)
    assert_true(other_count.value() == RequestNeedError.CountDisagrees(UInt32(8), UInt64(4)))
    var bad_form = _check_error(_stated(["accelerator.form-factor", "oam"]), 4, class_)
    assert_true(bad_form.value().is_field())
    var cpu = _stated(["accelerator.model", "nvidia-h100"])
    assert_false(Bool(_check_error(cpu, 0, None)))


def test_the_object_converts_to_its_booking_and_keys() raises:
    var body = _object(
        vendor=String("nvidia"),
        model=String("nvidia-a100"),
        count=UInt32(4),
        memory=UInt32(80),
        interconnect=String("nvlink-domain>=72"),
        form_factor=String("sxm"),
    )
    var need = _convert(0, None, body^)
    assert_equal(need.gpus, UInt64(4))
    assert_equal(need.gpu_class.value(), "nvidia-a100")
    assert_true(
        _entries_are(
            need,
            [
                "accelerator.vendor", "nvidia",
                "accelerator.model", "nvidia-a100",
                "accelerator.count", "4",
                "accelerator.memory-gib", "80",
                "accelerator.interconnect", "nvlink-domain>=72",
                "accelerator.form-factor", "sxm",
            ],
        )
    )
    var vendor_only = _convert(0, None, _object(vendor=String("nvidia")))
    assert_equal(vendor_only.gpus, UInt64(0))
    assert_false(Bool(vendor_only.gpu_class))
    assert_true(_entries_are(vendor_only, ["accelerator.vendor", "nvidia"]))
    var model_only = _convert(0, None, _object(model=String("nvidia-h100")))
    assert_equal(model_only.gpus, UInt64(0))
    assert_false(Bool(model_only.gpu_class))
    var refused = _refused(0, None, _object(count=UInt32(4)))
    assert_true(refused.value() == RequestNeedError.CountWithoutModel())
    assert_equal(
        String(refused.value()),
        "accelerator.model is required when accelerator.count is above zero",
    )
    var bad = _refused(0, None, _object(vendor=String("NVIDIA")))
    assert_true(
        bad.value() == RequestNeedError.Field(AccelError.BadVendor(String("NVIDIA")))
    )
    assert_equal(
        String(bad.value()),
        "accelerator: vendor must be 1 to 32 of a-z, 0-9 and '-', not \"NVIDIA\"",
    )
    var bad_model = _refused(0, None, _object(model=String("A100")))
    assert_true(bad_model.value().is_field())
    var bad_link = _refused(0, None, _object(interconnect=String("nvlink")))
    assert_true(bad_link.value().is_field())
    var bad_form = _refused(0, None, _object(form_factor=String("oam")))
    assert_true(bad_form.value().is_field())


def test_a_pair_and_an_object_must_agree() raises:
    var agreed = _convert(
        2,
        String("nvidia-a100-sxm4-80gb"),
        _object(memory=UInt32(80)),
    )
    assert_equal(agreed.gpus, UInt64(2))
    assert_equal(agreed.gpu_class.value(), "nvidia-a100-sxm4-80gb")
    assert_true(
        _entries_are(
            agreed,
            [
                "accelerator.model", "nvidia-a100-sxm4-80gb",
                "accelerator.count", "2",
                "accelerator.memory-gib", "80",
            ],
        )
    )
    var same = _convert(
        2,
        String("nvidia-a100-sxm4-80gb"),
        _object(model=String("nvidia-a100-sxm4-80gb"), count=UInt32(2), memory=UInt32(80)),
    )
    assert_equal(same.gpus, UInt64(2))
    var models: List[String] = [
        "nvidia-h100", "nvidia-a100",
        "nvidia-a100", "nvidia-a100-sxm4-80gb",
        "nvidia-a100-sxm4-40gb", "nvidia-a100-sxm4-80gb",
        "nvidia-a100", "A100_X",
    ]
    for i in range(4):
        var model = models[2 * i].copy()
        var class_ = models[2 * i + 1].copy()
        var refused = _refused(
            1, class_.copy(), _object(model=model.copy(), memory=UInt32(80))
        )
        assert_true(
            refused.value()
            == RequestNeedError.ModelDisagrees(model.copy(), class_.copy())
        )
        assert_true(String(refused.value()).startswith("accelerator.model "))
    var count_refused = _refused(
        2, String("nvidia-a100"), _object(count=UInt32(4), memory=UInt32(80))
    )
    assert_true(
        count_refused.value() == RequestNeedError.CountDisagrees(UInt32(4), UInt64(2))
    )
    assert_equal(
        String(count_refused.value()), "accelerator.count 4 differs from gpus 2"
    )


def test_a_conversion_reads_the_model_and_the_count_of_the_pair() raises:
    # The model and the count an object leaves out are the pair's.
    var class_ = Optional[String](String("nvidia-a100"))
    var need = _convert(3, class_, _object(vendor=String("nvidia")))
    assert_true(
        _entries_are(
            need,
            [
                "accelerator.vendor", "nvidia",
                "accelerator.model", "nvidia-a100",
                "accelerator.count", "3",
            ],
        )
    )
    # A pair with a class that is no model, and an object that names none.
    var odd = _convert(1, String("A100_X"), _object(vendor=String("nvidia")))
    assert_equal(odd.gpus, UInt64(1))
    assert_true(_entries_are(odd, ["accelerator.vendor", "nvidia", "accelerator.count", "1"]))
    # A count past what 32 bits hold is the most 32 bits hold.
    var huge = _convert(UInt64(1) << 40, String("nvidia-a100"), _object(vendor=String("nvidia")))
    assert_equal(huge.gpus, UInt64(1) << 40)
    assert_true(_entries_are(huge, ["accelerator.vendor", "nvidia", "accelerator.model", "nvidia-a100", "accelerator.count", "4294967295"]))
    # A class with no GPUs booked, beside an object that names no count.
    var classed = _convert(0, String("nvidia-a100"), _object(memory=UInt32(40)))
    assert_equal(classed.gpus, UInt64(0))
    assert_equal(classed.gpu_class.value(), "nvidia-a100")


def test_request_need_errors_compare_by_variant() raises:
    var disagree = RequestNeedError.ModelDisagrees(String("a"), String("b"))
    assert_true(disagree == RequestNeedError.ModelDisagrees(String("a"), String("b")))
    assert_true(disagree != RequestNeedError.ModelDisagrees(String("a"), String("c")))
    assert_true(disagree != RequestNeedError.CountWithoutModel())
    assert_true(RequestNeedError.CountWithoutModel() == RequestNeedError.CountWithoutModel())
    assert_true(
        RequestNeedError.CountDisagrees(UInt32(1), UInt64(2))
        != RequestNeedError.CountDisagrees(UInt32(1), UInt64(3))
    )
    assert_true(disagree.is_model_disagrees())
    assert_true(RequestNeedError.CountWithoutModel().is_count_without_model())
    assert_true(RequestNeedError.CountDisagrees(UInt32(1), UInt64(2)).is_count_disagrees())
    assert_false(Bool(disagree.field()))
    var field = RequestNeedError.Field(AccelError.BadModel(String("X")))
    assert_true(Bool(field.field()))
    assert_equal(
        String(disagree),
        'accelerator.model "a" names another model than gpu_class "b"',
    )
    var a = _object(vendor=String("nvidia"))
    assert_true(a == _object(vendor=String("nvidia")))
    assert_true(a != _object(vendor=String("amd")))
    var need = RequestNeed(UInt64(1), String("x"), List[CapEntry]())
    assert_true(need == RequestNeed(UInt64(1), String("x"), List[CapEntry]()))
    assert_true(need != RequestNeed(UInt64(2), String("x"), List[CapEntry]()))


def main() raises:
    test_every_alias_row_is_well_formed()
    test_an_unknown_name_matches_only_an_identical_one()
    test_a_node_reports_its_accelerator_and_a_request_names_its_need()
    test_accelerator_keys_are_validated_and_round_trip()
    test_todays_pair_converts_to_the_same_booking_and_its_keys()
    test_stated_capabilities_must_agree_with_the_booked_pair()
    test_the_object_converts_to_its_booking_and_keys()
    test_a_pair_and_an_object_must_agree()
    test_a_conversion_reads_the_model_and_the_count_of_the_pair()
    test_request_need_errors_compare_by_variant()
    print("test_accel: PASS")
