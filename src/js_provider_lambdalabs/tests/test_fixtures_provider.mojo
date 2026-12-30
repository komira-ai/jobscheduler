# =============================================================================
# test_fixtures_provider.mojo: the catalogs of fixture answers: every fixture
# of the crate that stands for a catalog, an error, a listing or a launch
# answer, served by the loopback server to the provider on the real client, so
# the bytes go through the package's own parsers.
#
# The port of the provider-level tests of crates/js-provider-lambdalabs/tests/
# fixtures_parse/ (instance_types.rs: the_catalog_converts_vcpus_gib_and_cents_
# into_the_offers_units, the_catalog_offers_a_type_in_each_region_that_has_
# capacity_and_none_otherwise, a_catalog_that_cannot_be_read_is_an_error_not_an_
# empty_catalog; errors.rs: each_error_fixture_becomes_the_launch_answer_the_
# provider_gives_for_it, a_429_with_a_retry_after_is_still_an_unknown_launch,
# a_launch_answer_fixture_is_accepted_with_the_instance_it_lists; instances.rs:
# the_provider_lists_only_the_instances_that_carry_this_schedulers_marks,
# a_sweep_sorts_the_marked_instances_into_orphans_ending_and_suspects,
# the_names_in_the_ownership_fixture_are_the_ones_the_scheduler_derives,
# a_read_by_id_is_present_or_absent_as_the_documented_404_says). The reads of
# the client alone are in the J33 files. A provider is a handle, so the leg of
# `CannedServer.serve` holds a copy and makes its call on the client thread.
# The catalog of the provider makes its API call when it is awaited
# (`block_on`), so the catalog is awaited in the leg too.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken
from clock import ManualClock
from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootPayload,
    Held,
    HostName,
    HostRef,
    HostStatus,
    Observed,
    Offer,
    PriceUnit,
    ProviderError,
    Purchase,
    Reason,
    Refusal,
    RefusalCode,
    SchedulerId,
    block_on,
)
from js_types import Accelerator, ExecMode, FormFactor, Model, accelerator_of

from js_provider_lambdalabs import ApiKey, CannedServer, HttpApi, Reply
from js_provider_lambdalabs.config import ElasticConfig
from js_provider_lambdalabs.loopback import ServerLeg
from js_provider_lambdalabs.options import OptionTable
from js_provider_lambdalabs.provider import LambdaProvider

comptime _DIR: String = "src/js_provider_lambdalabs/tests/fixtures/"
comptime _TYPES = "GET /api/v1/instance-types"
comptime _LIST = "GET /api/v1/instances"
comptime _LAUNCH = "POST /api/v1/instance-operations/launch"
comptime _RULESETS = "GET /api/v1/firewall-rulesets"
comptime _FIRST = "a1b2c3d4e5f60718293a4b5c6d7e8f90"
comptime _LAUNCHED = "c0ffee00c0ffee00c0ffee00c0ffee01"
comptime _PATIENT_MS: Int = 30000
comptime _GIB: UInt64 = 1 << 30

comptime _ACQUIRE = 0
comptime _CATALOG = 1
comptime _LISTING = 2
comptime _SWEEP = 3
comptime _OBSERVE = 4

comptime _Provider = LambdaProvider[HttpApi, ManualClock]


