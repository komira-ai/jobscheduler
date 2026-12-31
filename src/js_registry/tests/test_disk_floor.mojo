# Ported from crates/js-registry/tests/disk_floor.rs. A join answers the
# refusal or the disk booked, so the Rust `Result<Option<u64>, Refusal>`
# is the pair `Joined` (the booked disk, none for no host listed, or the
# refusal).

from std.testing import assert_equal, assert_false, assert_true

from js_caps import SCRATCH_DEFAULT_GIB, SCRATCH_QUOTA, SCRATCH_QUOTA_PROJECT
from js_registry import ConfigError, PoolConfig, Refusal, ShapeFault
from js_registry.testing import class_, cred, fixture_of, hello, map
from js_types import ProviderId, Resources, Shape
from js_wire import HeldRun, HeldState, Hello

comptime GIB: UInt64 = UInt64(1) << 30


def pool(disk: UInt64, quota: Bool) raises -> PoolConfig:
    var resources = Resources.new(4000, UInt64(8) << 30, 0, Optional[String]()).with_disk_bytes(disk)
    var pairs = List[Tuple[String, String]]()
    pairs.append(("os", "macos"))
    var caps = map(pairs)
    if quota:
        caps.insert(String(SCRATCH_QUOTA), String(SCRATCH_QUOTA_PROJECT))
    return PoolConfig.new(ProviderId.new("builders"), class_(), Shape.new(resources^, caps^), 4)


def host_hello(disk: UInt64, quota: Optional[String], default_gib: Optional[String]) -> Hello:
    var claim = hello("a")
    claim.shape.disk_bytes = disk
    if quota:
        claim.capabilities.insert(String(SCRATCH_QUOTA), quota.value())
    if default_gib:
        claim.capabilities.insert(String(SCRATCH_DEFAULT_GIB), default_gib.value())
    return claim^


struct Joined(Movable):
    var refusal: Optional[Refusal]
    var booked: Optional[UInt64]

    def __init__(out self, var refusal: Optional[Refusal], booked: Optional[UInt64]):
        self.refusal = refusal^
        self.booked = booked


def join(var config: PoolConfig, claim: Hello) raises -> Joined:
    var fx = fixture_of(config^)
    var refusal = Optional[Refusal]()
    try:
        _ = fx.hello(claim, cred("t"))
    except e:
        refusal = Optional[Refusal](e^)
    var booked = Optional[UInt64]()
    var hosts = fx.registry.hosts()
    if len(hosts) > 0:
        booked = Optional[UInt64](hosts[0].shape.resources().disk_bytes())
    return Joined(refusal^, booked)


def _joined_with(var config: PoolConfig, disk: UInt64) raises -> Joined:
    return join(config^, host_hello(disk, Optional[String]("project"), Optional[String]("10")))


def assert_booked(joined: Joined, want: UInt64) raises:
    assert_false(Bool(joined.refusal))
    assert_equal(joined.booked.value(), want)


def assert_refused(joined: Joined, fault: ShapeFault) raises:
    assert_true(joined.refusal.value() == Refusal.ShapeNotAccepted(fault))


# (ported)
def test_disk_is_booked_at_what_the_host_offers_and_the_quota_rules_judge_it() raises:
    assert_booked(_joined_with(pool(25 * GIB, True), 25 * GIB - 1), 25 * GIB - 1)
    assert_booked(_joined_with(pool(25 * GIB, True), 25 * GIB), 25 * GIB)
    assert_booked(_joined_with(pool(25 * GIB, True), 30 * GIB), 30 * GIB)
    assert_refused(_joined_with(pool(25 * GIB, True), 5 * GIB), ShapeFault.QuotaDefaultUnfit)
    var legacy = _joined_with(pool(25 * GIB, True), 0)
    assert_refused(legacy, ShapeFault.QuotaDefaultUnfit)
    assert_equal(String(legacy.refusal.value().reason().value()), "quota-default-unfit")
    assert_booked(_joined_with(pool(25 * GIB, True), 10 * GIB), 10 * GIB)
    # A pool that books disk and names no quota refuses a host that reports a
    # quota and no disk: the host is booked none where it books its default.
    assert_refused(_joined_with(pool(25 * GIB, False), 0), ShapeFault.QuotaWithoutPoolDisk)
    assert_booked(_joined_with(pool(25 * GIB, False), GIB), GIB)
    # A pool that books no disk and names no quota joins a host that reports
    # none, and refuses one that reports a quota.
    var plain = join(pool(0, False), host_hello(0, Optional[String](), Optional[String]()))
    assert_false(Bool(plain.refusal))
    var quota_no_disk = _joined_with(pool(0, False), 0)
    assert_refused(quota_no_disk, ShapeFault.QuotaWithoutPoolDisk)
    var refusal = quota_no_disk.refusal.value().copy()
    assert_equal(String(refusal.reason().value()), "quota-without-pool-disk")
    assert_equal(String(refusal.code()), "shape-not-accepted")
    # A quota that reports no usable default books nothing on either side.
    var unusable = join(pool(0, False), host_hello(0, Optional[String]("project"), Optional[String]("0")))
    assert_false(Bool(unusable.refusal))


