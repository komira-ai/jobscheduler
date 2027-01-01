# =============================================================================
# test_admission_ever.mojo: admission of a request to a pool: whether anything
# could ever serve it, decided before the request is queued.
#
# The port of crates/js-sched/src/admission_ever_tests.rs: the tests
# a_busy_capable_host_is_not_a_refusal, a_draining_only_pool_refuses,
# an_unreadable_catalog_counts_as_may_offer,
# an_offer_unavailable_now_still_admits,
# a_static_only_pool_without_a_capable_host_refuses,
# a_disabled_or_zero_share_provider_does_not_count,
# an_offer_outside_the_pool_limits_does_not_count,
# an_unpriced_offer_under_a_price_limit_does_not_count,
# a_host_whose_shape_or_facts_miss_is_not_capable,
# a_request_outside_a_providers_capabilities_does_not_count,
# only_an_offer_that_fits_admits, a_capable_host_comes_before_a_provider,
# a_host_whose_ceiling_lacks_the_port_is_not_capable,
# a_host_whose_network_ceiling_is_below_the_job_level_is_not_capable,
# a_host_that_advertised_no_ports_is_not_capable_of_a_job_with_ports,
# a_provider_without_host_ports_is_passed_over_for_a_job_with_ports,
# a_layered_job_is_capable_only_on_a_host_that_reports_layered_rootfs,
# a_vm_job_with_mounts_is_capable_only_on_a_host_that_reports_vm_mounts,
# a_job_naming_providers_is_capable_only_on_a_host_that_reports_each and
# a_host_is_capable_only_at_the_least_os_version.
#
# Differences from the Rust tests: a pool is a `List` built by the helpers
# `_hosts` and `_providers` (the views are not implicitly copyable), and the
# struct update syntax `..base` is a copy of the base with the field set.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Offer, PriceUnit, ProviderCaps
from js_sched.admission_ever import (
    Admitted,
    CatalogView,
    HostState,
    HostView,
    Path,
    PoolLimits,
    ProviderView,
    can_ever_serve,
    required,
)
from js_types import (
    Accelerator,
    AcceleratorNeed,
    Capabilities,
    ExecMode,
    HostId,
    IsaLevel,
    JobNetwork,
    Model,
    Requirements,
    Resources,
    accelerator_of,
)

comptime GIB: UInt64 = 1 << 30
comptime HOST = Admitted.Accept(Path.CapableHost)
comptime OFFER = Admitted.Accept(Path.MayOffer)


def _a10() raises -> Resources:
    return Resources.new(UInt64(8000), UInt64(32) * GIB, UInt64(1), Optional[String]("nvidia-a10"))


def _class(cpu: UInt64, mem: UInt64, gpus: UInt64, class_name: Optional[String]) raises -> Requirements:
    """`wanted()` with its resources and its accelerator need replaced."""
    var out = _wanted()
    out.resources = Resources.new(cpu, mem, gpus, class_name)
    out.accelerator = AcceleratorNeed.booked(out.resources)
    return out^


def _wanted() raises -> Requirements:
    """Four cores, 16 GiB and one `nvidia-a10`, on Linux x86_64."""
    var resources = Resources.new(UInt64(4000), UInt64(16) * GIB, UInt64(1), Optional[String]("nvidia-a10"))
    var need = AcceleratorNeed.booked(resources)
    return Requirements(
        resources=resources^,
        disk_bytes=None,
        os=Optional[String]("linux"),
        arch=Optional[String]("x86_64"),
        isa_level=None,
        os_version=None,
        exec=None,
        accelerator=need^,
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def _facts() -> Capabilities:
    var out = Capabilities()
    _ = out.insert(String("os"), String("linux"))
    _ = out.insert(String("arch"), String("x86_64"))
    _ = out.insert(String("disk-gib"), String("100"))
    _ = out.insert(String("isa_level"), String("x86-64-v3"))
    _ = out.insert(String("exec"), String("container"))
    return out^


def _host(name: String) raises -> HostView:
    """A serving host of eight cores, 32 GiB and one `nvidia-a10`."""
    return HostView(
        id=HostId.new(name),
        state=HostState.Serving,
        draining=False,
        total=_a10(),
        facts=_facts(),
    )


def _in_state(state: HostState) raises -> HostView:
    var view = _host("h1")
    view.state = state
    return view^


def _offer(id: String) raises -> Offer:
    """An offer of eight cores, 32 GiB, 200 GiB of disk and one `nvidia-a10`,
    available, at 100 cents an hour."""
    return Offer(
        id=id,
        zone=Optional[String]("zone-a"),
        cpu_millis=UInt64(8000),
        memory_bytes=UInt64(32) * GIB,
        disk_bytes=UInt64(200) * GIB,
        accelerator=Optional[Accelerator](accelerator_of(Model.parse("nvidia-a10"), UInt32(1), None)),
        os="linux",
        arch="x86_64",
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](UInt64(100)),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=None,
        quota=None,
        block=None,
    )


