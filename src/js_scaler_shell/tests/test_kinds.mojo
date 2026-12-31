# =============================================================================
# test_kinds.mojo: the registry of kinds: the provider kinds a pool of the
# configuration file may name and the platform kinds, each kind built from the
# provider table with the pool's name, class, clock, secret files, scheduler,
# `max_instances` and `launch`.
#
# The port of the unit tests of crates/js-lease-server/src/kinds.rs (the three
# clocks, which are the server's clock in the provider's terms) and of the builds
# of the standard kinds that tests/server/config_providers.rs and
# config_launch.rs make through the configuration file: the three standard kinds
# are registered, an unknown kind is refused on field `kind` with the known names,
# the floor a kind reports, a pool in `plan` builds a provider that is disabled
# and one in `live` a provider that is not, a pool with no `max_instances` gives
# the provider room for one machine, a table with an unknown key is refused naming
# the field, and the key file of the `lambdalabs` kind is read through the context's
# reader. Every provider is built over its real client, which is built and never
# called: nothing here reaches a network.
#
# The API assumed of `js_scaler_shell.kinds`:
#   - `struct KindError(Copyable, Movable, Equatable, Writable)`: `field`, `reason`.
#   - `struct BuildCtx[F: SecretFiles, C: Clock & Copyable]` (`SecretFiles` is
#     `js_config.secret.SecretFiles`; `Launch` is `js_scaler.LaunchMode`, since
#     `js_config` holds none): `pool: String`, `class_: ResourceClass`, `clock: C`,
#     `files: F`, `scheduler: SchedulerId`, `max_instances: UInt64`, `launch:
#     LaunchMode`.
#   - `struct Floor`: `gpus: UInt64`, `gpu_class: Optional[Model]`; `need(self) ->
#     Optional[AcceleratorNeed]` (the class, the count saturated at `UInt32.MAX`;
#     none without a class).
#   - `struct ElasticBuilt[C: Clock & Copyable]`: `provider` (an `AnyProvider` of
#     the three real providers over clock `C`), `floor: Floor`, `exec:
#     List[ExecMode]`, `idle_costs: Bool`.
#   - `struct PlatformKind`: `PlatformKind.DEFAULT`, `PlatformKind.hostless(name)`,
#     `name()`, `has_hosts()`.
#   - `struct Kinds[C: Clock & Copyable]`: `standard()`, `with_kind(var self, name:
#     String, built: ElasticBuilt[C]) -> Self` (a kind registered under `name`,
#     which builds `built` for any table; a second registration of the name
#     replaces the first), `with_platform(var self, kind) -> Self`,
#     `platform(name) -> Optional[PlatformKind]`, `platform_names() ->
#     List[String]`, `has(name) -> Bool`, `names() -> List[String]` (sorted), and
#     `build[F: SecretFiles](self, kind: String, table: TomlValue, ctx:
#     BuildCtx[F, C]) raises KindError -> ElasticBuilt[C]`.
#   - `struct ProviderClock[C]`, `struct Ec2Clock[C]`, `struct GceClock[C]`, each
#     made with the server's clock and answering `now_ns()`: the whole
#     milliseconds of the server's clock, in nanoseconds (the providers' `Clock`
#     is komira's, so each is a one-line forwarder; the three names are the
#     Rust crate's).
#
# Not ported: the kinds built through the configuration file's reading (its
# refusals, its pool order and its lifetime keys), which are the file reader's
# (`js_config`) and the server's.
#
# Catches: a provider clock that counts from another origin or keeps the
# sub-millisecond part (which would make the launch interval a guess), a kind
# missing from the registry or one that is not sorted, an unknown kind refused on
# another field or with other words, a name that is not quoted as Rust quotes it, a
# kind that cannot be added or replaced, a hostless platform that reports hosts, a
# floor that keeps a class with no GPUs or wraps past `u32`, a pool that ignores
# `launch` (spending in `plan`), a pool with no `max_instances` that has no room, a
# key file read without the context's reader or quoted in a refusal, and a table
# that is refused with another field.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from toml import TomlValue, parse_toml

