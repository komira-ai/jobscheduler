# =============================================================================
# test_kind.mojo: the `gce` kind: a provider table checked offline and turned
# into a provider. Every provider here is built over the in-memory project; the
# one test that builds the cloud's client never calls it.
#
# The port of the seven tests of crates/js-provider-gce/tests/offline/kind.rs
# and of the unit test of crates/js-provider-gce/src/kind.rs (a_credential_that_
# cannot_be_read_refuses_the_table_under_its_variable), by name. The
# credential is read through komira's `EnvSource` and `FileSource`, so the last
# two tests hand `build_with` a `MapEnv` and a `MapFiles` and read no process
# environment; the Rust test of `build` that read the process environment is
# `build_with` over an empty `MapEnv` (the metadata server), which builds the
# client and never calls it.
#
# The API these tests assume (js_provider_gce/kind.mojo, as the plan gives it):
#   API_TIMEOUT_MS = 30000.
#   Refused(field: String, reason: String), the error `build` raises.
#   Context[K: Clock & Copyable](scheduler: SchedulerId, max_machines: Int,
#     live: Bool, clock: K, log: GceLog).
#   Built[K, A: GceApi]: `provider: GceProvider[A, K, GoogleIdentityVerifier]`.
#   build_over[A: GceApi, K](table: TomlValue, ctx: Context[K], api: A) raises
#     Refused -> Built[K, A]: every check of the table, no credential read;
#   build[K](table, ctx) raises Refused -> Built[K, HttpGce]: the same checks,
#     then `Credentials.standard()` and the real client;
#   build_with[E: EnvSource, F: FileSource, K](table, ctx, mut env: E, mut
#     files: F) raises Refused -> Built[K, HttpGce]: as `build` over these
#     sources. A credential that cannot be read refuses the table under the
#     field `GOOGLE_APPLICATION_CREDENTIALS` with the credential error's text.
# And of js_provider_gce/testing.mojo, as test_acquire.mojo says (`Account` is a
# `GceApi` and a copy of it is the same project).
#
# Catches: a fault found only when a machine is launched, a refusal that names
# nothing, an image used for the wrong architecture, an alias that is dropped, a
# missing image that launches anyway, a pool that ignores `launch`, a default
# that lists Spot, a provider built for another scheduler, a purchase list that
# is ignored, an allow list that reaches only the catalog or only the launch,
# capabilities that leave out an offer the catalog has returned, a `build` that
# skips the checks, a client that cannot be made from a good table, and a
# credential error that is swallowed or that outranks a fault of the table.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_not_equal, assert_true

from async_api.token import CancellationToken
from clock import ManualClock
from gcp_core import MapEnv, MapFiles
from toml import TomlValue, parse_toml

from js_elastic import (
    AcquireRequest,
    Acquired,
    Offer,
    Purchase,
    Reason,
    RefusalCode,
    SchedulerId,
    block_on,
)

from js_types import Model

from js_provider_gce.credential import KEY_FILE_VARIABLE
from js_provider_gce.identity import GoogleIdentityVerifier
from js_provider_gce.kind import API_TIMEOUT_MS, Built, Context, Refused, build, build_over, build_with
from js_provider_gce.launch import ProvisioningModel, TerminationAction
from js_provider_gce.log import GceLog
from js_provider_gce.model import AcceleratorTypeName, AttachedAccelerator
from js_provider_gce.provider import PAYLOAD_LIMIT, PROVIDER_ID, GceProvider
from js_provider_gce.testing import (
    ARM_IMAGE,
    ARM_TYPE,
    CPU_TYPE,
    NETWORK,
    PROJECT,
    SCHEDULER,
    SUBNETWORK,
    X86_IMAGE,
    ZONE,
    Account,
    ask,
    ask_as,
    label,
    machine,
    network,
    offer,
)