def _fixture(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


def _key_file(name: String) raises -> String:
    var dir = test_tmpdir() + "/" + name
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/key"
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(String("key-one\n").as_bytes())
    fchmod(file.raw(), 0o600)
    file.close()
    return path^


def _rows(types: List[String]) -> String:
    var out = String("")
    for name in types:
        out += '[[option]]\ninstance_type = "' + name + '"\n'
    return out^


def _provider(server: CannedServer, scratch: String, types: List[String], max_machines: Int) raises -> _Provider:
    """A provider for `sched-one` on the real client against `server`, live,
    with room for `max_machines`, holding the allow list `types`."""
    var api = HttpApi.connect(
        server.url("http"), ApiKey.from_file(_key_file(scratch)), Optional[String](), _PATIENT_MS
    )
    var config = ElasticConfig.new(SchedulerId.new("sched-one"), "fixture-key", max_machines).enable().live()
    return _Provider.new(api^, ManualClock(), OptionTable.parse(_rows(types)), config^)


def _ask() raises -> AcquireRequest:
    var acquire = AcquireId.new("acq-1")
    return AcquireRequest(
        acquire=acquire.copy(),
        pool="pool-a",
        name=HostName.derive(SchedulerId.new("sched-one"), acquire),
        offer=Offer(
            id="gpu_1x_h100_sxm5",
            zone=Optional[String]("region-a"),
            cpu_millis=8000,
            memory_bytes=UInt64(64) << 30,
            disk_bytes=UInt64(100) << 30,
            accelerator=Optional[Accelerator](accelerator_of(Model.parse("nvidia-h100-80gb-hbm3"), 1, Optional[UInt64]())),
            os="linux",
            arch="x86_64",
            isa_level=None,
            exec=ExecMode.Container,
            price_cents_per_hour=Optional[UInt64](75),
            price_unit=PriceUnit.UsCents,
            available=True,
            purchase=None,
            quota=None,
            block=None,
        ),
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload(""),
    )


struct _Leg(ServerLeg):
    """One call of the provider, made on the client thread of a duet, with what
    it answered."""

    var provider: _Provider
    var op: Int
    var target: HostRef
    var acquire: Optional[AcquireId]
    var acquired: Optional[Acquired]
    var catalog: List[Offer]
    var held: List[Held]
    var orphans: List[Held]
    var ending: List[Held]
    var suspects: List[Held]
    var observed: Optional[Observed]
    var error: Optional[ProviderError]

    def __init__(out self, var provider: _Provider, op: Int):
        self.provider = provider^
        self.op = op
        self.target = HostRef("")
        self.acquire = None
        self.acquired = None
        self.catalog = List[Offer]()
        self.held = List[Held]()
        self.orphans = List[Held]()
        self.ending = List[Held]()
        self.suspects = List[Held]()
        self.observed = None
        self.error = None

    def run(mut self) raises:
        try:
            if self.op == _ACQUIRE:
                self.acquired = Optional[Acquired](self.provider.acquire(_ask()))
            elif self.op == _CATALOG:
                self.catalog = block_on(self.provider.catalog(), CancellationToken.never())
            elif self.op == _LISTING:
                self.held = self.provider.list()
            elif self.op == _SWEEP:
                var booked = List[AcquireId]()
                booked.append(self.acquire.value().copy())
                var found = self.provider.sweep(booked)
                self.orphans = found.orphans.copy()
                self.ending = found.ending.copy()
                self.suspects = found.suspects.copy()
            else:
                self.observed = Optional[Observed](self.provider.observe(self.target.copy()))
        except e:
            self.error = Optional[ProviderError](ProviderError(String(e)))


def _catalog(mut server: CannedServer, provider: _Provider) raises -> _Leg:
    var leg = _Leg(provider.copy(), _CATALOG)
    server.serve(leg)
    return leg^


def _launched_into(var launch: Reply, scratch: String) raises -> Tuple[Acquired, Int]:
    """Launches once through a provider on the real client, where the account
    holds its no-inbound ruleset and no instance, and the launch is answered
    `launch`; the answer and the number of POSTs the server saw."""
    var server = CannedServer.plain()
    server.on(_RULESETS, Reply.json(200, _fixture("firewall_rulesets.json")))
    server.on(_LIST, Reply.json(200, _fixture("instances_empty.json")))
    server.on(_LAUNCH, launch^)
    var provider = _provider(server, scratch, ["gpu_1x_h100_sxm5"], 2)
    var leg = _Leg(provider^, _ACQUIRE)
    server.serve(leg)
    var posts = 0
    for seen in server.seen():
        if seen.method == "POST":
            posts += 1
    return (leg.acquired.take(), posts)


def _refused(code: RefusalCode, api_code: String) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=Reason.Api(api_code)))