from js_config.refusal import BadValue
from js_config.secret import SecretFiles
from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootPayload,
    HostName,
    Purchase,
    Reason,
    RefusalCode,
    SchedulerId,
)
from js_scaler import LaunchMode
from js_scaler.fixtures import offer as fixture_offer
from js_scaler_shell.kinds import (
    BuildCtx,
    Ec2Clock,
    ElasticBuilt,
    Floor,
    GceClock,
    KindError,
    Kinds,
    PlatformKind,
    ProviderClock,
)
from js_types import AcceleratorNeed, ExecMode, Model, ResourceClass

comptime _KEY_FILE = "/run/credentials/js/lambda-key"
comptime _SECRET = "LAMBDA-KEY-VALUE-7f3a"
comptime _MS_NS: UInt64 = 1_000_000
comptime _TYPES = 'types = [{ name = "gpu_1x_a10" }]'
comptime _EC2 = 'region = "region-a"\nimages = { x86_64 = "ami-0123456789abcdef0" }\nallowed_instance_types = ["m7.large"]\n'
comptime _GCE = 'project = "sample-project"\nzones = ["region-one-a"]\nnetwork = "global/networks/default"\nsubnetwork = "regions/region-one/subnetworks/default"\nimages = { x86_64 = "projects/image-project/global/images/js-agent-x86" }\nallowed_machine_types = ["q9-standard-2"]\n'


struct _Asked(Movable):
    var paths: List[String]

    def __init__(out self):
        self.paths = List[String]()


struct _Files(SecretFiles, Copyable, Movable):
    """The secret files of a test: the key file answers `content`, or refuses
    with `refusal` when that is set; every path asked is noted."""

    var content: String
    var refusal: Optional[String]
    var asked: ArcPointer[_Asked]

    def __init__(out self, content: String, refusal: Optional[String] = Optional[String]()):
        self.content = content.copy()
        self.refusal = refusal.copy()
        self.asked = ArcPointer[_Asked](_Asked())

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        self.asked[].paths.append(path.copy())
        if self.refusal:
            raise BadValue(self.refusal.value())
        if path != _KEY_FILE:
            raise BadValue(path + ": No such file or directory (os error 2)")
        return List[UInt8](self.content.as_bytes())

    def read_plain(self, path: String) raises BadValue -> String:
        raise BadValue(String("not read in these tests"))


def _ctx(
    files: _Files, launch: LaunchMode, max_instances: UInt64 = 4
) raises -> BuildCtx[_Files, ManualClock]:
    return BuildCtx[_Files, ManualClock](
        pool=String("gpu"),
        class_=ResourceClass.whole_node(),
        clock=ManualClock(),
        files=files.copy(),
        scheduler=SchedulerId.new("sched-one"),
        max_instances=max_instances,
        launch=launch,
    )


def _table(text: String) raises -> TomlValue:
    return parse_toml(text.as_bytes())


def _lambda_table(rest: String) raises -> TomlValue:
    return _table('api_key_file = "' + String(_KEY_FILE) + '"\n' + rest)


def _built(
    kind: String, table: TomlValue, launch: LaunchMode, max_instances: UInt64 = 4
) raises -> ElasticBuilt[ManualClock]:
    var ctx = _ctx(_Files(String(_SECRET) + "\n"), launch, max_instances)
    try:
        return Kinds[ManualClock].standard().build(kind, table, ctx)
    except refused:
        raise Error(kind + " " + refused.field + ": " + refused.reason)


def _refusal(kind: String, table: TomlValue, files: _Files) raises -> KindError:
    var ctx = _ctx(files, LaunchMode.Plan)
    try:
        _ = Kinds[ManualClock].standard().build(kind, table, ctx)
    except refused:
        return refused^
    raise Error("the table should be refused")


def _request(
    scheduler: String, acquire: String, offer_id: String, zone: String = "zone-a1"
) raises -> AcquireRequest:
    """A request named for `scheduler` for the on-demand offer `offer_id` of an
    x86_64 machine in the zone `zone` (`zone-a1` unless given)."""
    var id = AcquireId.new(acquire)
    var offer = fixture_offer(offer_id, 100)
    offer.zone = Optional[String](zone)
    offer.purchase = Optional[Purchase](Purchase.OnDemand())
    return AcquireRequest(
        acquire=id.copy(),
        pool=String("gpu"),
        name=HostName.derive(SchedulerId.new(scheduler), id),
        offer=offer^,
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload("payload"),
    )