comptime _KNOWN = "project, zones, purchase, network, subnetwork, images, allowed_machine_types"
comptime _NETWORK_FORM = "must be global/networks/<name> or projects/<project>/global/networks/<name>"
comptime _SUBNETWORK_FORM = "must be regions/<region>/subnetworks/<name> or projects/<project>/regions/<region>/subnetworks/<name>"
comptime _IMAGE_FORM = "must be projects/<project>/global/images/<image> or projects/<project>/global/images/family/<family>"
comptime _ARRAY = "must be an array of strings"
comptime _STRING = "must be a string"


def _base() -> List[String]:
    """The lines of a good table: the rig's project, zone, network, subnetwork
    and an image for each architecture."""
    var lines = List[String]()
    lines.append('project = "' + PROJECT + '"')
    lines.append('zones = ["' + ZONE + '"]')
    lines.append('network = "' + NETWORK + '"')
    lines.append('subnetwork = "' + SUBNETWORK + '"')
    lines.append('images = { x86_64 = "' + X86_IMAGE + '", arm64 = "' + ARM_IMAGE + '" }')
    return lines^


def _key_of(line: String) -> String:
    return String(line[byte = 0 : line.find(" = ").or_else(-1)])


def _with(var lines: List[String], edit: String) -> List[String]:
    """`lines` with the key the line `edit` writes replaced or added; an empty
    `edit` changes nothing."""
    if edit == "":
        return lines^
    var key = _key_of(edit)
    for i in range(len(lines)):
        if _key_of(lines[i]) == key:
            lines[i] = edit
            return lines^
    lines.append(edit)
    return lines^


def _text(lines: List[String]) -> String:
    var out = String("")
    for line in lines:
        out += line + "\n"
    return out^


def _table(edit: String) raises -> TomlValue:
    """The good table with the key `edit` writes replaced or added."""
    return parse_toml(_text(_with(_base(), edit)).as_bytes())


def _without(key: String) raises -> TomlValue:
    """The good table without the key `key`."""
    var lines = List[String]()
    for line in _base():
        if _key_of(line) != key:
            lines.append(line)
    return parse_toml(_text(lines).as_bytes())


def _allowing(edit: String) raises -> TomlValue:
    """The good table, allowing the rig's two CPU machine types, with `edit`
    applied."""
    var lines = _with(_base(), 'allowed_machine_types = ["q9-standard-2", "q9a-standard-2"]')
    return parse_toml(_text(_with(lines^, edit)).as_bytes())


def _context(live: Bool) raises -> Context[ManualClock]:
    return Context[ManualClock](
        scheduler=SchedulerId.new(SCHEDULER),
        max_machines=4,
        live=live,
        clock=ManualClock(),
        log=GceLog.silent(),
    )


def _built(table: TomlValue, live: Bool, account: Account) raises -> Built[ManualClock, Account]:
    var ctx = _context(live)
    try:
        return build_over(table, ctx, account.copy())
    except refused:
        raise Error(refused.field + ": " + refused.reason)


def _over(table: TomlValue, ctx: Context[ManualClock]) -> Optional[Refused]:
    """The refusal of `build_over` over an empty project, none when the table is
    accepted. The try holds nothing that raises another type."""
    try:
        _ = build_over(table, ctx, Account())
    except refused:
        return Optional[Refused](refused^)
    return Optional[Refused]()


def _refusal(table: TomlValue) raises -> Refused:
    """The refusal of the table; fails when the table was accepted."""
    var found = _over(table, _context(False))
    if not found:
        raise Error("the table should be refused")
    return found.take()


def _checked(table: TomlValue, ctx: Context[ManualClock]) -> Optional[Refused]:
    """The refusal of `build`, which checks the table before it reads the
    credential."""
    try:
        _ = build(table, ctx)
    except refused:
        return Optional[Refused](refused^)
    return Optional[Refused]()