def _caps(host_ports: Bool = False) raises -> ProviderCaps:
    var os = List[String]()
    os.append("linux")
    var arch = List[String]()
    arch.append("x86_64")
    var accelerators = List[Model]()
    accelerators.append(Model.parse("nvidia-a10"))
    return ProviderCaps.new(os, arch, accelerators, True, host_ports)


def _cloud(var catalog: CatalogView) raises -> ProviderView:
    """An enabled launching provider with a share of four, no limits, and
    `catalog`."""
    return ProviderView(
        kind_is_static=False,
        enabled=True,
        share=UInt32(4),
        capabilities=_caps(),
        catalog=catalog^,
        limits=PoolLimits(),
    )


def _offers_of(var one: Offer) -> CatalogView:
    var offers = List[Offer]()
    offers.append(one^)
    return CatalogView.Offers(offers^)


def _fitting() raises -> ProviderView:
    return _cloud(_offers_of(_offer("a10")))


def _statics() raises -> ProviderView:
    """The `static` provider: it launches nothing. It is given a catalog that
    would admit, so that a check that read it would be caught."""
    var view = _cloud(_offers_of(_offer("listed")))
    view.kind_is_static = True
    return view^


def _hosts(var a: HostView) -> List[HostView]:
    var out = List[HostView]()
    out.append(a^)
    return out^


def _hosts2(var a: HostView, var b: HostView) -> List[HostView]:
    var out = _hosts(a^)
    out.append(b^)
    return out^


def _none_hosts() -> List[HostView]:
    return List[HostView]()


def _providers(var a: ProviderView) -> List[ProviderView]:
    var out = List[ProviderView]()
    out.append(a^)
    return out^


def _providers2(var a: ProviderView, var b: ProviderView) -> List[ProviderView]:
    var out = _providers(a^)
    out.append(b^)
    return out^


def _no_providers() -> List[ProviderView]:
    return List[ProviderView]()


def _ever_hosts(req: Requirements, hosts: List[HostView]) -> Admitted:
    return can_ever_serve(req, hosts, _no_providers())


def _ever_providers(req: Requirements, providers: List[ProviderView]) -> Admitted:
    return can_ever_serve(req, _none_hosts(), providers)


def test_a_busy_capable_host_is_not_a_refusal() raises:
    """A host that fits is capable whether it is serving, busy, lost or cordoned: busy and lost hosts are unknown, not
    absent, and a cordon ends by intent. Catches admission treating a busy or silent host as absent, which would refuse
    a request that only has to wait."""
    var states = List[HostState]()
    states.append(HostState.Serving)
    states.append(HostState.Busy)
    states.append(HostState.Lost)
    states.append(HostState.Cordoned)
    for state in states:
        assert_equal(_ever_hosts(_wanted(), _hosts(_in_state(state))), HOST)


def test_a_draining_only_pool_refuses() raises:
    """A pool whose one fitting host is draining (leaving the pool) refuses, and a serving host beside the draining one
    admits. Catches a check that ignores the drain, which would queue a request for a host that is going away."""
    var draining = _host("h1")
    draining.draining = True
    assert_equal(_ever_hosts(_wanted(), _hosts(draining.copy())), Admitted.Refuse)
    assert_equal(_ever_hosts(_wanted(), _hosts2(draining^, _host("h2"))), HOST)


