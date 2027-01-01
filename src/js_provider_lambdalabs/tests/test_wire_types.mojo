# =============================================================================
# test_wire_types.mojo: the instance-type listing, read from the fixture files
# by the real client: every field, the order, and its failures.
#
# The port of crates/js-provider-lambdalabs/tests/fixtures_parse/instance_types.rs
# (instance_types_come_back_with_every_field_and_ordered_by_name, the_documented_
# instance_types_come_back_with_every_field, a_catalog_that_cannot_be_read_is_an_
# error_not_an_empty_catalog: the catalog is the `Reader.prices` read here, the
# catalog table of the provider is not in this slice), of
# instance_types_come_back_ordered_with_gpu_facts_and_regions and
# a_type_with_no_capacity_or_an_odd_architecture_is_still_listed of
# tests/http/reads.rs, and of a_type_with_a_negative_price_is_malformed of
# tests/http/errors.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_elastic import SchedulerId

from js_provider_lambdalabs import (
    ApiError,
    ApiKey,
    Architecture,
    Call,
    CannedServer,
    FakeLambda,
    HttpApi,
    InstanceTypeOffer,
    Reader,
    Region,
    Reply,
)
from js_provider_lambdalabs.wire import offers as read_offers

comptime _DIR: String = "src/js_provider_lambdalabs/tests/fixtures/"
comptime _TYPES = "GET /api/v1/instance-types"
comptime _PATIENT_MS: Int = 30000


def _fixture(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


def _connect(server: CannedServer, name: String) raises -> HttpApi:
    var dir = test_tmpdir() + "/" + name
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/key"
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(String("key-one\n").as_bytes())
    fchmod(file.raw(), 0o600)
    file.close()
    return HttpApi.connect(server.url("http"), ApiKey.from_file(path), Optional[String](), _PATIENT_MS)


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _region(name: String, description: String) -> Region:
    return Region(name, description)


def _offer(
    name: String,
    description: String,
    gpu_description: String,
    price: Int,
    vcpus: Int,
    memory_gib: Int,
    storage_gib: Int,
    gpus: Int,
    architecture: Architecture,
    var regions: List[Region],
) -> InstanceTypeOffer:
    return InstanceTypeOffer(
        name=name,
        description=description,
        gpu_description=gpu_description,
        price_cents_per_hour=UInt64(price),
        vcpus=vcpus,
        memory_gib=memory_gib,
        storage_gib=storage_gib,
        gpus=gpus,
        architecture=architecture.copy(),
        regions=regions^,
    )


def _regions(a: Region) -> List[Region]:
    var out = List[Region]()
    out.append(a.copy())
    return out^


def _two(a: Region, b: Region) -> List[Region]:
    var out = List[Region]()
    out.append(a.copy())
    out.append(b.copy())
    return out^


def test_instance_types_come_back_with_every_field_and_ordered_by_name() raises:
    """The four types of `instance_types.json` come back ordered by name, each
    with every field: the one with capacity in two regions keeps the order of
    its regions, the one with none has no region, an arm64 type, and the
    sparse row with no description, no regions key and a control character in
    its architecture reads as `riscv`; an unknown member is ignored."""
    var server = CannedServer.plain()
    server.on(_TYPES, Reply.json(200, _fixture("instance_types.json")))
    var asked = server.ask(_connect(server, "wt_types"), Call.InstanceTypes)
    assert_false(Bool(asked.error))
    var found = asked.offers.copy()
    assert_equal(len(found), 4)
    var h100 = _offer(
        "gpu_1x_h100_sxm5",
        "1x H100 (80 GB SXM5)",
        "H100 (80 GB SXM5)",
        75,
        30,
        200,
        500,
        1,
        Architecture.X86_64(),
        _two(_region("region-b", "Place B"), _region("region-a", "Place A")),
    )
    assert_true(
        found[0]
        == _offer(
            "gpu_1x_arm_sample",
            "1x Arm Sample GPU",
            "Arm Sample GPU",
            149,
            64,
            400,
            4000,
            1,
            Architecture.Arm64(),
            _regions(_region("region-a", "Place A")),
        )
    )
    assert_true(found[1] == h100)
    assert_true(
        found[2]
        == _offer(
            "gpu_8x_h100_sxm5",
            "8x H100 (80 GB SXM5)",
            "H100 (80 GB SXM5)",
            1200,
            128,
            1800,
            6000,
            8,
            Architecture.X86_64(),
            List[Region](),
        )
    )
    assert_true(
        found[3]
        == _offer("gpu_odd_arch", "", "", 10, 4, 16, 100, 1, Architecture.Other("riscv"), List[Region]())
    )
    assert_true(found[0].has_capacity() and found[1].has_capacity())
    assert_false(found[2].has_capacity() or found[3].has_capacity())
    assert_true(found[1].available_in("region-a"))
    assert_false(found[1].available_in("region-c"))
    var seen = server.seen()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].target, "/api/v1/instance-types")
    assert_equal(seen[0].header("authorization").value(), "Bearer key-one")
    assert_equal(seen[0].header("accept").value(), "application/json")