def _refusal_with(
    table: TomlValue, ctx: Context[ManualClock], mut env: MapEnv, mut files: MapFiles
) -> Optional[Refused]:
    """The refusal of `build_with` over these sources, none when it builds."""
    try:
        _ = build_with(table, ctx, env, files)
    except refused:
        return Optional[Refused](refused^)
    return Optional[Refused]()


def _offers(provider: GceProvider[Account, ManualClock, GoogleIdentityVerifier]) raises -> List[Offer]:
    return block_on(provider.catalog(), CancellationToken.never())


def _why(answer: Acquired, code: RefusalCode, var reason: Reason) raises:
    assert_true(answer.is_refused(), "expected a refusal, got " + String(answer))
    assert_true(answer.refusal.value().code == code, String(answer))
    assert_true(answer.refusal.value().reason == reason, String(answer))


def _offer_of(offers: List[Offer], arch: String, purchase: Purchase) raises -> Offer:
    """The first of `offers` of the architecture `arch` and the purchase
    `purchase`."""
    for listed in offers:
        if listed.arch == arch and listed.purchase and listed.purchase.value() == purchase:
            return listed.copy()
    raise Error("no offer of " + arch + " bought as " + String(purchase))


def _request(acquire: String, wanted: Offer) -> AcquireRequest:
    """The request to launch `wanted` for the acquire `acquire`, as the rig's
    scheduler."""
    var request = ask(acquire)
    request.offer = wanted.copy()
    return request^


@fieldwise_init
struct _Case(Copyable, Movable):
    """A faulty edit of the good table, and the field and reason it is refused
    with."""

    var edit: String
    var field: String
    var reason: String


def _cases() -> List[_Case]:
    var project = "not a project id (6 to 30 lower-case letters, digits and '-', starting with a letter and not ending with '-')"
    var two_regions = 'is in the region "region-one", and the zone "region-two-a" is not'
    var out = List[_Case]()
    out.append(_Case("project = 3", "project", _STRING))
    out.append(_Case('project = "Bad"', "project", project))
    out.append(_Case('zones = "region-one-a"', "zones", _ARRAY))
    out.append(_Case("zones = [1]", "zones", _ARRAY))
    out.append(_Case("zones = []", "zones", "lists no zone"))
    out.append(
        _Case(
            'zones = ["Bad Zone"]',
            "zones",
            '"Bad Zone" is not a zone name (a region name, \'-\' and a zone letter)',
        )
    )
    out.append(_Case('zones = ["region-one-a", "region-one-a"]', "zones", '"region-one-a" is listed twice'))
    out.append(_Case('purchase = "spot"', "purchase", _ARRAY))
    out.append(_Case('purchase = ["spot", 3]', "purchase", _ARRAY))
    out.append(_Case("purchase = []", "purchase", "lists no purchase option"))
    out.append(_Case('purchase = ["free"]', "purchase", '"free" is not one of on-demand, spot'))
    out.append(_Case('purchase = ["spot", "spot"]', "purchase", '"spot" is listed twice'))
    out.append(_Case('allowed_machine_types = "q9-standard-2"', "allowed_machine_types", _ARRAY))
    out.append(_Case("allowed_machine_types = [7]", "allowed_machine_types", _ARRAY))
    out.append(_Case("network = 3", "network", _STRING))
    out.append(_Case("subnetwork = 3", "subnetwork", _STRING))
    out.append(_Case('zones = ["region-one-a", "region-two-a"]', "subnetwork", two_regions))
    out.append(_Case('zones = ["region-two-a"]', "subnetwork", two_regions))
    out.append(_Case('images = "x86"', "images", "must be a table from architecture to image"))
    out.append(_Case("images = {}", "images", "must name an image for arm64 or x86_64"))
    out.append(
        _Case(
            'images = { sparc = "' + X86_IMAGE + '" }',
            "images.sparc",
            "unknown architecture; known: arm64, aarch64, x86_64",
        )
    )
    out.append(_Case("images = { x86_64 = 7 }", "images.x86_64", _STRING))
    out.append(
        _Case("images = { ppc64 = 5 }", "images.ppc64", "unknown architecture; known: arm64, aarch64, x86_64")
    )
    out.append(
        _Case('images = { ppc64 = "bad" }', "images.ppc64", "unknown architecture; known: arm64, aarch64, x86_64")
    )
    out.append(
        _Case(
            'images = { arm64 = "' + ARM_IMAGE + '", aarch64 = "' + ARM_IMAGE + '" }',
            "images.aarch64",
            "arm64 is given twice",
        )
    )
    var bad_networks: List[String] = [
        "default",
        "global/networks/",
        "global/networks/Default",
        "global/network/default",
        "projects/sample-project/networks/default",
        "projects/short/global/networks/default",
        "projects/sample-project",
        "projects/sample-project/global/networks/",
    ]
    for bad in bad_networks:
        out.append(_Case('network = "' + bad + '"', "network", _NETWORK_FORM))
    var bad_subnetworks: List[String] = [
        "default",
        "regions/region-one/default",
        "regions/region-one/subnetworks/",
        "regions//subnetworks/default",
        "regions/Region/subnetworks/default",
        "global/networks/default",
        "projects/short/regions/region-one/subnetworks/default",
    ]
    for bad in bad_subnetworks:
        out.append(_Case('subnetwork = "' + bad + '"', "subnetwork", _SUBNETWORK_FORM))
    var architectures: List[String] = ["x86_64", "arm64", "aarch64"]
    var bad_images: List[String] = [
        "js-agent",
        "projects/image-project/global/images/",
        "projects/image-project/global/images/family/",
        "projects/Bad/global/images/js-agent",
        "projects/image-project/images/js-agent",
        "projects/image-project/global/images/Js-Agent",
    ]
    for arch in architectures:
        for bad in bad_images:
            out.append(_Case("images = { " + arch + ' = "' + bad + '" }', "images." + arch, _IMAGE_FORM))
    return out^


