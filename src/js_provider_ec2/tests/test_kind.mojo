# =============================================================================
# test_kind.mojo: the `ec2` kind: a provider table checked offline and turned
# into a provider. Every provider here is built over the in-memory account.
#
# The port of the first six tests of crates/js-provider-ec2/tests/offline/kind.rs
# (images_config_is_validated_at_parse, each_architecture_gets_its_image_and_
# aarch64_is_arm64, launch_decides_the_second_lock_and_the_default_is_on_demand,
# allowed_instance_types_limit_the_catalog_and_the_launch,
# purchase_and_block_hours_reach_the_catalog and
# each_fault_of_the_table_names_its_field). The seventh, build_checks_the_table_
# then_makes_the_cloud_client, builds the real client and is test_kind_build.mojo,
# which waits for that client.
#
# The API these tests assume (js_provider_ec2/kind.mojo):
#   struct Refused(Copyable, Movable, Equatable, Writable): `field: String` (the
#     field at fault, relative to the provider table) and `reason: String`.
#   struct Context[K: Clock](Copyable, Movable): `scheduler: SchedulerId`,
#     `max_machines: Int` (above zero), `live: Bool`, `clock: K`.
#   struct Built[A: Ec2Api, K: Clock]: `provider: Ec2Provider[A, K,
#     AwsIdentityVerifier]`.
#   build_over[A: Ec2Api, K: Clock](table: TomlValue, ctx: Context[K], api: A)
#     raises Refused -> Built[A, K]: checks every rule that needs no network and
#     makes the provider over `api`. `table` is the provider table of the pool
#     without `kind`, as `toml.parse_toml` reads it. The refusals' fields and
#     words are those of the Rust crate.
# The rig's `FakeEc2` copy shares its account, so the test keeps the fake and
# gives the kind a copy.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken
from clock import ManualClock
from toml import TomlValue, parse_toml

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootPayload,
    HostName,
    Offer,
    Purchase,
    Reason,
    RefusalCode,
    SchedulerId,
    block_on,
)

from js_provider_ec2.fake import FakeEc2
from js_provider_ec2.kind import Built, Context, Refused, build_over
from js_provider_ec2.launch import SCHEDULER_TAG, ImageId
from js_provider_ec2.model import ArchName, GpuInfo, InstanceType, InstanceTypeInfo

comptime IMAGE_X86: String = "ami-0123456789abcdef0"
comptime IMAGE_ARM: String = "ami-0fedcba987654321"
comptime _KNOWN: String = "region, purchase, images, allowed_instance_types, capacity_block_hours"
comptime _IMAGE_RULE: String = "must be ami- followed by 8 to 17 lower-case hexadecimal digits"


def _table(rest: String) raises -> TomlValue:
    """A table with the region, an image for each architecture, and `rest`."""
    var text = String('region = "region-a"\nimages = { x86_64 = "') + IMAGE_X86 + '", arm64 = "' + IMAGE_ARM + '" }\n' + rest
    return parse_toml(text.as_bytes())


def _parsed(text: String) raises -> TomlValue:
    return parse_toml(text.as_bytes())


def _context(live: Bool) raises -> Context[ManualClock]:
    return Context[ManualClock](
        scheduler=SchedulerId.new("sched-one"),
        max_machines=4,
        live=live,
        clock=ManualClock(),
    )


def _account() -> FakeEc2:
    """An account that offers `m7.large` (x86_64) and `c7g.large` (arm64) in one
    zone, on demand and on spot. Neither has a GPU."""
    var fake = FakeEc2()
    var names: List[String] = ["m7.large", "c7g.large"]
    var arches: List[String] = ["x86_64", "arm64"]
    for i in range(2):
        var kinds = List[ArchName]()
        kinds.append(ArchName(arches[i]))
        fake.add_instance_type(
            InstanceTypeInfo(
                name=InstanceType(names[i]),
                vcpus=2,
                memory_mib=8192,
                architectures=kinds^,
                gpus=List[GpuInfo](),
                instance_storage_gb=Optional[UInt64](),
                bare_metal=False,
            )
        )
        fake.add_zone_offering(names[i], "zone-a1")
        fake.add_on_demand_price(names[i], "0.10")
        fake.add_spot_price(names[i], "zone-a1", "0.04")
    return fake^


def _build(table: TomlValue, ctx: Context[ManualClock], var api: FakeEc2) raises Refused -> Built[FakeEc2, ManualClock]:
    return build_over(table, ctx, api^)


def _built(table: TomlValue, live: Bool, fake: FakeEc2) raises -> Built[FakeEc2, ManualClock]:
    return _build(table, _context(live), fake.copy())