def test_an_unreadable_catalog_counts_as_may_offer() raises:
    """A catalog that could not be read admits as may offer, and a catalog that was read and is empty refuses. Catches an
    unreadable catalog read as an empty one."""
    assert_equal(_ever_providers(_wanted(), _providers(_cloud(CatalogView.Unread()))), OFFER)
    var empty = _providers(_cloud(CatalogView.Offers(List[Offer]())))
    assert_equal(_ever_providers(_wanted(), empty), Admitted.Refuse)


def test_an_offer_unavailable_now_still_admits() raises:
    """An offer that fits but is not available now admits. Catches admission asking whether an offer is available, which
    is the acquire's question, not "ever"."""
    var gone = _offer("a10")
    gone.available = False
    assert_equal(_ever_providers(_wanted(), _providers(_cloud(_offers_of(gone^)))), OFFER)


def test_a_static_only_pool_without_a_capable_host_refuses() raises:
    """A pool whose only provider is `static` refuses with no host, and with only a host too small, and admits by its
    host when a capable one is busy. Catches a static provider counted as may offer."""
    assert_equal(_ever_providers(_wanted(), _providers(_statics())), Admitted.Refuse)
    var small = _host("small")
    small.total = Resources.new(UInt64(2000), UInt64(32) * GIB, UInt64(1), Optional[String]("nvidia-a10"))
    assert_equal(can_ever_serve(_wanted(), _hosts(small^), _providers(_statics())), Admitted.Refuse)
    assert_equal(can_ever_serve(_wanted(), _hosts(_in_state(HostState.Busy)), _providers(_statics())), HOST)
    var unread = _statics()
    unread.catalog = CatalogView.Unread()
    assert_equal(_ever_providers(_wanted(), _providers(unread^)), Admitted.Refuse)


def test_a_disabled_or_zero_share_provider_does_not_count() raises:
    """A provider that is not enabled, and one with a share of zero, each with a fitting offer, refuse, and the same
    provider enabled with a share of one admits."""
    var disabled = _fitting()
    disabled.enabled = False
    assert_equal(_ever_providers(_wanted(), _providers(disabled^)), Admitted.Refuse)
    var unshared = _fitting()
    unshared.share = UInt32(0)
    assert_equal(_ever_providers(_wanted(), _providers(unshared^)), Admitted.Refuse)
    var one = _fitting()
    one.share = UInt32(1)
    assert_equal(_ever_providers(_wanted(), _providers(one^)), OFFER)


def _limited(var limits: PoolLimits) raises -> ProviderView:
    var view = _fitting()
    view.limits = limits^
    return view^


def _strs(a: String, b: String = String()) -> List[String]:
    var out = List[String]()
    out.append(a)
    if b.byte_length() > 0:
        out.append(b)
    return out^


def test_an_offer_outside_the_pool_limits_does_not_count() raises:
    """A fitting offer whose instance type the pool does not allow refuses, as does one above the maximum price; one at
    the maximum price, and each with its limit removed, admits."""
    var typed = PoolLimits(Optional[List[String]](_strs("other")), None)
    var cheap = PoolLimits(None, Optional[UInt64](UInt64(99)))
    assert_equal(_ever_providers(_wanted(), _providers(_limited(typed^))), Admitted.Refuse)
    assert_equal(_ever_providers(_wanted(), _providers(_limited(cheap^))), Admitted.Refuse)
    var allowed = PoolLimits(Optional[List[String]](_strs("other", "a10")), Optional[UInt64](UInt64(100)))
    assert_equal(_ever_providers(_wanted(), _providers(_limited(allowed^))), OFFER)
    assert_equal(_ever_providers(_wanted(), _providers(_limited(PoolLimits()))), OFFER)