def test_config_is_validated_at_parse() raises:
    """Every fault of the table is refused at parse time naming its field and
    why, with the exact text: an unknown field, which includes anything that
    looks like a credential and which lists the known fields; each required
    field missing; each field of the wrong type; a project that is not a
    project id; zones that are empty, not a zone name or listed twice; purchase
    options that are empty, unknown or listed twice; `allowed_machine_types`
    that is not an array of strings; a network, a subnetwork and an image in
    every malformed form; a subnetwork of a region that holds none of the
    zones; and an `images` table that is missing, not a table, empty, names an
    architecture that does not exist, or gives `arm64` twice as `aarch64` too.
    Every accepted form is built. It catches a fault that is found only when a
    machine is launched, and a refusal that names nothing."""
    var unknown = "unknown field; known: " + _KNOWN
    var credentials: List[String] = ["api_key", "private_key", "credentials_file", "key_file", "client_secret"]
    for key in credentials:
        var refused = _refusal(_table(key + ' = "x"'))
        assert_equal(refused.field, key)
        assert_equal(refused.reason, unknown, key)
    var required: List[String] = ["project", "zones", "network", "subnetwork", "images"]
    for key in required:
        var refused = _refusal(_without(key))
        assert_equal(refused.field, key)
        assert_equal(refused.reason, "required", key)
    var cases = _cases()
    for found in cases:
        var refused = _refusal(_table(found.edit))
        assert_equal(refused.field, found.field, found.edit)
        assert_equal(refused.reason, found.reason, found.edit)

    var account = Account()
    var good: List[String] = [
        'network = "projects/host-project/global/networks/shared"',
        'subnetwork = "projects/host-project/regions/region-one/subnetworks/shared"',
        'zones = ["region-one-a", "region-one-b"]',
        'purchase = ["spot", "on-demand"]',
        "allowed_machine_types = []",
        'images = { x86_64 = "projects/image-project/global/images/family/js-agent-x86" }',
        'images = { arm64 = "projects/image-project/global/images/js-agent-arm" }',
        'images = { aarch64 = "projects/image-project/global/images/js-agent-arm" }',
    ]
    for edit in good:
        _ = _built(_table(edit), False, account)