def _attempt(table: TomlValue, ctx: Context[ManualClock]) -> Optional[Refused]:
    """The refusal of `table`, if it is refused."""
    var api = _account()
    try:
        _ = build_over(table, ctx, api^)
    except refused:
        return Optional[Refused](refused^)
    return Optional[Refused]()


def _refusal(table: TomlValue) raises -> Refused:
    var found = _attempt(table, _context(False))
    if not found:
        raise Error("the table should be refused")
    return found.take()


def _expect(table: TomlValue, field: String, reason: String) raises:
    var refused = _refusal(table)
    assert_equal(refused.field, field)
    assert_equal(refused.reason, reason, field)


def _offers(built: Built[FakeEc2, ManualClock]) raises -> List[Offer]:
    """The offers the provider lists."""
    return block_on(built.provider.catalog(), CancellationToken.never())


def _request(scheduler: String, acquire: String, offer: Offer) raises -> AcquireRequest:
    """The request to launch `offer` for the acquire `acquire`, named for
    `scheduler`."""
    var id = AcquireId.new(acquire)
    return AcquireRequest(
        acquire=id.copy(),
        pool="pool",
        name=HostName.derive(SchedulerId.new(scheduler), id),
        offer=offer.copy(),
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload("payload"),
    )


def _offer_of(offers: List[Offer], arch: String) raises -> Offer:
    for offer in offers:
        if offer.arch == arch:
            return offer.copy()
    raise Error("no offer of " + arch)


def test_images_config_is_validated_at_parse() raises:
    """The `images` table is checked when the table is parsed, each fault named
    by its field: missing, not a table, empty, an architecture that is not
    arm64, aarch64 or x86_64, a value that is not a string, a value that is not
    an image id (wrong prefix, upper case, too short, too long), and arm64 given
    together with its alias aarch64. It catches an image that is only found
    wrong when a machine is launched."""
    var region = String('region = "region-a"\n')
    _expect(_parsed(region), "images", "required")
    _expect(_parsed(region + 'images = "ami-01234567"'), "images", "must be a table from architecture to image id")
    _expect(_parsed(region + "images = {}"), "images", "must name an image for arm64 or x86_64")
    _expect(
        _parsed(region + 'images = { sparc = "ami-01234567" }'),
        "images.sparc",
        "unknown architecture; known: arm64, aarch64, x86_64",
    )
    _expect(_parsed(region + "images = { x86_64 = 7 }"), "images.x86_64", "must be a string")
    _expect(_parsed(region + 'images = { arm64 = "img-01234567" }'), "images.arm64", _IMAGE_RULE)
    _expect(_parsed(region + 'images = { x86_64 = "ami-0123ABCD" }'), "images.x86_64", _IMAGE_RULE)
    _expect(_parsed(region + 'images = { x86_64 = "ami-0123456" }'), "images.x86_64", _IMAGE_RULE)
    _expect(_parsed(region + 'images = { aarch64 = "ami-012345678901234567" }'), "images.aarch64", _IMAGE_RULE)
    var digits = String("ami-0123456789abcdef0")
    _expect(
        _parsed(region + 'images = { arm64 = "' + digits + '", aarch64 = "' + digits + '" }'),
        "images.aarch64",
        "arm64 is given twice",
    )


def test_each_architecture_gets_its_image_and_aarch64_is_arm64() raises:
    """Each architecture is launched from its own image, aarch64 is read as
    arm64, and an architecture with no image is refused as not allowed with no
    instance launched. It catches an image used for the wrong architecture, an
    alias that is dropped, and a missing image that launches anyway."""
    var fake = _account()
    var aliased = _parsed(
        String('region = "region-a"\nimages = { aarch64 = "')
        + IMAGE_ARM
        + '", x86_64 = "'
        + IMAGE_X86
        + '" }\nallowed_instance_types = ["m7.large", "c7g.large"]'
    )
    var built = _built(aliased, True, fake)
    var offers = _offers(built)
    var x86 = _offer_of(offers, "x86_64")
    var arm = _offer_of(offers, "arm64")
    var answers = List[Acquired]()
    answers.append(built.provider.acquire(_request("sched-one", "acquire-1", x86)))
    answers.append(built.provider.acquire(_request("sched-one", "acquire-2", arm)))
    for answer in answers:
        assert_true(answer.is_accepted(), String(answer))
    var runs = fake.run_requests()
    assert_equal(len(runs), 2)
    assert_true(runs[0].image == ImageId.new(IMAGE_X86).value())
    assert_true(runs[1].image == ImageId.new(IMAGE_ARM).value())

    var only_x86 = _parsed(String('region = "region-a"\nimages = { x86_64 = "') + IMAGE_X86 + '" }')
    var bare = _account()
    var narrow = _built(only_x86, True, bare)
    var refused = narrow.provider.acquire(_request("sched-one", "acquire-3", arm))
    assert_true(refused.is_refused(), String(refused))
    assert_equal(refused.refusal.value().code, RefusalCode.Shape)
    assert_true(refused.refusal.value().reason == Reason.NotAllowed())
    assert_equal(bare.launched(), 0)