def test_an_unpriced_offer_under_a_price_limit_does_not_count() raises:
    """A fitting offer with no price refuses under a price limit and admits without one: the scaler never launches an
    unpriced offer under a limit."""
    var unpriced = _offer("a10")
    unpriced.price_cents_per_hour = None
    var under = _cloud(_offers_of(unpriced.copy()))
    under.limits = PoolLimits(None, Optional[UInt64](UInt64(1_000_000)))
    assert_equal(_ever_providers(_wanted(), _providers(under^)), Admitted.Refuse)
    var free = _cloud(_offers_of(unpriced^))
    assert_equal(_ever_providers(_wanted(), _providers(free^)), OFFER)


def test_a_host_whose_shape_or_facts_miss_is_not_capable() raises:
    """A host is not capable when what the pool books of it is too small in any dimension, or when its facts miss the
    request's `os`, `arch`, `disk-gib`, `isa_level` or `exec`, and it is when its facts meet each of them exactly."""
    var exact = _wanted()
    exact.disk_bytes = Optional[UInt64](UInt64(99) * GIB + 1)
    exact.isa_level = Optional[IsaLevel](IsaLevel.parse("x86-64-v3"))
    exact.exec = Optional[ExecMode](ExecMode.Container)
    assert_equal(_ever_hosts(exact, _hosts(_host("h1"))), HOST)
    var misses = List[Requirements]()
    var m = exact.copy()
    m.os = Optional[String]("macos")
    misses.append(m^)
    m = exact.copy()
    m.arch = Optional[String]("arm64")
    misses.append(m^)
    m = exact.copy()
    m.disk_bytes = Optional[UInt64](UInt64(100) * GIB + 1)
    misses.append(m^)
    m = exact.copy()
    m.isa_level = Optional[IsaLevel](IsaLevel.parse("x86-64-v4"))
    misses.append(m^)
    m = exact.copy()
    m.exec = Optional[ExecMode](ExecMode.SandboxExec)
    misses.append(m^)
    m = exact.copy()
    m.resources = Resources.new(UInt64(8001), GIB, UInt64(0), None)
    misses.append(m^)
    m = exact.copy()
    m.resources = Resources.new(UInt64(1000), UInt64(32) * GIB + 1, UInt64(0), None)
    misses.append(m^)
    m = exact.copy()
    m.resources = Resources.new(UInt64(1000), GIB, UInt64(2), Optional[String]("nvidia-a10"))
    m.accelerator = AcceleratorNeed.booked(m.resources)
    misses.append(m^)
    m = exact.copy()
    m.resources = Resources.new(UInt64(1000), GIB, UInt64(1), Optional[String]("nvidia-h100"))
    m.accelerator = AcceleratorNeed.booked(m.resources)
    misses.append(m^)
    for miss in misses:
        assert_equal(_ever_hosts(miss, _hosts(_host("h1"))), Admitted.Refuse)


def test_a_request_outside_a_providers_capabilities_does_not_count() raises:
    """A provider never admits a request outside its capabilities, its catalog read or not: another operating system,
    another architecture or another GPU class. A request that names none of them is inside any provider's."""
    var outside = List[Requirements]()
    var a = _wanted()
    a.os = Optional[String]("macos")
    outside.append(a^)
    var b = _wanted()
    b.arch = Optional[String]("arm64")
    outside.append(b^)
    outside.append(_class(UInt64(1000), GIB, UInt64(1), Optional[String]("nvidia-h100")))
    for req in outside:
        var unread = _providers(_cloud(CatalogView.Unread()))
        assert_equal(_ever_providers(req, unread), Admitted.Refuse)
    var plain = _wanted()
    plain.resources = Resources.new(UInt64(1000), GIB, UInt64(0), None)
    plain.os = None
    plain.arch = None
    plain.accelerator = None
    var bare = _cloud(CatalogView.Unread())
    bare.capabilities = ProviderCaps()
    assert_equal(_ever_providers(plain, _providers(bare^)), OFFER)


def test_only_an_offer_that_fits_admits() raises:
    """An offer too small for the request does not admit, and one fitting offer among several does."""
    var small = _offer("small")
    small.cpu_millis = UInt64(2000)
    var alone = _providers(_cloud(_offers_of(small.copy())))
    assert_equal(_ever_providers(_wanted(), alone), Admitted.Refuse)
    var offers = List[Offer]()
    offers.append(small^)
    offers.append(_offer("a10"))
    var among = _providers(_cloud(CatalogView.Offers(offers^)))
    assert_equal(_ever_providers(_wanted(), among), OFFER)