def test_a_pool_cap_below_one_is_refused() raises:
    """A context whose `max_machines` is 0 or negative is refused under the
    field `max_machines`, not turned into a cap of one machine. It catches a
    pool that launches a machine when it was allowed none."""
    for cap in [0, -3]:
        var ctx = Context[ManualClock](
            scheduler=SchedulerId.new(SCHEDULER),
            max_machines=cap,
            live=False,
            clock=ManualClock(),
            log=GceLog.silent(),
        )
        var found = _over(_table(""), ctx)
        if not found:
            raise Error("a cap below one should be refused")
        var refused = found.take()
        assert_equal(refused.field, "max_machines")
        assert_equal(refused.reason, "must be at least 1")


def test_each_architecture_gets_its_image_and_aarch64_is_arm64() raises:
    """Each architecture is launched from its own image, `aarch64` is read as
    `arm64`, and an architecture with no image is refused as not allowed with no
    instance inserted. It catches an image used for the wrong architecture, an
    alias that is dropped, and a missing image that launches anyway."""
    var account = Account()
    var aliased = _allowing('images = { aarch64 = "' + ARM_IMAGE + '", x86_64 = "' + X86_IMAGE + '" }')
    var provider = _built(aliased, True, account).provider.copy()
    var arm = offer(ARM_TYPE + "/on-demand", "arm64")
    var x86 = offer(CPU_TYPE + "/on-demand", "x86_64")
    var answer = provider.acquire(_request("a1", arm))
    assert_true(answer.is_accepted(), String(answer))
    answer = provider.acquire(_request("a2", x86))
    assert_true(answer.is_accepted(), String(answer))
    var inserts = account.fake.inserts()
    assert_equal(len(inserts), 2)
    assert_equal(inserts[0].image.as_str(), ARM_IMAGE)
    assert_equal(inserts[1].image.as_str(), X86_IMAGE)

    var only_x86 = _allowing('images = { x86_64 = "' + X86_IMAGE + '" }')
    var bare = Account()
    var narrow = _built(only_x86, True, bare).provider.copy()
    _why(narrow.acquire(_request("a3", arm)), RefusalCode.Shape, Reason.NotAllowed())
    assert_equal(bare.fake.inserted(), 0)


def test_launch_decides_the_second_lock_and_the_default_is_on_demand() raises:
    """A pool built `live` inserts over the given project, on demand by default
    since the table has no `purchase`, into the table's project and network,
    labelled with its scheduler; it refuses the name of another scheduler; and a
    pool built not live refuses the same acquire as disabled and inserts
    nothing. It catches a pool that ignores `launch`, a default that lists Spot,
    and a provider built for another scheduler."""
    var account = Account()
    var table = _allowing("")
    var live = _built(table, True, account).provider.copy()
    var listed = _offers(live)
    assert_true(len(listed) > 0)
    for each in listed:
        assert_true(Bool(each.purchase) and each.purchase.value() == Purchase.OnDemand(), each.id)
    var wanted = _offer_of(listed, "x86_64", Purchase.OnDemand())
    var answer = live.acquire(_request("a1", wanted))
    assert_true(answer.is_accepted(), String(answer))
    var inserts = account.fake.inserts()
    assert_equal(len(inserts), 1)
    assert_equal(inserts[0].project.as_str(), PROJECT)
    assert_true(inserts[0].network == network())
    assert_true(inserts[0].scheduling.provisioning_model == ProvisioningModel.Standard)
    var found = False
    for each in inserts[0].labels:
        if each == label("js-scheduler", SCHEDULER):
            found = True
    assert_true(found)
    var foreign = ask_as("sched-two", "a2")
    foreign.offer = wanted.copy()
    _why(live.acquire(foreign), RefusalCode.Shape, Reason.Name())
    var idle = Account()
    var plan = _built(table, False, idle).provider.copy()
    _why(plan.acquire(_request("a1", wanted)), RefusalCode.Denied, Reason.Disabled())
    assert_equal(idle.fake.inserted(), 0)