# (ported)
def test_checked_refuses_a_quota_pool_without_disk() raises:
    var refused = False
    var quota_pool = pool(0, True)
    try:
        _ = quota_pool^.checked()
    except e:
        refused = e == ConfigError.QuotaWithoutDisk()
    assert_true(refused)
    assert_true(pool(0, False).checked() == pool(0, False))
    assert_true(pool(GIB, True).checked() == pool(GIB, True))
    assert_true(pool(GIB, False).checked() == pool(GIB, False))


# (ported)
def test_a_quota_pool_refuses_a_host_without_a_default_that_fits() raises:
    var quotas = List[Optional[String]]()
    var defaults = List[Optional[String]]()
    var huge = String(UInt64.MAX)
    quotas.append(Optional[String]("project"))
    defaults.append(Optional[String]("26"))
    quotas.append(Optional[String]("project"))
    defaults.append(Optional[String]("8589934592"))
    quotas.append(Optional[String]("project"))
    defaults.append(Optional[String](huge))
    quotas.append(Optional[String]("project"))
    defaults.append(Optional[String]("0"))
    quotas.append(Optional[String]("project"))
    defaults.append(Optional[String]("ten"))
    quotas.append(Optional[String]("project"))
    defaults.append(Optional[String]())
    quotas.append(Optional[String]("yes"))
    defaults.append(Optional[String]("10"))
    quotas.append(Optional[String]())
    defaults.append(Optional[String]("10"))
    quotas.append(Optional[String]())
    defaults.append(Optional[String]())
    for i in range(len(quotas)):
        # A quota other than `project` is a capability of the pool the host lacks.
        var fault = ShapeFault.BelowFloor
        if quotas[i] and quotas[i].value() == "project":
            fault = ShapeFault.QuotaDefaultUnfit
        var joined = join(pool(25 * GIB, True), host_hello(25 * GIB, quotas[i], defaults[i]))
        var refusal = joined.refusal.value().copy()
        assert_true(refusal == Refusal.ShapeNotAccepted(fault))
        assert_equal(String(refusal.reason().value()), String(fault.code()))
    assert_false(Bool(join(pool(25 * GIB, True), host_hello(25 * GIB, Optional[String]("project"), Optional[String]("25"))).refusal))
    assert_false(Bool(join(pool(25 * GIB, True), host_hello(25 * GIB, Optional[String]("project"), Optional[String]("1"))).refusal))


# (ported)
def test_each_shape_fault_names_its_condition() raises:
    var faults = List[ShapeFault]()
    var reasons = List[String]()
    var texts = List[String]()
    faults.append(ShapeFault.BelowFloor)
    reasons.append("below-floor")
    texts.append(
        "the host's capabilities do not meet the pool's: a capability, label or GPU class "
        "the pool names is missing or has another value"
    )
    faults.append(ShapeFault.QuotaDefaultUnfit)
    reasons.append("quota-default-unfit")
    texts.append(
        "the pool names scratch-quota and the host's scratch default is absent, zero or "
        "more than the scratch disk the host reports: set the host's scratch-default-gib "
        "within that disk, or give the host more scratch disk"
    )
    faults.append(ShapeFault.QuotaWithoutPoolDisk)
    reasons.append("quota-without-pool-disk")
    texts.append(
        "the host enforces a scratch quota and is booked no disk (the pool books none, or "
        "the host reports none) in a pool that does not name scratch-quota: give the pool "
        "disk_bytes and scratch-quota and the host scratch disk, or run the host without "
        "--scratch-quota"
    )
    for i in range(len(faults)):
        assert_equal(String(faults[i].code()), reasons[i])
        assert_equal(String(faults[i]), texts[i])
        assert_equal(String(Refusal.ShapeNotAccepted(faults[i])), texts[i])


def main() raises:
    test_disk_is_booked_at_what_the_host_offers_and_the_quota_rules_judge_it()
    test_checked_refuses_a_quota_pool_without_disk()
    test_a_quota_pool_refuses_a_host_without_a_default_that_fits()
    test_each_shape_fault_names_its_condition()
    print("test_disk_floor: PASS")