def _name(acquire: String) raises -> String:
    return HostName.derive(SchedulerId.new("sched-one"), AcquireId.new(acquire)).as_str()


def _held(id_text: String, acquire: String, name: String, status: HostStatus) -> Held:
    return Held(
        id=HostRef(id_text),
        acquire=acquire,
        name=Optional[String](name),
        offer="gpu_1x_h100_sxm5",
        zone=Optional[String]("region-a"),
        status=status.copy(),
        ends_unix_seconds=Optional[UInt64](),
    )


def _same(found: List[Held], want: List[Held]) -> Bool:
    if len(found) != len(want):
        return False
    for i in range(len(want)):
        if found[i] != want[i]:
            return False
    return True


def test_the_catalog_converts_vcpus_gib_and_cents_into_the_offers_units() raises:
    """The documented listing through the provider's catalog: an offer per
    region with capacity now, regions in name order; a type with no region and
    a type the catalog table lacks have none; vCPUs become thousandths of a
    core, GiB become bytes, the price stays in cents; the accelerator carries
    its count, its memory and its form factor; every offer is Linux, x86_64,
    in a container, on demand and available."""
    var server = CannedServer.plain()
    server.on(_TYPES, Reply.json(200, _fixture("instance_types_documented.json")))
    var types: List[String] = ["gpu_1x_a10", "gpu_1x_gh200", "gpu_1x_h100_pcie", "gpu_8x_a100_80gb_sxm4"]
    var leg = _catalog(server, _provider(server, "fp_doc", types, 2))
    assert_false(Bool(leg.error))
    var offers = leg.catalog.copy()
    assert_equal(len(offers), 3)
    assert_equal(offers[0].id, "gpu_1x_a10")
    assert_equal(offers[0].zone.value(), "us-east-1")
    assert_equal(offers[1].id, "gpu_1x_a10")
    assert_equal(offers[1].zone.value(), "us-west-1")
    assert_equal(offers[2].id, "gpu_8x_a100_80gb_sxm4")
    assert_equal(offers[2].zone.value(), "us-west-1")
    for i in range(2):
        assert_equal(offers[i].cpu_millis, 30_000)
        assert_equal(offers[i].memory_bytes, 200 * _GIB)
        assert_equal(offers[i].disk_bytes, 1400 * _GIB)
        assert_equal(offers[i].price_cents_per_hour.value(), 86)
        var accelerator = offers[i].accelerator.value().copy()
        assert_equal(accelerator.count, 1)
        assert_equal(accelerator.memory_per_device.value(), 24 * _GIB)
        assert_true(accelerator.form_factor.value() == FormFactor.Pcie)
    assert_equal(offers[2].cpu_millis, 240_000)
    assert_equal(offers[2].memory_bytes, 1800 * _GIB)
    assert_equal(offers[2].disk_bytes, 20_000 * _GIB)
    assert_equal(offers[2].price_cents_per_hour.value(), 1432)
    var board = offers[2].accelerator.value().copy()
    assert_equal(board.count, 8)
    assert_equal(board.memory_per_device.value(), 80 * _GIB)
    assert_true(board.form_factor.value() == FormFactor.Sxm)
    for offer in offers:
        assert_true(offer.price_unit == PriceUnit.UsCents)
        assert_equal(offer.os, "linux")
        assert_equal(offer.arch, "x86_64")
        assert_true(offer.exec == ExecMode.Container)
        assert_true(offer.purchase.value() == Purchase.OnDemand())
        assert_true(offer.available)
        assert_false(Bool(offer.isa_level))
        assert_false(Bool(offer.quota))
        assert_false(Bool(offer.block))