def test_purchase_reaches_the_catalog_and_the_launch() raises:
    """`purchase` reaches the catalog and the launch: a Spot-only table lists
    only Spot offers and inserts a Spot instance that is deleted when the cloud
    ends it, and a table that lists both lists both. It catches a purchase list
    that is ignored."""
    var account = Account()
    var spot = _allowing('purchase = ["spot"]')
    var provider = _built(spot, True, account).provider.copy()
    var listed = _offers(provider)
    assert_true(len(listed) > 0)
    for each in listed:
        assert_true(Bool(each.purchase) and each.purchase.value() == Purchase.Spot(), each.id)
    var wanted = _offer_of(listed, "x86_64", Purchase.Spot())
    var answer = provider.acquire(_request("a1", wanted))
    assert_true(answer.is_accepted(), String(answer))
    var inserts = account.fake.inserts()
    assert_true(inserts[0].scheduling.provisioning_model == ProvisioningModel.Spot)
    assert_true(Bool(inserts[0].scheduling.termination_action))
    assert_true(inserts[0].scheduling.termination_action.value() == TerminationAction.Delete)

    var both = _allowing('purchase = ["spot", "on-demand"]')
    var every = _offers(_built(both, True, account).provider.copy())
    var wants: List[Purchase] = [Purchase.Spot(), Purchase.OnDemand()]
    for purchase in wants:
        var seen = False
        for each in every:
            if each.purchase and each.purchase.value() == purchase:
                seen = True
        assert_true(seen, String(purchase))


def test_allowed_machine_types_limit_the_catalog_and_the_launch() raises:
    """`allowed_machine_types` limits both the catalog (it lists a CPU type only
    when the list names it; without a list only the offers with an accelerator
    are listed) and the launch (an offer of a type outside the list is refused as
    not allowed, with nothing inserted). It catches a list that reaches only one
    of the two."""
    var account = Account()
    var none = _built(_table(""), True, account).provider.copy()
    var listed = _offers(none)
    assert_true(len(listed) > 0)
    for each in listed:
        assert_true(Bool(each.accelerator), each.id)

    var only = _built(_table('allowed_machine_types = ["q9-standard-2"]'), True, account).provider.copy()
    listed = _offers(only)
    assert_true(len(listed) > 0)
    for each in listed:
        assert_equal(each.arch, "x86_64", each.id)
    var wanted = _offer_of(listed, "x86_64", Purchase.OnDemand())
    var outside = wanted.copy()
    outside.id = String(wanted.id.replace(CPU_TYPE, ARM_TYPE))
    assert_not_equal(outside.id, wanted.id)
    _why(only.acquire(_request("a1", outside)), RefusalCode.Shape, Reason.NotAllowed())
    assert_equal(account.fake.inserted(), 0)
    var answer = only.acquire(_request("a1", wanted))
    assert_true(answer.is_accepted(), String(answer))
    assert_equal(account.fake.inserted(), 1)


