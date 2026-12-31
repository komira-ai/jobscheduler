# =============================================================================
# test_acquire.mojo: the checks of an acquire that refuse it with nothing sent,
# and the instance a launch makes: its image, its marks, its labels and its
# boot payload.
#
# The port of the_image_is_selected_by_offer_architecture,
# a_provider_that_is_not_enabled_refuses_and_sends_nothing,
# a_dry_run_logs_the_launch_once_and_sends_nothing,
# an_offer_the_provider_does_not_launch_is_refused_as_shape,
# a_host_name_of_another_scheduler_is_refused,
# labels_become_tags_or_the_acquire_is_refused and
# the_launched_instance_carries_the_scheduler_tags
# (crates/js-provider-ec2/tests/offline/acquire.rs), of the two tests of
# offline/payload.rs and of a_label_refusal_says_what_the_rule_is
# (offline/own.rs, through the provider). The launch guard (the cap, the
# unresolved launches, half-marked instances, extras) is test_acquire_guard.mojo.
#
# The Rust tests read the log (a warning that names the architecture, a dry run
# logged once, no line that carries the payload). The log has no capture sink in
# Mojo, so the same behaviour is asserted by the answers: the dry run refuses
# the same acquire again and again and sends nothing, and the payload reaches the
# account byte for byte while no text form of a request, an answer or the user
# data holds it.
#
# The rig these tests assume is the module js_provider_ec2.rig (every test file
# of this group uses it; Mojo test programs cannot import one another, so the
# rig is part of the package as the Lambda provider's rig is). It is the port of
# crates/js-provider-ec2/tests/offline/rig.rs:
#   comptime Strings SCHEDULER = "sched-one", REGION = "region-a", ZONE =
#     "zone-a1", X86_IMAGE = "ami-0123456789abcdef0", ARM_IMAGE =
#     "ami-0123456789abcdef1", CPU_TYPE = "m9.large", ARM_TYPE = "c9g.large",
#     GPU_TYPE = "p9.24xlarge", KEY = "test-key", BLOCK_OFFERING =
#     "cb-0123456789abcdef0"; comptime UInt64 HOLD_MS = 600_000 (the unknown-launch
#     hold in milliseconds, as `Acquired.Deferred` counts), BLOCK_START =
#     1_800_000_000, BLOCK_MINUTES = 1440, BLOCK_END = BLOCK_START + BLOCK_MINUTES * 60.
#   struct Account(Ec2Api, Copyable, Movable): the in-memory account and the
#     faults a test can add that FakeEc2 does not script. `var fake: FakeEc2`
#     (the account itself; a copy of an Account shares the account and the
#     faults, as a copy of a FakeEc2 does). Account.new() raises: an account
#     whose catalog holds CPU_TYPE (2 vCPUs, x86_64), ARM_TYPE (2 vCPUs, arm64)
#     and GPU_TYPE (96 vCPUs, x86_64, eight A100 of 40 GiB, "A100" by NVIDIA),
#     each with 4096 MiB per vCPU, each offered in ZONE and priced on demand at
#     "0.5", and CPU_TYPE priced on spot in ZONE at "0.2". The faults:
#       name_also(self, ids: List[InstanceId]): the next launch that takes
#         effect also names these ids in its answer, which the account holds or not.
#       answer_no_instance(self): every launch from now on takes effect and
#         answers that it started nothing.
#       ignore_tag_filters(self): every read by tags from now on answers every
#         instance of the account.
#       forget_after_terminate(self): every terminate from now on takes effect
#         and leaves the instance unknown to the account at once.
#     Account delegates every Ec2Api method to `fake`; the Rust catalog panic
#     has no Mojo counterpart.
#   struct Rig(Movable): `account: Account`, `clock: ManualClock`, `verifier:
#     FakeIdentityVerifier` (key KEY) and `provider: Ec2Provider[Account,
#     ManualClock, FakeIdentityVerifier]`.
#   rig(config: Ec2Config) raises -> Rig: a fresh Account, a ManualClock at 0,
#     the provider over copies of them with settings() and the verifier.
#   rig_over(account: Account, config: Ec2Config) raises -> Rig: the same over
#     the account given (a provider that restarted), with a clock of its own.
#   settings() raises -> Ec2CatalogSettings: region REGION, purchase on-demand and
#     spot, the allow list CPU_TYPE, ARM_TYPE, GPU_TYPE and "g9g.xlarge", no
#     block hours.
#   config(max_machines: Int) raises -> Ec2Config (scheduler SCHEDULER, region
#     REGION, images(), disabled, dry run); live(max_machines) raises ->
#     Ec2Config (enabled and live); live_x86_only(max_machines) raises (the
#     only image is the x86_64 one); images() raises -> Images (ARM_IMAGE for
#     arm64, X86_IMAGE for x86_64); image(text) raises -> ImageId.
#   type_info(name: String, vcpus: UInt32, arch: String, var gpus: List[GpuInfo])
#     -> InstanceTypeInfo (4096 MiB per vCPU, no storage, not bare metal).
#   candidate() raises -> Offer: the on-demand CPU_TYPE offer in ZONE as the
#     catalog gives it (id "m9.large/on-demand", x86_64, 2000 millicores, 8 GiB,
#     no disk, no accelerator, os linux, ExecMode.Container, 50 cents an hour
#     in UsCents, available, Purchase.OnDemand, no quota, no block).
#   offer(id: String, arch: String) raises -> Offer: candidate() with that id
#     and architecture.
#   block_offering() -> BlockOffering: BLOCK_OFFERING for CPU_TYPE in ZONE, one
#     instance, starting at BLOCK_START for BLOCK_MINUTES, upfront fee "100.00"
#     in "USD". block_offer() raises -> Offer: the offer the catalog makes of it
#     (id "m9.large/capacity-block/cb-0123456789abcdef0", Purchase.CapacityBlock,
#     BlockTerms(offering BLOCK_OFFERING, BLOCK_START, BLOCK_MINUTES, 10_000
#     cents, 1 instance)). account_with_block() raises -> Account: Account.new()
#     that offers block_offering().
#   ask(acquire: String) raises -> AcquireRequest: scheduler SCHEDULER, the name
#     HostName.derive gives it, pool "pool-a", no lifetime, candidate(), no
#     labels, the payload "user-data"; ask_as(scheduler, acquire) raises is the
#     same for another scheduler's name; ask_block(acquire) raises is ask with
#     block_offer().
#   id(text) raises -> InstanceId; host(text) raises -> HostRef (that id's
#     host_ref()); tag(key, value) -> Tag; name_of(scheduler, acquire) raises ->
#     String (the host name's text); marks(scheduler, acquire) raises ->
#     List[Tag] (the three tags a launch carries, in the order "js-scheduler",
#     "js-acquire-id", "Name"); row(id_text, state: InstanceState, tags:
#     List[Tag]) raises -> Instance (CPU_TYPE in ZONE from the X86_IMAGE);
#     ours(id_text, state, acquire) raises -> Instance (row with
#     marks(SCHEDULER, acquire)); stranger(n: Int) -> String (an id nothing
#     launched: "i-0000000000000f" and the three lower-case hexadecimal digits of n).
#
# The API these tests assume of the provider (js_provider_ec2/provider.mojo):
#   Ec2Provider[A: Ec2Api, K: Clock, V: IdentityVerifier](api, clock,
#     catalog: Ec2CatalogSettings, config: Ec2Config, verifier: V),
#     CapacityProvider, Copyable (a copy is the same provider). PAYLOAD_LIMIT:
#     comptime Int = 16_384 and PROVIDER_NAME: comptime String = "ec2" in the same module.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    AcquireRequest,
    Acquired,
    BootPayload,
    Held,
    HostName,
    HostStatus,
    Purchase,
    Reason,
    Refusal,
    RefusalCode,
    SchedulerId,
)
from js_provider_ec2.launch import (
    ACQUIRE_TAG,
    LABEL_PREFIX,
    NAME_TAG,
    SCHEDULER_TAG,
    LaunchPurchase,
    Tag,
)
from js_provider_ec2.model import InstanceType
from js_provider_ec2.own import LabelError
from js_provider_ec2.provider import PAYLOAD_LIMIT
from js_provider_ec2.rig import (
    ARM_IMAGE,
    SCHEDULER,
    X86_IMAGE,
    ZONE,
    ask,
    config,
    live,
    live_x86_only,
    marks,
    name_of,
    offer,
    rig,
    tag,
)