def test_the_documented_instance_types_come_back_with_every_field() raises:
    """The catalog as Lambda documents it, with real instance-type names and
    one type that has no region with capacity, reads field by field."""
    var server = CannedServer.plain()
    server.on(_TYPES, Reply.json(200, _fixture("instance_types_documented.json")))
    var asked = server.ask(_connect(server, "wt_documented"), Call.InstanceTypes)
    var california = _region("us-west-1", "California, USA")
    var virginia = _region("us-east-1", "Virginia, USA")
    var found = asked.offers.copy()
    assert_equal(len(found), 4)
    assert_true(
        found[0]
        == _offer(
            "gpu_1x_a10",
            "1x A10 (24 GB PCIe)",
            "A10 (24 GB PCIe)",
            86,
            30,
            200,
            1400,
            1,
            Architecture.X86_64(),
            _two(california, virginia),
        )
    )
    assert_true(
        found[1]
        == _offer(
            "gpu_1x_gh200",
            "1x GH200 (96 GB)",
            "GH200 (96 GB)",
            149,
            64,
            432,
            4096,
            1,
            Architecture.Arm64(),
            _regions(virginia),
        )
    )
    assert_true(
        found[2]
        == _offer(
            "gpu_1x_h100_pcie",
            "1x H100 (80 GB PCIe)",
            "H100 (80 GB PCIe)",
            249,
            26,
            200,
            1024,
            1,
            Architecture.X86_64(),
            List[Region](),
        )
    )
    assert_true(
        found[3]
        == _offer(
            "gpu_8x_a100_80gb_sxm4",
            "8x A100 (80 GB SXM4)",
            "A100 (80 GB SXM4)",
            1432,
            240,
            1800,
            20000,
            8,
            Architecture.X86_64(),
            _regions(california),
        )
    )
    assert_true(found[0].available_in("us-east-1") and found[0].available_in("us-west-1"))
    assert_false(found[1].available_in("us-west-1"))


def _loaded(offers: List[InstanceTypeOffer]) -> FakeLambda:
    var fake = FakeLambda()
    fake.set_offers(offers.copy())
    return fake^


def test_the_prices_come_by_type_name_from_the_documented_catalog() raises:
    """The prices of the documented catalog, read through the view, are the
    cents per hour of each type name."""
    var offers = read_offers(_fixture("instance_types_documented.json"))
    var view = Reader(_loaded(offers), SchedulerId.new("sched-one"))
    var prices = view.prices()
    assert_equal(len(prices), 4)
    assert_equal(prices["gpu_1x_a10"], UInt64(86))
    assert_equal(prices["gpu_1x_gh200"], UInt64(149))
    assert_equal(prices["gpu_1x_h100_pcie"], UInt64(249))
    assert_equal(prices["gpu_8x_a100_80gb_sxm4"], UInt64(1432))


def test_a_catalog_that_cannot_be_read_is_an_error_not_an_empty_catalog() raises:
    """A 401, a 500 and a 429 on the type listing are errors with the sentence
    of each, never an empty list."""
    var statuses: List[Int] = [401, 500, 429]
    var files: List[String] = ["error_invalid_api_key.json", "error_internal.json", "error_rate_limited.json"]
    var messages: List[String] = [
        "the API answered 401 global/invalid-api-key",
        "the API answered 500 global/internal-error",
        "the API is rate limiting this client",
    ]
    for i in range(len(statuses)):
        var server = CannedServer.plain()
        server.on(_TYPES, Reply.json(statuses[i], _fixture(files[i])))
        var asked = server.ask(_connect(server, "wt_failed"), Call.InstanceTypes)
        assert_true(Bool(asked.error), files[i])
        assert_equal(String(asked.error.value()), messages[i], files[i])
        assert_equal(len(asked.offers), 0)


def test_a_type_with_a_negative_price_is_malformed() raises:
    """A price below zero is not read as a price."""
    var body = (
        '{"data": {"t": {"instance_type": {"name": "t", "price_cents_per_hour": -1,'
        ' "specs": {"vcpus": 1, "memory_gib": 1, "storage_gib": 1, "gpus": 1}}}}}'
    )
    var server = CannedServer.plain()
    server.on(_TYPES, Reply.json(200, body))
    var asked = server.ask(_connect(server, "wt_negative"), Call.InstanceTypes)
    assert_equal(asked.error.value().kind, ApiError.MALFORMED)
    var direct = Optional[ApiError]()
    try:
        _ = read_offers(body)
    except e:
        direct = e^
    assert_equal(direct.value().kind, ApiError.MALFORMED)


def _malformed(body: String) raises -> String:
    var why = Optional[ApiError]()
    try:
        _ = read_offers(body)
    except e:
        why = e^
    if not why:
        raise Error("accepted: " + body)
    assert_equal(why.value().kind, ApiError.MALFORMED)
    return why.value().text


def test_a_type_listing_that_is_not_the_documented_shape_is_malformed() raises:
    """A body that is not JSON, a null, a list for the map, a row with no
    specs and a price that is not a number are each malformed, and the text
    names the line and column of the shape and quotes nothing."""
    var bodies: List[String] = [
        "",
        "not json",
        "null",
        '{"data": []}',
        '{"data": {"t": {"instance_type": {"name": "t", "price_cents_per_hour": 1}}}}',
        '{"data": {"t": {"instance_type": {"name": "t", "price_cents_per_hour": "1",'
        ' "specs": {"vcpus": 1, "memory_gib": 1, "storage_gib": 1, "gpus": 1}}}}}',
        '{"data": {"t": {}}}',
    ]
    for body in bodies:
        var why = _malformed(body)
        assert_true(why.startswith("unexpected answer shape (line "), why)
    assert_true(_malformed('{"data": "' + _rep("y", 5000) + '"}').find("y").or_else(-1) < 0)


def main() raises:
    test_instance_types_come_back_with_every_field_and_ordered_by_name()
    test_the_documented_instance_types_come_back_with_every_field()
    test_the_prices_come_by_type_name_from_the_documented_catalog()
    test_a_catalog_that_cannot_be_read_is_an_error_not_an_empty_catalog()
    test_a_type_with_a_negative_price_is_malformed()
    test_a_type_listing_that_is_not_the_documented_shape_is_malformed()
    print("test_wire_types: PASS")