def test_launch_decides_the_second_lock_and_the_default_is_on_demand() raises:
    """A pool built live launches over the given account, on demand by default
    since the table has no purchase, tags the instance with its scheduler, holds
    the pool's machine cap, and refuses a host name of another scheduler; a pool
    built not live refuses the same acquire as disabled and launches nothing. It
    catches a pool that ignores `launch`, a default that lists spot, and a
    provider built for another scheduler."""
    var fake = _account()
    var table = _table('allowed_instance_types = ["m7.large", "c7g.large"]')
    var live = _built(table, True, fake)
    assert_equal(live.provider.capacity().can_add.value(), UInt32(4))
    var listed = _offers(live)
    assert_true(len(listed) > 0)
    for offer in listed:
        assert_true(Bool(offer.purchase) and offer.purchase.value() == Purchase.OnDemand(), String(offer))
    var offer = _offer_of(listed, "x86_64")
    var answer = live.provider.acquire(_request("sched-one", "acquire-1", offer))
    assert_true(answer.is_accepted(), String(answer))
    var runs = fake.run_requests()
    assert_equal(len(runs), 1)
    var marked = False
    for t in runs[0].tags:
        if t.key == SCHEDULER_TAG and t.value == "sched-one":
            marked = True
    assert_true(marked)
    var foreign = live.provider.acquire(_request("sched-two", "acquire-2", offer))
    assert_true(foreign.is_refused(), String(foreign))
    assert_equal(foreign.refusal.value().code, RefusalCode.Shape)
    assert_true(foreign.refusal.value().reason == Reason.Name())

    var idle = _account()
    var plan = _built(table, False, idle)
    var denied = plan.provider.acquire(_request("sched-one", "acquire-1", offer))
    assert_true(denied.is_refused(), String(denied))
    assert_equal(denied.refusal.value().code, RefusalCode.Denied)
    assert_true(denied.refusal.value().reason == Reason.Disabled())
    assert_equal(idle.launched(), 0)


def test_allowed_instance_types_limit_the_catalog_and_the_launch() raises:
    """`allowed_instance_types` limits both the catalog (it lists a non-GPU type
    only when the list names it) and the launch (an offer of a type outside the
    list is refused as not allowed, with nothing launched). It catches a list
    that reaches only one of the two."""
    var fake = _account()
    var none = _built(_table(""), True, fake)
    assert_equal(len(_offers(none)), 0)
    var only = _built(_table('allowed_instance_types = ["m7.large"]'), True, fake)
    var listed = _offers(only)
    assert_true(len(listed) > 0)
    for offer in listed:
        assert_equal(offer.arch, "x86_64")
    var offer = _offer_of(listed, "x86_64")
    var outside = offer.copy()
    outside.id = String(offer.id.replace("m7.large", "c7g.large"))
    assert_true(outside.id != offer.id)
    var refused = only.provider.acquire(_request("sched-one", "acquire-1", outside))
    assert_true(refused.is_refused(), String(refused))
    assert_equal(refused.refusal.value().code, RefusalCode.Shape)
    assert_true(refused.refusal.value().reason == Reason.NotAllowed())
    assert_equal(fake.launched(), 0)
    var answer = only.provider.acquire(_request("sched-one", "acquire-1", offer))
    assert_true(answer.is_accepted(), String(answer))
    assert_equal(fake.launched(), 1)


def test_purchase_and_block_hours_reach_the_catalog() raises:
    """`purchase` and `capacity_block_hours` reach the catalog: a spot-only
    table lists only spot offers, and a table with capacity-block asks the
    account for blocks of the length it gives. It catches a purchase list that
    is ignored and a block length that is lost."""
    var fake = _account()
    var spot = _table('purchase = ["spot"]\nallowed_instance_types = ["m7.large"]')
    var listed = _offers(_built(spot, True, fake))
    assert_true(len(listed) > 0)
    for offer in listed:
        assert_true(Bool(offer.purchase) and offer.purchase.value() == Purchase.Spot(), String(offer))
    assert_equal(len(fake.block_hours_asked()), 0)
    var blocks = _table(
        'purchase = ["on-demand", "capacity-block"]\ncapacity_block_hours = 24\nallowed_instance_types = ["m7.large"]'
    )
    _ = _offers(_built(blocks, True, fake))
    var asked = fake.block_hours_asked()
    assert_equal(len(asked), 1)
    assert_equal(asked[0], UInt32(24))