def test_the_catalog_offers_a_type_in_each_region_that_has_capacity_and_none_otherwise() raises:
    """With the sample listing, the 1-GPU type is offered in both regions that
    have capacity, a type with no region with capacity and a type with no row
    in the catalog table are not offered, and each offer carries the type's
    CPU, memory, disk and price."""
    var server = CannedServer.plain()
    server.on(_TYPES, Reply.json(200, _fixture("instance_types.json")))
    var types: List[String] = ["gpu_1x_h100_sxm5", "gpu_8x_h100_sxm5", "gpu_1x_arm_sample"]
    var leg = _catalog(server, _provider(server, "fp_sample", types, 2))
    assert_false(Bool(leg.error))
    assert_equal(len(leg.catalog), 2)
    assert_equal(leg.catalog[0].id, "gpu_1x_h100_sxm5")
    assert_equal(leg.catalog[0].zone.value(), "region-a")
    assert_equal(leg.catalog[1].id, "gpu_1x_h100_sxm5")
    assert_equal(leg.catalog[1].zone.value(), "region-b")
    for offer in leg.catalog:
        assert_equal(offer.cpu_millis, 30_000)
        assert_equal(offer.memory_bytes, 200 * _GIB)
        assert_equal(offer.disk_bytes, 500 * _GIB)
        assert_equal(offer.price_cents_per_hour.value(), 75)
        assert_true(offer.price_unit == PriceUnit.UsCents)


def _unreadable(status: Int, file: String, message: String, scratch: String) raises:
    var server = CannedServer.plain()
    server.on(_TYPES, Reply.json(status, _fixture(file)))
    var leg = _catalog(server, _provider(server, scratch, ["gpu_1x_a10"], 2))
    assert_true(Bool(leg.error), file)
    assert_equal(String(leg.error.value()), message, file)
    assert_equal(len(leg.catalog), 0)


def test_a_catalog_that_cannot_be_read_is_an_error_not_an_empty_catalog() raises:
    """A 401, a 500 and a 429 on the types call each make the catalog an error
    with the API's own words (the status and code, or the rate limit), never an
    empty list."""
    _unreadable(401, "error_invalid_api_key.json", "the API answered 401 global/invalid-api-key", "fp_e1")
    _unreadable(500, "error_internal.json", "the API answered 500 global/internal-error", "fp_e2")
    _unreadable(429, "error_rate_limited.json", "the API is rate limiting this client", "fp_e3")


def _error_case(file: String, status: Int, want: Acquired, scratch: String) raises:
    var launched = _launched_into(Reply.json(status, _fixture(file)), scratch)
    assert_equal(launched[0], want, String(status) + " " + file)
    assert_equal(launched[1], 1, String(status) + " " + file + ": one launch, never a second try")


def test_each_error_fixture_becomes_the_launch_answer_the_provider_gives_for_it() raises:
    """Each of the 13 error fixtures, at its documented status, through an
    acquire: the definite ones become their constant with the code's spelling
    (denied, shape, capacity, quota); those that leave it unknown (a generic
    404, a 429, a 500, a 502, and a familiar code behind a server error) are
    `Unknown`; one launch request is sent each time."""
    _error_case("error_invalid_api_key.json", 401, _refused(RefusalCode.Denied, "global/invalid-api-key"), "fp_a01")
    _error_case("error_account_inactive.json", 403, _refused(RefusalCode.Denied, "global/account-inactive"), "fp_a02")
    _error_case("error_forbidden.json", 403, _refused(RefusalCode.Denied, "global/forbidden"), "fp_a03")
    _error_case("error_invalid_address.json", 400, _refused(RefusalCode.Denied, "global/invalid-address"), "fp_a04")
    _error_case("error_invalid_parameters.json", 400, _refused(RefusalCode.Shape, "global/invalid-parameters"), "fp_a05")
    _error_case(
        "error_object_does_not_exist.json", 404, _refused(RefusalCode.Shape, "global/object-does-not-exist"), "fp_a06"
    )
    _error_case(
        "error_file_system_in_wrong_region.json",
        400,
        _refused(RefusalCode.Shape, "instance-operations/launch/file-system-in-wrong-region"),
        "fp_a07",
    )
    _error_case(
        "error_insufficient_capacity.json",
        400,
        _refused(RefusalCode.Capacity, "instance-operations/launch/insufficient-capacity"),
        "fp_a08",
    )
    _error_case("error_quota_exceeded.json", 400, _refused(RefusalCode.Quota, "global/quota-exceeded"), "fp_a09")
    _error_case("error_not_found.json", 404, Acquired.Unknown(), "fp_a10")
    _error_case("error_rate_limited.json", 429, Acquired.Unknown(), "fp_a11")
    _error_case("error_internal.json", 500, Acquired.Unknown(), "fp_a12")
    _error_case("error_provider_unavailable.json", 502, Acquired.Unknown(), "fp_a13")
    _error_case("error_insufficient_capacity.json", 503, Acquired.Unknown(), "fp_a14")
    _error_case("error_quota_exceeded.json", 500, Acquired.Unknown(), "fp_a15")