def test_a_capable_host_comes_before_a_provider() raises:
    """The order: a capable host admits as a capable host even when a provider may offer too, and a later provider that
    may offer admits when an earlier one may not."""
    var providers = _providers2(_cloud(CatalogView.Offers(List[Offer]())), _cloud(CatalogView.Unread()))
    assert_equal(can_ever_serve(_wanted(), _hosts(_host("h1")), providers), HOST)
    assert_equal(_ever_providers(_wanted(), providers), OFFER)
    assert_equal(can_ever_serve(_wanted(), _none_hosts(), _no_providers()), Admitted.Refuse)


def _advertising(name: String, pairs: List[String]) raises -> HostView:
    """A host that reports `pairs` (key, value, key, value, ...) beside the usual facts."""
    var view = _host(name)
    var i = 0
    while i < len(pairs):
        _ = view.facts.insert(pairs[i], pairs[i + 1])
        i += 2
    return view^


def _kv(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def _networked(network: JobNetwork, ports: List[UInt16]) raises -> Requirements:
    """`wanted()` declaring the host ports `ports` and asking for the network `network`."""
    var out = _wanted()
    out.network = network
    out.host_ports = ports.copy()
    return out^


def _ports(*items: UInt16) -> List[UInt16]:
    var out = List[UInt16]()
    for item in items:
        out.append(item)
    return out^


def test_a_host_whose_ceiling_lacks_the_port_is_not_capable() raises:
    """A host whose advertised ports lack a port the job declares is not capable, and the pool admits through a second
    host that forwards it. Catches admission that queues a job for a port no host forwards."""
    var narrow = _advertising("h1", _kv("egress", "allow-list", "egress-ports", "9000"))
    var req = _networked(JobNetwork.AllowList, _ports(UInt16(8080)))
    assert_equal(_ever_hosts(req, _hosts(narrow.copy())), Admitted.Refuse)
    var wide = _advertising("h2", _kv("egress", "allow-list", "egress-ports", "80,8000-8100"))
    assert_equal(_ever_hosts(req, _hosts2(narrow^, wide^)), HOST)


def test_a_host_whose_network_ceiling_is_below_the_job_level_is_not_capable() raises:
    """A host whose network ceiling is below the job's level is not capable (none and allow-list against open), and a
    host at the level is. Catches admission that ignores the level a host advertises."""
    var req = _networked(JobNetwork.Open, _ports())
    var none = _advertising("h1", _kv("egress", "none"))
    var listed = _advertising("h2", _kv("egress", "allow-list"))
    assert_equal(_ever_hosts(req, _hosts2(none.copy(), listed.copy())), Admitted.Refuse)
    var open = _advertising("h3", _kv("egress", "open"))
    var all = _hosts2(none^, listed^)
    all.append(open^)
    assert_equal(_ever_hosts(req, all), HOST)


def test_a_host_that_advertised_no_ports_is_not_capable_of_a_job_with_ports() raises:
    """A host that advertised no ceiling (an agent from before the keys) is not capable of a job that declares a port,
    and is of one that asks for no network and no port. Catches an absent ceiling read as permissive."""
    var with_port = _networked(JobNetwork.None_, _ports(UInt16(8080)))
    assert_equal(_ever_hosts(with_port, _hosts(_host("h1"))), Admitted.Refuse)
    var plain = _networked(JobNetwork.None_, _ports())
    assert_equal(_ever_hosts(plain, _hosts(_host("h1"))), HOST)


def test_a_provider_without_host_ports_is_passed_over_for_a_job_with_ports() raises:
    """With no capable host a provider without the host-port capability is passed over for a job that declares a port,
    offers for one that declares none, and a provider with the capability offers for the job with a port. Catches a
    platform that cannot forward ports admitted for a job that needs one."""
    var with_port = _networked(JobNetwork.None_, _ports(UInt16(8080)))
    var plain = _networked(JobNetwork.None_, _ports())
    assert_equal(_ever_providers(with_port, _providers(_cloud(CatalogView.Unread()))), Admitted.Refuse)
    assert_equal(_ever_providers(plain, _providers(_cloud(CatalogView.Unread()))), OFFER)
    var with_ports = _cloud(CatalogView.Unread())
    with_ports.capabilities = _caps(True)
    assert_equal(_ever_providers(with_port, _providers(with_ports^)), OFFER)


def test_a_layered_job_is_capable_only_on_a_host_that_reports_layered_rootfs() raises:
    """A job naming layers, mounts or host ports is capable only on a host that reports `layered-rootfs=true`: a host
    that reports nothing, or another value, is not capable, and a pool with one that reports it admits through that host;
    a job that names none of them is capable on a host that does not report it. Catches admission that queues a layered
    job no host can be sent."""
    var layered = _wanted()
    layered.layered_rootfs = True
    var silent = _host("h1")
    var other = _advertising("h2", _kv("layered-rootfs", "false"))
    var reporting = _advertising("h3", _kv("layered-rootfs", "true"))
    assert_equal(_ever_hosts(layered, _hosts2(silent.copy(), other.copy())), Admitted.Refuse)
    var pool = _hosts2(silent.copy(), other^)
    pool.append(reporting^)
    assert_equal(_ever_hosts(layered, pool), HOST)
    assert_equal(_ever_hosts(_wanted(), _hosts(silent^)), HOST)


def test_a_vm_job_with_mounts_is_capable_only_on_a_host_that_reports_vm_mounts() raises:
    """A VM job with mounts is capable only on a host that reports `vm-mounts=true`: a host that reports nothing,
    another value, or only `layered-rootfs=true` is not capable, and a pool with one that reports it admits through that
    host; a host that reports only `vm-mounts` is not capable for a container job's layered root. Catches admission that
    queues a VM job with mounts no host can be sent, and one key taken for the other."""
    var mounted = _wanted()
    mounted.vm_mounts = True
    var silent = _host("h1")
    var other = _advertising("h2", _kv("vm-mounts", "false"))
    var layered_only = _advertising("h3", _kv("layered-rootfs", "true"))
    var reporting = _advertising("h4", _kv("vm-mounts", "true"))
    var lacking = _hosts2(silent.copy(), other.copy())
    lacking.append(layered_only.copy())
    assert_equal(_ever_hosts(mounted, lacking), Admitted.Refuse)
    var pool = _hosts2(silent^, other^)
    pool.append(layered_only.copy())
    pool.append(reporting.copy())
    assert_equal(_ever_hosts(mounted, pool), HOST)
    var layered = _wanted()
    layered.layered_rootfs = True
    assert_equal(_ever_hosts(layered, _hosts(reporting^)), Admitted.Refuse)
    assert_equal(_ever_hosts(layered, _hosts(layered_only^)), HOST)
    assert_true(required(mounted).contains("vm-mounts"))
    assert_false(required(mounted).contains("layered-rootfs"))
    assert_false(required(_wanted()).contains("vm-mounts"))


def test_a_job_naming_providers_is_capable_only_on_a_host_that_reports_each() raises:
    """A job naming mount providers is capable only on a host that reports `mount-provider.<name>=true` for every name:
    a host with one of two, or with the key set to another value, is not capable, and a pool with a host that reports
    both admits through it. Catches admission that queues a job whose provider no host of the pool has, or that treats one
    provider of two as enough."""
    var wants = _wanted()
    wants.layered_rootfs = True
    wants.mount_providers = _strs("cache", "tierstore")
    var silent = _advertising("h1", _kv("layered-rootfs", "true"))
    var one = _advertising("h2", _kv("layered-rootfs", "true", "mount-provider.tierstore", "true"))
    var other = _advertising(
        "h3",
        _kv("layered-rootfs", "true", "mount-provider.cache", "false", "mount-provider.tierstore", "true"),
    )
    var lacking = _hosts2(silent.copy(), one.copy())
    lacking.append(other.copy())
    assert_equal(_ever_hosts(wants, lacking), Admitted.Refuse)
    var both = _advertising(
        "h4",
        _kv("layered-rootfs", "true", "mount-provider.cache", "true", "mount-provider.tierstore", "true"),
    )
    var pool = _hosts2(silent^, one^)
    pool.append(other^)
    pool.append(both^)
    assert_equal(_ever_hosts(wants, pool), HOST)


def _with_version(version: Optional[String]) raises -> HostView:
    var view = _host("h1")
    if version:
        _ = view.facts.insert(String("os_version"), version.value())
    return view^


def test_a_host_is_capable_only_at_the_least_os_version() raises:
    """A job asking for a least `os_version` can ever run on a host that reports that major version or a later one, in
    the host's full version text too, and not on a host that reports an earlier one or none. Catches a requirement that
    drops the version from what the host must report, which would place a macOS 26 job on a macOS 15 host."""
    var asks_26 = _wanted()
    asks_26.os_version = Optional[UInt32](UInt32(26))
    for serves in _strs("26", "26.1"):
        assert_equal(_ever_hosts(asks_26, _hosts(_with_version(Optional[String](serves)))), HOST)
    assert_equal(_ever_hosts(asks_26, _hosts(_with_version(Optional[String]("27")))), HOST)
    for refuses in _strs("15", "15.7.2"):
        assert_equal(_ever_hosts(asks_26, _hosts(_with_version(Optional[String](refuses)))), Admitted.Refuse)
    assert_equal(_ever_hosts(asks_26, _hosts(_with_version(Optional[String]("beta")))), Admitted.Refuse)
    assert_equal(_ever_hosts(asks_26, _hosts(_with_version(Optional[String]()))), Admitted.Refuse)
    assert_equal(_ever_hosts(_wanted(), _hosts(_with_version(Optional[String]()))), HOST)


def test_an_admission_and_its_path_compare_and_print() raises:
    assert_true(Path.CapableHost != Path.MayOffer)
    assert_false(Path.CapableHost != Path.CapableHost)
    assert_equal(String(Path.CapableHost), "CapableHost")
    assert_equal(String(Path.MayOffer), "MayOffer")
    assert_true(Admitted.Refuse != Admitted.Accept(Path.MayOffer))
    assert_false(Admitted.Refuse != Admitted.Refuse)
    assert_true(Admitted.Accept(Path.MayOffer) != Admitted.Accept(Path.CapableHost))
    assert_equal(String(Admitted.Refuse), "Refuse")
    assert_equal(String(Admitted.Accept(Path.MayOffer)), "Accept(MayOffer)")


def main() raises:
    test_an_admission_and_its_path_compare_and_print()
    test_a_busy_capable_host_is_not_a_refusal()
    test_a_draining_only_pool_refuses()
    test_an_unreadable_catalog_counts_as_may_offer()
    test_an_offer_unavailable_now_still_admits()
    test_a_static_only_pool_without_a_capable_host_refuses()
    test_a_disabled_or_zero_share_provider_does_not_count()
    test_an_offer_outside_the_pool_limits_does_not_count()
    test_an_unpriced_offer_under_a_price_limit_does_not_count()
    test_a_host_whose_shape_or_facts_miss_is_not_capable()
    test_a_request_outside_a_providers_capabilities_does_not_count()
    test_only_an_offer_that_fits_admits()
    test_a_capable_host_comes_before_a_provider()
    test_a_host_whose_ceiling_lacks_the_port_is_not_capable()
    test_a_host_whose_network_ceiling_is_below_the_job_level_is_not_capable()
    test_a_host_that_advertised_no_ports_is_not_capable_of_a_job_with_ports()
    test_a_provider_without_host_ports_is_passed_over_for_a_job_with_ports()
    test_a_layered_job_is_capable_only_on_a_host_that_reports_layered_rootfs()
    test_a_vm_job_with_mounts_is_capable_only_on_a_host_that_reports_vm_mounts()
    test_a_job_naming_providers_is_capable_only_on_a_host_that_reports_each()
    test_a_host_is_capable_only_at_the_least_os_version()
    print("test_admission_ever: PASS")