def _fault(rest: String, field: String, reason: String) raises:
    """The table of a region and an x86_64 image with `rest` is refused naming
    `field` and `reason`; a `rest` that is the region line itself replaces
    it."""
    var images = String('images = { x86_64 = "') + IMAGE_X86 + '" }'
    var text: String
    if rest.startswith("region"):
        text = rest + "\n" + images
    else:
        text = String('region = "region-a"\n') + images + "\n" + rest
    var refused = _refusal(_parsed(text))
    assert_equal(refused.field, field, rest)
    assert_equal(refused.reason, reason, rest)


def test_each_fault_of_the_table_names_its_field() raises:
    """Every fault of the table is refused naming its field: an unknown field
    (a key and a secret key are unknown, there is no credential key; the refusal
    lists the known fields), a missing or mistyped `region`, a region that is
    not a region code, a `purchase` that is not an array of strings or is empty,
    unknown or has a duplicate, `allowed_instance_types` that is not an array of
    strings, `capacity_block_hours` that is not a whole number of hours, and
    capacity-block without hours. It catches a typo read as a default, a refusal
    that names nothing, and a wrong type that is ignored."""
    var keys: List[String] = ["api_key", "secret_access_key"]
    for key in keys:
        _expect(_table(key + ' = "x"'), key, "unknown field; known: " + _KNOWN)
    var no_region = _parsed(String('images = { x86_64 = "') + IMAGE_X86 + '" }')
    _expect(no_region, "region", "required")
    _fault("region = 3", "region", "must be a string")
    _fault('purchase = "spot"', "purchase", "must be an array of strings")
    _fault('purchase = ["spot", 3]', "purchase", "must be an array of strings")
    _fault("purchase = []", "purchase", "lists no purchase option")
    _fault('purchase = ["free"]', "purchase", '"free" is not one of on-demand, spot, capacity-block')
    _fault('purchase = ["spot", "spot"]', "purchase", '"spot" is listed twice')
    _fault('allowed_instance_types = "m7.large"', "allowed_instance_types", "must be an array of strings")
    _fault("allowed_instance_types = [7]", "allowed_instance_types", "must be an array of strings")
    _fault('capacity_block_hours = "day"', "capacity_block_hours", "must be a whole number of hours")
    _fault("capacity_block_hours = -1", "capacity_block_hours", "must be a whole number of hours")
    _fault(
        'purchase = ["capacity-block"]',
        "capacity_block_hours",
        "capacity-block needs a length of at least one hour",
    )
    _fault(
        'purchase = ["capacity-block"]\ncapacity_block_hours = 0',
        "capacity_block_hours",
        "capacity-block needs a length of at least one hour",
    )
    var bad_region = _parsed(String('region = "Region A"\nimages = { x86_64 = "') + IMAGE_X86 + '" }')
    _expect(bad_region, "region", "not a region code (lower-case letters, digits and '-', 1 to 32)")


def test_a_context_with_no_room_for_a_machine_is_refused() raises:
    """A context whose `max_machines` is zero or negative is refused naming
    `max_machines`, and one machine is accepted. It catches a pool that builds
    and then refuses every launch as at its cap."""
    var caps: List[Int] = [0, -3]
    for cap in caps:
        var ctx = Context[ManualClock](
            scheduler=SchedulerId.new("sched-one"), max_machines=cap, live=True, clock=ManualClock()
        )
        var found = _attempt(_table(""), ctx)
        if not found:
            raise Error("a cap of " + String(cap) + " should be refused")
        assert_equal(found.value().field, "max_machines")
        assert_equal(found.value().reason, "must be at least one")
    var one = Context[ManualClock](
        scheduler=SchedulerId.new("sched-one"), max_machines=1, live=True, clock=ManualClock()
    )
    assert_true(not _attempt(_table(""), one))


def main() raises:
    test_a_context_with_no_room_for_a_machine_is_refused()
    test_images_config_is_validated_at_parse()
    test_each_architecture_gets_its_image_and_aarch64_is_arm64()
    test_launch_decides_the_second_lock_and_the_default_is_on_demand()
    test_allowed_instance_types_limit_the_catalog_and_the_launch()
    test_purchase_and_block_hours_reach_the_catalog()
    test_each_fault_of_the_table_names_its_field()
    print("test_kind: PASS")