def test_a_429_with_a_retry_after_is_still_an_unknown_launch() raises:
    """A 429 that carries a Retry-After header is still `Unknown` (the launch
    may have landed) with one launch request."""
    var reply = Reply.json(429, _fixture("error_rate_limited.json")).with_header("Retry-After", "30")
    var launched = _launched_into(reply^, "fp_retry")
    assert_equal(launched[0], Acquired.Unknown())
    assert_equal(launched[1], 1)


def test_a_launch_answer_fixture_is_accepted_with_the_instance_it_lists() raises:
    """The documented launch answer is `Accepted` with the instance id it lists
    and one launch request."""
    var launched = _launched_into(Reply.json(200, _fixture("launch.json")), "fp_launch")
    assert_true(launched[0].is_accepted(), String(launched[0]))
    assert_equal(launched[0].held.value().id.as_str(), _LAUNCHED)
    assert_equal(launched[1], 1)


def test_the_names_in_the_ownership_fixture_are_the_ones_the_scheduler_derives() raises:
    """The four names of `instances_by_owner.json` that belong to `sched-one`
    are the names the scheduler derives for `acq-1` to `acq-4`, and the other
    scheduler's row has the name that scheduler derives for `acq-1` (the same
    suffix under its own prefix), seen through the provider's list: the four
    are ours, the others are not."""
    var server = CannedServer.plain()
    server.on(_LIST, Reply.json(200, _fixture("instances_by_owner.json")))
    var leg = _Leg(_provider(server, "fp_names", ["gpu_1x_h100_sxm5"], 4), _LISTING)
    server.serve(leg)
    assert_false(Bool(leg.error))
    var acquires: List[String] = ["acq-1", "acq-2", "acq-3", "acq-4"]
    assert_equal(len(leg.held), 4)
    for i in range(4):
        assert_equal(leg.held[i].name.value(), _name(acquires[i]), acquires[i])
    var other = HostName.derive(SchedulerId.new("sched-two"), AcquireId.new("acq-1")).as_str()
    assert_true(other != _name("acq-1"))
    assert_equal(String(other[byte = 16:]), String(_name("acq-1")[byte = 16:]))


def test_the_provider_lists_only_the_instances_that_carry_this_schedulers_marks() raises:
    """Of the ownership fixture the provider's list holds the four instances
    carrying all of this scheduler's marks (the terminated one included), with
    their acquire, name and status; the instance renamed by a person, the other
    scheduler's and the unmarked ones are left out."""
    var server = CannedServer.plain()
    server.on(_LIST, Reply.json(200, _fixture("instances_by_owner.json")))
    var leg = _Leg(_provider(server, "fp_owner", ["gpu_1x_h100_sxm5"], 4), _LISTING)
    server.serve(leg)
    assert_false(Bool(leg.error))
    var want = List[Held]()
    want.append(_held("0a1b2c3d4e5f60718293a4b5c6d7e801", "acq-1", _name("acq-1"), HostStatus.Active()))
    want.append(_held("0a1b2c3d4e5f60718293a4b5c6d7e802", "acq-2", _name("acq-2"), HostStatus.Booting()))
    want.append(_held("0a1b2c3d4e5f60718293a4b5c6d7e803", "acq-3", _name("acq-3"), HostStatus.Terminated()))
    want.append(_held("0a1b2c3d4e5f60718293a4b5c6d7e804", "acq-4", _name("acq-4"), HostStatus.Preempted()))
    assert_true(_same(leg.held, want))