def _refused(code: RefusalCode, var reason: Reason) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=reason^))


def _accepted(answer: Acquired) raises -> Held:
    if not answer.is_accepted():
        raise Error("not accepted: " + String(answer))
    return answer.held.value().copy()


def _repeat(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _same_tags(found: List[Tag], want: List[Tag]) -> Bool:
    if len(found) != len(want):
        return False
    for i in range(len(want)):
        if found[i] != want[i]:
            return False
    return True


def _with_offer(acquire: String, id: String, arch: String) raises -> AcquireRequest:
    var request = ask(acquire)
    request.offer = offer(id, arch)
    return request^


def _with_payload(acquire: String, var text: String) raises -> AcquireRequest:
    var request = ask(acquire)
    request.payload = BootPayload(text^)
    return request^


def test_the_image_is_selected_by_offer_architecture() raises:
    """The image of a launch is the one configured for the architecture of the
    offer (arm64 or x86_64); an offer of an architecture with no image, or of
    one no release knows, is refused as not allowed with nothing sent. It
    catches an image used for the wrong architecture, and a missing image that
    launches anyway."""
    var r = rig(live(3))
    assert_true(r.provider.acquire(_with_offer("a1", "c9g.large/on-demand", "arm64")).is_accepted())
    assert_true(r.provider.acquire(ask("a2")).is_accepted())
    var sent = r.account.fake.run_requests()
    assert_equal(len(sent), 2)
    assert_equal(sent[0].image.as_str(), ARM_IMAGE)
    assert_equal(sent[1].image.as_str(), X86_IMAGE)

    var narrow = rig(live_x86_only(2))
    var arm = _with_offer("a1", "c9g.large/on-demand", "arm64")
    assert_equal(narrow.provider.acquire(arm), _refused(RefusalCode.Shape, Reason.NotAllowed()))
    assert_equal(len(narrow.account.fake.actions()), 0)
    var other = _with_offer("a3", "m9.large/on-demand", "riscv64")
    assert_equal(narrow.provider.acquire(other), _refused(RefusalCode.Shape, Reason.NotAllowed()))
    assert_equal(len(narrow.account.fake.actions()), 0)


def test_a_provider_that_is_not_enabled_refuses_and_sends_nothing() raises:
    """A provider that is live but not enabled refuses every acquire as denied
    for being disabled, and sends the account nothing."""
    var r = rig(config(1).live())
    assert_equal(r.provider.acquire(ask("a1")), _refused(RefusalCode.Denied, Reason.Disabled()))
    assert_equal(len(r.account.fake.actions()), 0)


def test_a_dry_run_refuses_the_launch_again_and_again_and_sends_nothing() raises:
    """An enabled provider in dry-run mode builds the launch and refuses it as
    denied with the dry-run reason every time it is asked, sends nothing, and
    holds no unresolved acquire and no machine. It catches a dry run that sends
    a launch, or one that answers differently the second time."""
    var r = rig(config(1).enable())
    var dry = _refused(RefusalCode.Denied, Reason.DryRun())
    for _ in range(3):
        assert_equal(r.provider.acquire(ask("a1")), dry)
    assert_equal(len(r.account.fake.actions()), 0)
    assert_equal(r.account.fake.launched(), 0)
    assert_equal(len(r.provider.unresolved()), 0)
    assert_equal(r.provider.capacity().supplied, UInt32(0))


def test_an_offer_the_provider_does_not_launch_is_refused_as_shape() raises:
    """An offer with no zone, one that is a Capacity Block with no terms, one
    that states no purchase, and one of an instance type the allow list leaves
    out are refused as shape errors (not allowed) with nothing sent; an allowed
    type is launched, and a spot offer is launched as spot, in its zone, of its
    type. It catches a launch of an offer the provider cannot buy."""
    var r = rig(live(5))
    var no_zone = ask("a1")
    no_zone.offer.zone = Optional[String]()
    var block = ask("a2")
    block.offer.purchase = Optional[Purchase](Purchase.CapacityBlock())
    var unstated = ask("a3")
    unstated.offer.purchase = Optional[Purchase]()
    var not_allowed = _refused(RefusalCode.Shape, Reason.NotAllowed())
    assert_equal(r.provider.acquire(no_zone), not_allowed)
    assert_equal(r.provider.acquire(block), not_allowed)
    assert_equal(r.provider.acquire(unstated), not_allowed)
    assert_equal(len(r.account.fake.actions()), 0)

    var only = List[InstanceType]()
    only.append(InstanceType("c9g.large"))
    var limited = rig(live(5).with_allowed(only))
    assert_equal(limited.provider.acquire(ask("a4")), not_allowed)
    assert_equal(len(limited.account.fake.actions()), 0)
    assert_true(limited.provider.acquire(_with_offer("a5", "c9g.large/on-demand", "arm64")).is_accepted())
    assert_true(limited.account.fake.run_requests()[0].purchase == LaunchPurchase.OnDemand())

    var spot = _with_offer("a6", "m9.large/spot", "x86_64")
    spot.offer.purchase = Optional[Purchase](Purchase.Spot())
    assert_true(r.provider.acquire(spot).is_accepted())
    var sent = r.account.fake.run_requests()
    assert_true(sent[0].purchase == LaunchPurchase.Spot())
    assert_equal(sent[0].instance_type.name, "m9.large")
    assert_equal(sent[0].zone.name, ZONE)


def test_a_host_name_of_another_scheduler_is_refused() raises:
    """A host name that does not carry this scheduler's prefix is refused as a
    shape error (name) with nothing sent, because the instance could not be
    recognised as ours afterwards."""
    var r = rig(live(1))
    var request = ask("a1")
    request.name = HostName.derive(SchedulerId.new("sched-two"), request.acquire)
    assert_equal(r.provider.acquire(request), _refused(RefusalCode.Shape, Reason.Name()))
    assert_equal(len(r.account.fake.actions()), 0)


def test_labels_become_tags_or_the_acquire_is_refused() raises:
    """A label that cannot be a tag is refused as a shape error carrying the
    words of the reason, with nothing sent; labels that can are tags of the
    instance, after the three marks, in the order given."""
    var r = rig(live(2))
    var bad = ask("a1")
    bad.labels.append((String("Team"), String("infra")))
    assert_equal(
        r.provider.acquire(bad),
        _refused(RefusalCode.Shape, Reason.Label(String(LabelError.Key("Team")))),
    )
    assert_equal(len(r.account.fake.actions()), 0)
    var good = ask("a2")
    good.labels.append((String("team"), String("infra")))
    good.labels.append((String("tier"), String("gpu")))
    assert_true(r.provider.acquire(good).is_accepted())
    var expected = marks(SCHEDULER, "a2")
    expected.append(tag(String(LABEL_PREFIX) + "team", "infra"))
    expected.append(tag(String(LABEL_PREFIX) + "tier", "gpu"))
    assert_true(_same_tags(r.account.fake.instances()[0].tags, expected))


def test_a_label_refusal_says_what_the_rule_is() raises:
    """The words of a refused label name the key or the count and say what the
    rule is, whole: the key of a label that is not lower case, a key given
    twice, a value that is too long and too many tags."""
    var r = rig(live(2))
    var upper = ask("a1")
    upper.labels.append((String("A"), String("x")))
    var twice = ask("a2")
    twice.labels.append((String("a"), String("1")))
    twice.labels.append((String("a"), String("2")))
    var long = ask("a3")
    long.labels.append((String("a"), _repeat("x", 257)))
    # Three marks and 48 labels are 51 tags.
    var many = ask("a4")
    for i in range(48):
        many.labels.append((String("k") + String(i), String("v")))
    var texts: List[String] = [
        'label key "A" must be lower case letters, digits and \'-\', starting with a letter, and at most 128 characters as a tag',
        'label key "a" is given twice',
        'the value of label "a" must be at most 256 printable ASCII characters',
        "51 tags are more than the 50 allowed",
    ]
    var asked = List[Acquired]()
    asked.append(r.provider.acquire(upper))
    asked.append(r.provider.acquire(twice))
    asked.append(r.provider.acquire(long))
    asked.append(r.provider.acquire(many))
    for i in range(len(texts)):
        assert_equal(asked[i], _refused(RefusalCode.Shape, Reason.Label(texts[i])))
    assert_equal(len(r.account.fake.actions()), 0)


def test_the_launched_instance_carries_the_scheduler_tags() raises:
    """The launched instance carries the scheduler, the acquire and the host
    name as tags, is of the offer's type in the offer's zone from the
    configured image, and the answer names it as booting with the offer, the
    zone and the name. It catches an instance that cannot be recognised as ours
    and an answer that misdescribes it."""
    var r = rig(live(1))
    var request = ask("a1")
    var held = _accepted(r.provider.acquire(request))
    var launched = r.account.fake.instances()[0].copy()
    assert_true(_same_tags(launched.tags, marks(SCHEDULER, "a1")))
    assert_equal(launched.tag(NAME_TAG).value(), name_of(SCHEDULER, "a1"))
    assert_equal(launched.tag(SCHEDULER_TAG).value(), SCHEDULER)
    assert_equal(launched.tag(ACQUIRE_TAG).value(), "a1")
    assert_equal(launched.instance_type.name, "m9.large")
    assert_equal(launched.zone.name, ZONE)
    assert_equal(launched.image.as_str(), X86_IMAGE)
    assert_true(held.id == launched.id.host_ref())
    assert_equal(held.acquire, "a1")
    assert_equal(held.name.value(), request.name.as_str())
    assert_equal(held.offer, "m9.large/on-demand")
    assert_equal(held.zone.value(), ZONE)
    assert_true(held.status == HostStatus.Booting())
    assert_false(Bool(held.ends_unix_seconds))


def test_the_boot_payload_is_delivered_as_rendered() raises:
    """The user data of the launch is the payload byte for byte, a join-token
    line and a multi-byte character included, and no text form of the user data,
    of the request or of the answer carries any of it. It catches a payload that
    is trimmed, re-encoded or printed."""
    var rendered = String('#!/bin/sh\nJS_JOIN_TOKEN=tskey-auth-MARKER-9f3a\necho "é"\n')
    var r = rig(live(1))
    var request = _with_payload("a1", rendered)
    var shown = String(request)
    var answer = r.provider.acquire(request)
    assert_true(answer.is_accepted(), String(answer))
    var sent = r.account.fake.run_requests()
    assert_equal(len(sent), 1)
    var want = List[UInt8]()
    for b in rendered.as_bytes():
        want.append(b)
    assert_true(sent[0].user_data.expose() == want)
    var texts: List[String] = [shown, String(answer), String(sent[0].user_data), String(sent[0])]
    for text in texts:
        for secret in ["MARKER", "JS_JOIN_TOKEN", "#!/bin/sh"]:
            assert_equal(text.find(secret).or_else(-1), -1, text)
    assert_equal(String(sent[0].user_data), "UserData(" + String(len(rendered.as_bytes())) + " bytes)")


def test_an_oversized_payload_is_refused_and_one_at_the_limit_is_launched() raises:
    """A payload over the 16 KB the cloud takes as user data is refused as a
    shape error naming its size and the limit, with nothing sent; one of
    exactly the limit is launched whole."""
    var r = rig(live(2))
    assert_equal(r.provider.payload_limit(), PAYLOAD_LIMIT)
    assert_equal(PAYLOAD_LIMIT, 16_384)
    var over = _with_payload("a1", _repeat("x", PAYLOAD_LIMIT + 1))
    assert_equal(
        r.provider.acquire(over),
        _refused(RefusalCode.Shape, Reason.PayloadTooLarge(PAYLOAD_LIMIT + 1, PAYLOAD_LIMIT)),
    )
    assert_equal(len(r.account.fake.actions()), 0)
    var exact = _with_payload("a2", _repeat("x", PAYLOAD_LIMIT))
    assert_true(r.provider.acquire(exact).is_accepted())
    assert_equal(r.account.fake.run_requests()[0].user_data.len(), PAYLOAD_LIMIT)


def main() raises:
    test_the_image_is_selected_by_offer_architecture()
    test_a_provider_that_is_not_enabled_refuses_and_sends_nothing()
    test_a_dry_run_refuses_the_launch_again_and_again_and_sends_nothing()
    test_an_offer_the_provider_does_not_launch_is_refused_as_shape()
    test_a_host_name_of_another_scheduler_is_refused()
    test_labels_become_tags_or_the_acquire_is_refused()
    test_a_label_refusal_says_what_the_rule_is()
    test_the_launched_instance_carries_the_scheduler_tags()
    test_the_boot_payload_is_delivered_as_rendered()
    test_an_oversized_payload_is_refused_and_one_at_the_limit_is_launched()
    print("test_acquire: PASS")