def test_the_provider_states_what_it_is_and_what_it_carries() raises:
    """What the provider says it is and carries: its id is the kind's name, it
    can launch, it limits the payload to 256 KiB, adds no boot step to any
    offer, has no unresolved acquire, and states Linux on `x86_64` and `arm64`
    machines that can be had whole and host ports; and once a catalog has
    carried an accelerator the translation table does not name, the
    capabilities name its model too. It catches capabilities that leave out an
    offer the catalog has returned."""
    var account = Account()
    var attached = List[AttachedAccelerator]()
    attached.append(AttachedAccelerator(type_name=AcceleratorTypeName("nvidia-l4"), count=1))
    account.fake.add_machine_type(machine("g2-standard-4", 4, attached^, "X86_64"))
    var provider = _built(_table('allowed_machine_types = ["g2-standard-4"]'), True, account).provider.copy()
    assert_true(provider.id() == materialize[PROVIDER_ID]())
    assert_true(provider.can_launch())
    assert_equal(provider.payload_limit(), PAYLOAD_LIMIT)
    assert_equal(PAYLOAD_LIMIT, 256 * 1024)
    assert_equal(len(provider.unresolved()), 0)
    assert_equal(len(provider.host_prep(offer("g2-standard-4/on-demand", "x86_64"))), 0)
    var before = provider.capabilities()
    assert_equal(len(before.os()), 1)
    assert_equal(before.os()[0], "linux")
    assert_equal(len(before.arch()), 2)
    assert_true(before.whole_host)
    assert_true(before.host_ports)
    assert_true(len(before.accelerators()) > 0)

    var listed = _offers(provider)
    var models = List[Model]()
    for each in listed:
        if each.accelerator:
            models.append(each.accelerator.value().model.copy())
    assert_true(len(models) > 0)
    for model in models:
        for known in before.accelerators():
            assert_true(known != model)
    var after = provider.capabilities()
    for model in models:
        var found = False
        for known in after.accelerators():
            if known == model:
                found = True
        assert_true(found)
    assert_equal(len(after.arch()), 2)


def test_build_checks_the_table_then_makes_the_cloud_client() raises:
    """`build` checks the same rules as `build_over` before it makes any client
    (a faulty table is refused with the same field) and a good table builds the
    provider over the cloud's client, which is made and never called; the
    credential comes from the sources given (an empty environment: the metadata
    server). It catches a `build` that skips the checks and a client that cannot
    be made from a good table."""
    var refused = _checked(_table('api_key = "x"'), _context(False))
    assert_true(Bool(refused))
    assert_equal(refused.value().field, "api_key")
    var good = _table("")
    var env = MapEnv()
    var files = MapFiles()
    var live = build_with(good, _context(True), env, files)
    var plan = build_with(good, _context(False), env, files)
    assert_true(live.provider.can_launch())
    assert_true(plan.provider.can_launch())
    assert_equal(API_TIMEOUT_MS, 30000)


def test_a_credential_that_cannot_be_read_refuses_the_table_under_its_variable() raises:
    """A credential that cannot be read refuses a good table under the name of
    the variable that names the key file, with the credential error's words; a
    table that is faulty is refused for its own field before the credential is
    read (with the same failing credential, the refusal names the table's field,
    not the variable)."""
    var env = MapEnv()
    env.set(KEY_FILE_VARIABLE, "key-dir/key.json")
    var files = MapFiles()
    files.put("key-dir/key.json", "not json")
    var refused = _refusal_with(_table(""), _context(False), env, files)
    assert_true(Bool(refused))
    assert_equal(refused.value().field, "GOOGLE_APPLICATION_CREDENTIALS")
    assert_equal(refused.value().reason, "GOOGLE_APPLICATION_CREDENTIALS: the key file is not JSON")
    var faulty = _refusal_with(_without("project"), _context(False), env, files)
    assert_true(Bool(faulty))
    assert_equal(faulty.value().field, "project")


def main() raises:
    test_config_is_validated_at_parse()
    test_each_architecture_gets_its_image_and_aarch64_is_arm64()
    test_launch_decides_the_second_lock_and_the_default_is_on_demand()
    test_purchase_reaches_the_catalog_and_the_launch()
    test_allowed_machine_types_limit_the_catalog_and_the_launch()
    test_the_provider_states_what_it_is_and_what_it_carries()
    test_build_checks_the_table_then_makes_the_cloud_client()
    test_a_credential_that_cannot_be_read_refuses_the_table_under_its_variable()
    test_a_pool_cap_below_one_is_refused()
    print("test_kind: PASS")