def test_a_sweep_sorts_the_marked_instances_into_orphans_ending_and_suspects() raises:
    """With `acq-1` booked, the sweep of the ownership fixture names the
    booting `acq-2` an orphan, the preempted `acq-4` ending and the renamed
    instance a suspect; booked and terminated ones are in no list."""
    var server = CannedServer.plain()
    server.on(_LIST, Reply.json(200, _fixture("instances_by_owner.json")))
    var leg = _Leg(_provider(server, "fp_sweep", ["gpu_1x_h100_sxm5"], 4), _SWEEP)
    leg.acquire = Optional[AcquireId](AcquireId.new("acq-1"))
    server.serve(leg)
    assert_false(Bool(leg.error))
    var orphans = List[Held]()
    orphans.append(_held("0a1b2c3d4e5f60718293a4b5c6d7e802", "acq-2", _name("acq-2"), HostStatus.Booting()))
    var ending = List[Held]()
    ending.append(_held("0a1b2c3d4e5f60718293a4b5c6d7e804", "acq-4", _name("acq-4"), HostStatus.Preempted()))
    var suspects = List[Held]()
    suspects.append(_held("0a1b2c3d4e5f60718293a4b5c6d7e805", "acq-9", "renamed by a person", HostStatus.Active()))
    assert_true(_same(leg.orphans, orphans))
    assert_true(_same(leg.ending, ending))
    assert_true(_same(leg.suspects, suspects))


def _observe(mut server: CannedServer, provider: _Provider) raises -> Observed:
    var leg = _Leg(provider.copy(), _OBSERVE)
    leg.target = HostRef(_FIRST)
    server.serve(leg)
    assert_false(Bool(leg.error))
    return leg.observed.take()


def test_a_read_by_id_is_present_or_absent_as_the_documented_404_says() raises:
    """Reading one instance: the documented 404 counts as absent after a list
    has worked, the generic 404 never does (unknown), and the instance fixture
    is present and active."""
    var server = CannedServer.plain()
    server.on(_LIST, Reply.json(200, _fixture("instances_empty.json")))
    var one = "GET /api/v1/instances/" + _FIRST
    server.on(one, Reply.json(404, _fixture("error_object_does_not_exist.json")))
    server.on(one, Reply.json(404, _fixture("error_not_found.json")))
    server.on(one, Reply.json(200, _fixture("instance.json")))
    var provider = _provider(server, "fp_observe", ["gpu_1x_h100_sxm5"], 2)
    assert_equal(_observe(server, provider), Observed.Absent())
    assert_equal(_observe(server, provider), Observed.Unknown())
    assert_equal(_observe(server, provider), Observed.Present(HostStatus.Active()))


def main() raises:
    test_the_catalog_converts_vcpus_gib_and_cents_into_the_offers_units()
    test_the_catalog_offers_a_type_in_each_region_that_has_capacity_and_none_otherwise()
    test_a_catalog_that_cannot_be_read_is_an_error_not_an_empty_catalog()
    test_each_error_fixture_becomes_the_launch_answer_the_provider_gives_for_it()
    test_a_429_with_a_retry_after_is_still_an_unknown_launch()
    test_a_launch_answer_fixture_is_accepted_with_the_instance_it_lists()
    test_the_names_in_the_ownership_fixture_are_the_ones_the_scheduler_derives()
    test_the_provider_lists_only_the_instances_that_carry_this_schedulers_marks()
    test_a_sweep_sorts_the_marked_instances_into_orphans_ending_and_suspects()
    test_a_read_by_id_is_present_or_absent_as_the_documented_404_says()
    print("test_fixtures_provider: PASS")