def _is(answer: Acquired, code: RefusalCode, reason: Reason) -> Bool:
    if not answer.is_refused():
        return False
    var refusal = answer.refusal.value().copy()
    return refusal.code == code and refusal.reason == reason


def _same(got: List[String], want: List[String]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def _repeat(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _texts(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def test_the_providers_clock_is_the_servers() raises:
    """(ported) The `lambdalabs` provider's clock reads the server's clock in
    whole milliseconds since the epoch, as nanoseconds, and moves when it moves;
    a part of a millisecond is dropped."""
    var server = ManualClock(5_000 * _MS_NS)
    var clock = ProviderClock[ManualClock](server.copy())
    assert_equal(clock.now_ns(), 5_000 * _MS_NS)
    server.advance_ns(2_000 * _MS_NS)
    assert_equal(clock.now_ns(), 7_000 * _MS_NS)
    server.advance_ns(999_999)
    assert_equal(clock.now_ns(), 7_000 * _MS_NS)


def test_the_ec2_providers_clock_is_the_servers() raises:
    """(ported) The `ec2` provider's clock reads the server's clock in whole
    milliseconds since the epoch, as nanoseconds, and moves when it moves."""
    var server = ManualClock(9_000 * _MS_NS)
    var clock = Ec2Clock[ManualClock](server.copy())
    assert_equal(clock.now_ns(), 9_000 * _MS_NS)
    server.advance_ns(3_000 * _MS_NS)
    assert_equal(clock.now_ns(), 12_000 * _MS_NS)
    server.advance_ns(1)
    assert_equal(clock.now_ns(), 12_000 * _MS_NS)


def test_the_gce_providers_clock_is_the_servers() raises:
    """(ported) The `gce` provider's clock reads the server's clock in whole
    milliseconds since the epoch, as nanoseconds, and moves when it moves."""
    var server = ManualClock(11_000 * _MS_NS)
    var clock = GceClock[ManualClock](server.copy())
    assert_equal(clock.now_ns(), 11_000 * _MS_NS)
    server.advance_ns(4_000 * _MS_NS)
    assert_equal(clock.now_ns(), 15_000 * _MS_NS)
    server.advance_ns(_MS_NS - 1)
    assert_equal(clock.now_ns(), 15_000 * _MS_NS)


def test_the_standard_kinds_are_lambdalabs_ec2_gce_and_the_default_platform() raises:
    """(new) The standard registry holds the provider kinds `ec2`, `gce` and
    `lambdalabs`, in that order, and the platform kind `default`; `static` is not
    a provider kind (the file reader refuses it with the migration); `default`
    has hosts, and no other platform is known."""
    var kinds = Kinds[ManualClock].standard()
    assert_true(_same(kinds.names(), _texts("ec2", "gce", "lambdalabs")))
    assert_true(kinds.has("lambdalabs"))
    assert_true(kinds.has("ec2"))
    assert_true(kinds.has("gce"))
    assert_false(kinds.has("static"))
    assert_false(kinds.has(""))
    assert_true(_same(kinds.platform_names(), _texts("default")))
    var default = kinds.platform("default")
    assert_true(Bool(default))
    assert_equal(default.value().name(), "default")
    assert_true(default.value().has_hosts())
    assert_false(Bool(kinds.platform("kubernetes")))
    assert_true(default.value().name() == PlatformKind.DEFAULT.name())


def test_an_unknown_kind_is_refused_on_field_kind_with_the_known_names() raises:
    """(new) A kind the registry does not hold is refused on field `kind` with
    the name quoted as Rust quotes it (a quote in it escaped) and the known names,
    sorted; the table is not read."""
    var kinds = Kinds[ManualClock].standard()
    var ctx = _ctx(_Files(""), LaunchMode.Plan)
    var known = " is not a kind; known: ec2, gce, lambdalabs"
    var names = _texts("x", 'we"ird', "")
    var quoted = _texts('"x"', '"we\\"ird"', '""')
    for i in range(len(names)):
        var refused = Optional[KindError]()
        var empty = _table("")
        try:
            _ = kinds.build(names[i], empty, ctx)
        except e:
            refused = Optional[KindError](e^)
        assert_true(Bool(refused))
        assert_equal(refused.value().field, "kind")
        assert_equal(refused.value().reason, quoted[i] + known)
    assert_equal(len(ctx.files.asked[].paths), 0)


def test_a_kind_registered_by_a_test_is_built() raises:
    """(ported) A kind registered under a name is listed and built: its table is
    not read, and it answers the floor, the execution modes and the idle cost it
    was registered with; a second registration of the name replaces the first; the
    standard kinds are still there and the unknown-kind refusal lists the new
    one."""
    var table = _lambda_table(_TYPES)
    var standard = _built("lambdalabs", table, LaunchMode.Plan)
    var two_a10 = Floor(gpus=2, gpu_class=Optional[Model](Model.parse("nvidia-a10")))
    var other = ElasticBuilt[ManualClock](
        provider=standard.provider.copy(),
        floor=two_a10.copy(),
        exec=[ExecMode.Container],
        idle_costs=False,
    )
    var idle = ElasticBuilt[ManualClock](
        provider=standard.provider.copy(),
        floor=Floor(gpus=0, gpu_class=Optional[Model]()),
        exec=[ExecMode.Container],
        idle_costs=True,
    )
    var kinds = Kinds[ManualClock].standard().with_kind("other-cloud", other^)
    assert_true(kinds.has("other-cloud"))
    assert_true(_same(kinds.names(), _texts("ec2", "gce", "lambdalabs", "other-cloud")))
    var ctx = _ctx(_Files(""), LaunchMode.Live)
    var built = kinds.build("other-cloud", _table("anything = 1"), ctx)
    assert_equal(built.floor.gpus, UInt64(2))
    assert_equal(built.floor.gpu_class.value().as_str(), "nvidia-a10")
    assert_false(built.idle_costs)
    assert_equal(len(built.exec), 1)
    assert_true(built.exec[0] == ExecMode.Container)
    assert_equal(len(ctx.files.asked[].paths), 0)

    var replaced = kinds.copy().with_kind("other-cloud", idle^)
    assert_true(_same(replaced.names(), _texts("ec2", "gce", "lambdalabs", "other-cloud")))
    var again = replaced.build("other-cloud", _table(""), ctx)
    assert_equal(again.floor.gpus, UInt64(0))
    assert_true(again.idle_costs)
    var refused = Optional[KindError]()
    var empty = _table("")
    try:
        _ = replaced.build("third", empty, ctx)
    except e:
        refused = Optional[KindError](e^)
    assert_equal(
        refused.value().reason,
        '"third" is not a kind; known: ec2, gce, lambdalabs, other-cloud',
    )
    # The registry the kind was added to is untouched.
    assert_false(Kinds[ManualClock].standard().has("other-cloud"))


def test_only_default_platform_has_hosts_and_a_hostless_one_does_not() raises:
    """(ported) The `default` platform kind runs jobs on hosts of ours; a kind
    registered as hostless (a test's, to reach the checks of a pool that names
    only hostless platforms) has none; both are found by name and listed in
    order, and a platform name is not a provider kind."""
    var hostless = PlatformKind.hostless("walk-platform")
    assert_equal(hostless.name(), "walk-platform")
    assert_false(hostless.has_hosts())
    assert_equal(PlatformKind.DEFAULT.name(), "default")
    assert_true(PlatformKind.DEFAULT.has_hosts())
    var kinds = Kinds[ManualClock].standard().with_platform(hostless.copy())
    assert_true(_same(kinds.platform_names(), _texts("default", "walk-platform")))
    assert_false(kinds.platform("walk-platform").value().has_hosts())
    assert_true(kinds.platform("default").value().has_hosts())
    assert_false(kinds.has("walk-platform"))
    var replaced = kinds.copy().with_platform(PlatformKind.hostless("default"))
    assert_false(replaced.platform("default").value().has_hosts())
    assert_equal(len(replaced.platform_names()), 2)


def test_the_floor_need_is_the_gpus_of_the_class_and_none_without_a_class() raises:
    """(new) The accelerators a demand at the floor asks for are its GPUs of its
    class, with no other key set; a floor of no class asks for none; a count past
    what a request can hold is the largest it can."""
    var a10 = Model.parse("nvidia-a10")
    var need = Floor(gpus=3, gpu_class=Optional[Model](a10.copy())).need()
    assert_true(Bool(need))
    assert_equal(need.value().model.value().as_str(), "nvidia-a10")
    assert_equal(need.value().count, UInt32(3))
    assert_false(Bool(need.value().vendor))
    assert_false(Bool(need.value().memory_per_device))
    assert_false(Bool(need.value().interconnect))
    assert_false(Bool(need.value().form_factor))
    assert_false(Bool(Floor(gpus=0, gpu_class=Optional[Model]()).need()))
    var none_needed = Floor(gpus=0, gpu_class=Optional[Model](a10.copy())).need()
    assert_equal(none_needed.value().count, UInt32(0))
    var huge = Floor(gpus=UInt64(UInt32.MAX) + 5, gpu_class=Optional[Model](a10^)).need()
    assert_equal(huge.value().count, UInt32.MAX)


def test_lambdalabs_builds_a_live_provider_only_for_launch_live_with_container_exec_and_a_gpu_floor() raises:
    """(new) The `lambdalabs` kind reports the floor its types give (one GPU of
    class `nvidia-a10`), hosts that run containers and no idle cost; a pool in
    `plan` builds a provider that is disabled (an acquire is `Denied`/`Disabled`)
    and a pool in `live` one that is not (a machine named for another scheduler is
    refused for its name, before any call); the provider is `lambdalabs` and can
    launch."""
    var table = _lambda_table(_TYPES + '\nregions = ["us-west-1"]')
    var plan = _built("lambdalabs", table, LaunchMode.Plan)
    assert_equal(plan.floor.gpus, UInt64(1))
    assert_equal(plan.floor.gpu_class.value().as_str(), "nvidia-a10")
    assert_equal(len(plan.exec), 1)
    assert_true(plan.exec[0] == ExecMode.Container)
    assert_false(plan.idle_costs)
    assert_equal(plan.provider.id().as_str(), "lambdalabs")
    assert_true(plan.provider.can_launch())
    var foreign = _request("sched-two", "acquire-1", "gpu_1x_a10")
    foreign.offer.zone = Optional[String]("us-west-1")
    assert_true(_is(plan.provider.acquire(foreign^), RefusalCode.Denied, Reason.Disabled()))
    var live = _built("lambdalabs", table, LaunchMode.Live)
    var other = _request("sched-two", "acquire-1", "gpu_1x_a10")
    other.offer.zone = Optional[String]("us-west-1")
    assert_true(_is(live.provider.acquire(other^), RefusalCode.Shape, Reason.Name()))


def test_ec2_and_gce_build_with_a_zero_floor_and_idle_costs() raises:
    """(new) The `ec2` and `gce` kinds promise no GPU (a floor of none and of no
    class) but their catalogs have GPU sizes, so a host of either costs money idle
    (`idle_costs`); both run containers; a pool in `plan` builds a disabled
    provider and a pool in `live` one that refuses the name of another
    scheduler's machine; the providers are `ec2` and `gce`."""
    var ec2 = _table(_EC2)
    var gce = _table(_GCE)
    var kinds: List[String] = ["ec2", "gce"]
    var tables = List[TomlValue]()
    tables.append(ec2.copy())
    tables.append(gce.copy())
    var offers: List[String] = ["m7.large", "q9-standard-2"]
    var zones: List[String] = ["region-a1", "region-one-a"]
    for i in range(2):
        var plan = _built(kinds[i], tables[i], LaunchMode.Plan)
        assert_equal(plan.floor.gpus, UInt64(0))
        assert_false(Bool(plan.floor.gpu_class))
        assert_true(plan.idle_costs)
        assert_equal(len(plan.exec), 1)
        assert_true(plan.exec[0] == ExecMode.Container)
        assert_equal(plan.provider.id().as_str(), kinds[i])
        assert_true(plan.provider.can_launch())
        assert_true(
            _is(
                plan.provider.acquire(_request("sched-one", "acquire-1", offers[i], zones[i])),
                RefusalCode.Denied,
                Reason.Disabled(),
            )
        )
        var live = _built(kinds[i], tables[i], LaunchMode.Live)
        assert_true(
            _is(
                live.provider.acquire(_request("sched-two", "acquire-2", offers[i], zones[i])),
                RefusalCode.Shape,
                Reason.Name(),
            )
        )


def test_a_pool_with_no_max_instances_gives_the_provider_one_machine() raises:
    """(new) A pool whose `max_instances` is 0 (the file gave none; the pool is
    refused for it after the kind is built) gives each provider room for one
    machine, not none; a pool with 4 gives room for 4. It catches a kind that
    refuses to build, or one that builds a provider that can never launch."""
    var tables = List[TomlValue]()
    tables.append(_lambda_table(_TYPES))
    tables.append(_table(_EC2))
    tables.append(_table(_GCE))
    var kinds: List[String] = ["lambdalabs", "ec2", "gce"]
    for i in range(3):
        var none = _built(kinds[i], tables[i], LaunchMode.Live, 0)
        var one = none.provider.capacity()
        assert_equal(one.supplied, UInt32(0), kinds[i])
        assert_equal(one.can_add.value(), UInt32(1), kinds[i])
        var four = _built(kinds[i], tables[i], LaunchMode.Live, 4)
        assert_equal(four.provider.capacity().can_add.value(), UInt32(4), kinds[i])


def test_a_kind_refuses_an_unknown_key_with_its_field() raises:
    """(new) A table with a key the kind does not know is refused naming the key
    and listing the known ones, in the provider crate's own words; the
    constructors read no secret file for it."""
    var files = _Files(String(_SECRET))
    var lambda_known = "api_key_file, regions, types, ssh_key, api_url"
    var ec2_known = "region, purchase, images, allowed_instance_types, capacity_block_hours"
    var gce_known = "project, zones, purchase, network, subnetwork, images, allowed_machine_types"
    var lambda_refused = _refusal("lambdalabs", _lambda_table(_TYPES + '\napi_keyfile = "x"'), files)
    assert_equal(lambda_refused.field, "api_keyfile")
    assert_equal(lambda_refused.reason, "unknown field; known: " + lambda_known)
    var ec2_refused = _refusal("ec2", _table(_EC2 + 'api_key = "x"'), files)
    assert_equal(ec2_refused.field, "api_key")
    assert_equal(ec2_refused.reason, "unknown field; known: " + ec2_known)
    var gce_refused = _refusal("gce", _table(_GCE + 'credentials = "x"'), files)
    assert_equal(gce_refused.field, "credentials")
    assert_equal(gce_refused.reason, "unknown field; known: " + gce_known)
    assert_equal(len(files.asked[].paths), 0)
    var missing = _refusal("lambdalabs", _table(_TYPES), files)
    assert_equal(missing.field, "api_key_file")
    assert_equal(missing.reason, "required")


def test_secret_files_are_read_through_the_context() raises:
    """(new) The key file of the `lambdalabs` kind is read through the context's
    reader, once, at the path the table names; a file the reader refuses is
    refused at `api_key_file` with the reader's own reason, which holds no key;
    a file with no key, two words or a key too long is refused at `api_key_file`
    naming the path and never the content; the `ec2` and `gce` kinds ask the
    reader for nothing."""
    var table = _lambda_table(_TYPES)
    var good = _Files(String(_SECRET) + "\n")
    _ = Kinds[ManualClock].standard().build("lambdalabs", table, _ctx(good, LaunchMode.Plan))
    assert_true(_same(good.asked[].paths, _texts(String(_KEY_FILE))))

    var reason = String(_KEY_FILE) + " must be a regular file owned by the user running the server and readable only by that user (mode 0600 or 0400), not mode 0644 owned by uid 1000"
    var open = _Files(String(_SECRET), Optional[String](reason.copy()))
    var refused = _refusal("lambdalabs", table, open)
    assert_equal(refused.field, "api_key_file")
    assert_equal(refused.reason, reason)
    assert_false(String(_SECRET) in refused.reason)

    var bad: List[String] = ["  \n", "two words", _repeat("k", 5000)]
    for content in bad:
        var got = _refusal("lambdalabs", table, _Files(content))
        assert_equal(got.field, "api_key_file")
        assert_true(String(_KEY_FILE) in got.reason, got.reason)
        assert_false("two words" in got.reason, got.reason)

    var quiet = _Files(String(_SECRET))
    _ = Kinds[ManualClock].standard().build("ec2", _table(_EC2), _ctx(quiet, LaunchMode.Plan))
    _ = Kinds[ManualClock].standard().build("gce", _table(_GCE), _ctx(quiet, LaunchMode.Plan))
    assert_equal(len(quiet.asked[].paths), 0)


def test_a_kind_error_compares_by_field_and_reason_and_is_written_with_both() raises:
    """(new) Two refusals are equal when the field and the reason are, differ when
    either does, and are written `<field>: <reason>`."""
    var refused = KindError(String("api_key_file"), String("required"))
    assert_equal(String(refused), "api_key_file: required")
    assert_true(refused == KindError(String("api_key_file"), String("required")))
    assert_true(refused != KindError(String("api_key_file"), String("other")))
    assert_true(refused != KindError(String("kind"), String("required")))


def test_platform_kinds_are_listed_in_the_order_of_their_names() raises:
    """(new) A platform kind whose name sorts before another's is listed before
    it, whatever the order they were registered in."""
    var kinds = Kinds[ManualClock].standard().with_platform(
        PlatformKind.hostless("aaa-platform")
    )
    assert_true(_same(kinds.platform_names(), _texts("aaa-platform", "default")))
    assert_false(kinds.platform("aaa-platform").value().has_hosts())


def test_a_pool_with_the_largest_max_instances_gives_the_provider_room() raises:
    """(new) A `max_instances` past what the providers count in is the most they
    count in, not zero and not a refusal to build."""
    var built = _built("lambdalabs", _lambda_table(_TYPES), LaunchMode.Live, UInt64.MAX)
    assert_true(Bool(built.provider.capacity().can_add))
    assert_true(built.provider.capacity().can_add.value() > UInt32(1))


def main() raises:
    test_the_providers_clock_is_the_servers()
    print("test_the_providers_clock_is_the_servers: PASS")
    test_the_ec2_providers_clock_is_the_servers()
    print("test_the_ec2_providers_clock_is_the_servers: PASS")
    test_the_gce_providers_clock_is_the_servers()
    print("test_the_gce_providers_clock_is_the_servers: PASS")
    test_the_standard_kinds_are_lambdalabs_ec2_gce_and_the_default_platform()
    print("test_the_standard_kinds_are_lambdalabs_ec2_gce_and_the_default_platform: PASS")
    test_an_unknown_kind_is_refused_on_field_kind_with_the_known_names()
    print("test_an_unknown_kind_is_refused_on_field_kind_with_the_known_names: PASS")
    test_a_kind_registered_by_a_test_is_built()
    print("test_a_kind_registered_by_a_test_is_built: PASS")
    test_only_default_platform_has_hosts_and_a_hostless_one_does_not()
    print("test_only_default_platform_has_hosts_and_a_hostless_one_does_not: PASS")
    test_the_floor_need_is_the_gpus_of_the_class_and_none_without_a_class()
    print("test_the_floor_need_is_the_gpus_of_the_class_and_none_without_a_class: PASS")
    test_lambdalabs_builds_a_live_provider_only_for_launch_live_with_container_exec_and_a_gpu_floor()
    print("test_lambdalabs_builds_a_live_provider_only_for_launch_live_with_container_exec_and_a_gpu_floor: PASS")
    test_ec2_and_gce_build_with_a_zero_floor_and_idle_costs()
    print("test_ec2_and_gce_build_with_a_zero_floor_and_idle_costs: PASS")
    test_a_pool_with_no_max_instances_gives_the_provider_one_machine()
    print("test_a_pool_with_no_max_instances_gives_the_provider_one_machine: PASS")
    test_a_kind_refuses_an_unknown_key_with_its_field()
    print("test_a_kind_refuses_an_unknown_key_with_its_field: PASS")
    test_secret_files_are_read_through_the_context()
    print("test_secret_files_are_read_through_the_context: PASS")
    test_a_kind_error_compares_by_field_and_reason_and_is_written_with_both()
    print("test_a_kind_error_compares_by_field_and_reason_and_is_written_with_both: PASS")
    test_platform_kinds_are_listed_in_the_order_of_their_names()
    print("test_platform_kinds_are_listed_in_the_order_of_their_names: PASS")
    test_a_pool_with_the_largest_max_instances_gives_the_provider_room()
    print("test_a_pool_with_the_largest_max_instances_gives_the_provider_room: PASS")
