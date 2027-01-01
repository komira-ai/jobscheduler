# =============================================================================
# kind.mojo: the `gce` kind of a service's table of provider kinds: machines
# that are Compute Engine instances.
#
# The port of `kind.rs` of the Rust crate js-provider-gce. A machine provider
# of this kind is written in the service's configuration file as
#
#     [[machine_provider]]
#     name = "cloud"
#     kind = "gce"
#     project = "sample-project"
#     zones = ["us-central1-a", "us-central1-b"]
#     purchase = ["spot", "on-demand"]
#     network = "global/networks/default"
#     subnetwork = "regions/us-central1/subnetworks/default"
#     images = { x86_64 = "projects/sample-project/global/images/family/js-agent-x86" }
#
# `build` reads the table the service hands it (everything but `name` and
# `kind`) and the facts the pool decides, checks every rule that needs no
# network, and returns the provider. It makes no call: the client is built, not
# used. There is no credential key: the client authenticates with the
# application-default credentials (the key file `GOOGLE_APPLICATION_CREDENTIALS`
# names, else the service account of the machine the service runs on), never
# with anything the table holds.
#
# The keys, each refusal naming the field relative to the provider table:
#   - `project` (required): the project id the provider launches into;
#   - `zones` (required): the zones, in preference order, at least one, none
#     twice;
#   - `purchase` (optional): the provisioning models in order, from `on-demand`
#     and `spot`. When absent it is `["on-demand"]`;
#   - `network` (required): the VPC network every instance is attached to, as
#     `global/networks/<name>` or `projects/<project>/global/networks/<name>`;
#   - `subnetwork` (required): its subnetwork, as
#     `regions/<region>/subnetworks/<name>` or
#     `projects/<project>/regions/<region>/subnetworks/<name>`. A subnetwork is
#     regional, so every zone must be in its region. An instance gets no
#     external address: the subnetwork gives it its way out (Cloud NAT, for
#     one);
#   - `images` (required): a table from architecture to machine image. The keys
#     are `arm64` (or its alias `aarch64`, which is read as `arm64`; naming both
#     is refused) and `x86_64`, at least one of them, and each value is a global
#     image (`projects/<project>/global/images/<image>`) or an image family
#     (`projects/<project>/global/images/family/<family>`). An architecture the
#     catalog offers and `images` lacks is not an error here: the provider
#     refuses its acquires;
#   - `allowed_machine_types` (optional): the machine types the pool may launch
#     and, in the catalog, offer. When absent the catalog lists the offers with
#     an accelerator and the provider launches any type it is offered.
#
# The pool's `launch` setting decides the second lock the provider has: `live`
# builds it enabled and live, anything else builds it disabled and in dry-run
# mode, so a scaler that ignored `launch` still could not launch from it.
#
# What differs from the Rust crate: the context holds the log the provider says
# what it passes over to; `build_with` takes the environment and the files the
# credential is read through (`build` is `build_with` over the process's); the
# real client's own setup failure (the TLS roots) is a refusal under the field
# `client`.
# =============================================================================

from clock import Clock
from gcp_core import EnvSource, FileSource, ProcessEnv, ProcessFiles
from toml import TomlKind, TomlValue

from js_elastic import SchedulerId
from js_types._debug import debug_quoted

from .api import GceApi
from .catalog import GceCatalogSettings
from .config import GceConfig, Images
from .credential import KEY_FILE_VARIABLE, Credentials, TokenTime
from .error import SettingsError
from .http_call import Endpoints
from .http_gce import HttpGce
from .identity import GoogleIdentityVerifier
from .launch import ImagePath, NetworkInterface, is_resource_name
from .log import GceLog
from .model import MachineTypeName, Project, Zone
from .provider import GceProvider

comptime API_TIMEOUT_MS: Int = 30_000
"""How long one call to the cloud may take, in milliseconds, connect and TLS
included."""

# The fields of a `gce` provider table (`name` and `kind` are the service's and
# are not passed).
comptime _KNOWN = "project, zones, purchase, network, subnetwork, images, allowed_machine_types"

# Why a network value is refused.
comptime _NETWORK_FORM = "must be global/networks/<name> or projects/<project>/global/networks/<name>"

# Why a subnetwork value is refused.
comptime _SUBNETWORK_FORM = "must be regions/<region>/subnetworks/<name> or projects/<project>/regions/<region>/subnetworks/<name>"

# Why an image value is refused.
comptime _IMAGE_FORM = "must be projects/<project>/global/images/<image> or projects/<project>/global/images/family/<family>"


@fieldwise_init
struct Refused(Copyable, Movable, Writable):
    """A table that `build` refused: the field at fault, relative to the
    provider table, and why. The reason holds nothing the table said except
    what it names."""

    # The field at fault, such as `project` or `images.x86_64`.
    var field: String
    # What is wrong with it.
    var reason: String

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<field>: <reason>`."""
        writer.write(self.field, ": ", self.reason)


struct Context[K: Clock & Copyable](Movable):
    """What the pool decides and the service supplies besides the table."""

    # The scheduler's id, which marks everything the provider launches.
    var scheduler: SchedulerId
    # The most machines the provider holds: the pool's `max_instances`, as its
    # own backstop (a number below one is one).
    var max_machines: Int
    # Whether the pool's `launch` is `live`.
    var live: Bool
    # The provider's monotonic clock.
    var clock: Self.K
    # Where the provider says what it passes over.
    var log: GceLog

    def __init__(
        out self, *, var scheduler: SchedulerId, max_machines: Int, live: Bool, var clock: Self.K, var log: GceLog
    ):
        self.scheduler = scheduler^
        self.max_machines = max_machines
        self.live = live
        self.clock = clock^
        self.log = log^


struct Built[K: Clock & Copyable, A: GceApi](Movable):
    """A provider built from a table."""

    # The provider.
    var provider: GceProvider[Self.A, Self.K, GoogleIdentityVerifier]

    def __init__(out self, var provider: GceProvider[Self.A, Self.K, GoogleIdentityVerifier]):
        self.provider = provider^


struct _Parsed(Movable):
    """What the table says, checked."""

    var settings: GceCatalogSettings
    var config: GceConfig

    def __init__(out self, var settings: GceCatalogSettings, var config: GceConfig):
        self.settings = settings^
        self.config = config^


def _member(table: TomlValue, field: String) -> TomlValue:
    """The member `field` of the table `table`, which holds it."""
    var item = TomlValue(TomlKind.TABLE)
    try:
        item = table.get(field).copy()
    except:
        pass
    return item^


def _element(items: TomlValue, index: Int) -> TomlValue:
    """The element `index` of the array `items`, which holds it."""
    var item = TomlValue(TomlKind.TABLE)
    try:
        item = items.at(index).copy()
    except:
        pass
    return item^


def _text(value: TomlValue) -> String:
    """The text of the string `value`."""
    var text = String()
    try:
        text = value.as_string()
    except:
        pass
    return text^


def _keys(table: TomlValue) -> List[String]:
    """The keys of `table`, in order."""
    var keys = List[String]()
    try:
        keys = table.keys()
    except:
        pass
    var sorted = List[String]()
    for key in keys:
        var at = 0
        while at < len(sorted) and sorted[at] < key:
            at += 1
        sorted.insert(at, key.copy())
    return sorted^


def _known_fields() -> List[String]:
    return ["project", "zones", "purchase", "network", "subnetwork", "images", "allowed_machine_types"]


def _purchase_of(purchase: Optional[List[String]]) -> List[String]:
    """The provisioning models of the table: its `purchase`, else
    `["on-demand"]`."""
    if purchase:
        return purchase.value().copy()
    var out = List[String]()
    out.append("on-demand")
    return out^


def _string(table: TomlValue, field: String) raises Refused -> Optional[String]:
    """A string field, if the table has it."""
    if not table.has(field):
        return None
    var value = _member(table, field)
    if value.kind() != TomlKind.STRING:
        raise Refused(field, "must be a string")
    return Optional[String](_text(value))


def _required(table: TomlValue, field: String) raises Refused -> String:
    """A string field the table must have."""
    var found = _string(table, field)
    if not found:
        raise Refused(field, "required")
    return found.take()


def _strings(table: TomlValue, field: String) raises Refused -> Optional[List[String]]:
    """An array of strings, if the table has the field."""
    if not table.has(field):
        return None
    var items = _member(table, field)
    if items.kind() != TomlKind.ARRAY:
        raise Refused(field, "must be an array of strings")
    var out = List[String]()
    for index in range(len(items)):
        var item = _element(items, index)
        if item.kind() != TomlKind.STRING:
            raise Refused(field, "must be an array of strings")
        out.append(_text(item))
    return Optional[List[String]](out^)


def _image(field: String, value: TomlValue) raises Refused -> ImagePath:
    """The image path `value`, named `field` in a refusal."""
    if value.kind() != TomlKind.STRING:
        raise Refused(field, "must be a string")
    var path = ImagePath.new(_text(value))
    if not path:
        raise Refused(field, _IMAGE_FORM)
    return path.take()


def _images(table: TomlValue) raises Refused -> Images:
    """The images of the `images` table: one per architecture, `aarch64` read
    as `arm64`."""
    if not table.has("images"):
        raise Refused("images", "required")
    var rows = _member(table, "images")
    if rows.kind() != TomlKind.TABLE:
        raise Refused("images", "must be a table from architecture to image")
    if rows.has("aarch64") and rows.has("arm64"):
        raise Refused("images.aarch64", "arm64 is given twice")
    var arm64 = Optional[ImagePath]()
    var x86_64 = Optional[ImagePath]()
    for key in _keys(rows):
        var field = "images." + key
        if key == "arm64" or key == "aarch64":
            arm64 = Optional[ImagePath](_image(field, _member(rows, key)))
        elif key == "x86_64":
            x86_64 = Optional[ImagePath](_image(field, _member(rows, key)))
        else:
            raise Refused(field, "unknown architecture; known: arm64, aarch64, x86_64")
    try:
        return Images.new(arm64^, x86_64^)
    except:
        raise Refused("images", "must name an image for arm64 or x86_64")


def _after_project(text: String) -> Optional[String]:
    """The text after an optional `projects/<project>/` at the start of
    `text`, when what comes before it (if anything) is a project."""
    if not text.startswith("projects/"):
        return Optional[String](text)
    var rest = String(text[byte=9:])
    var slash = rest.find("/").or_else(-1)
    if slash < 0:
        return None
    try:
        _ = Project.new(String(rest[byte=:slash]))
    except:
        return None
    return Optional[String](String(rest[byte = slash + 1 :]))


def _network(text: String) raises Refused -> String:
    """The network `text`, as the insert names it."""
    var rest = _after_project(text)
    if rest and rest.value().startswith("global/networks/"):
        if is_resource_name(String(rest.value()[byte=16:])):
            return text
    raise Refused("network", _NETWORK_FORM)


def _subnetwork(text: String, zones: List[Zone]) raises Refused -> String:
    """The subnetwork `text`, as the insert names it; every zone of `zones`
    must be in its region."""
    var rest = _after_project(text)
    if not rest or not rest.value().startswith("regions/"):
        raise Refused("subnetwork", _SUBNETWORK_FORM)
    var tail = String(rest.value()[byte=8:])
    var at = tail.find("/subnetworks/").or_else(-1)
    if at < 0:
        raise Refused("subnetwork", _SUBNETWORK_FORM)
    var region = String(tail[byte=:at])
    if not is_resource_name(region) or not is_resource_name(String(tail[byte = at + 13 :])):
        raise Refused("subnetwork", _SUBNETWORK_FORM)
    for zone in zones:
        if zone.region().as_str() != region:
            raise Refused(
                "subnetwork",
                String("is in the region ", debug_quoted(region), ", and the zone ", debug_quoted(zone.as_str()), " is not"),
            )
    return text


def _settings_refusal(error: SettingsError) -> Refused:
    """The refusal of a catalog setting: the error's text starts with the key
    it names."""
    var text = String(error)
    var at = text.find(": ").or_else(-1)
    if at < 0:
        return Refused(String(), String())
    return Refused(String(text[byte=:at]), String(text[byte = at + 2 :]))


def _parse[K: Clock & Copyable](table: TomlValue, ctx: Context[K]) raises Refused -> _Parsed:
    """Checks the table and the context, and makes the settings of the
    catalog and the configuration of the provider from them."""
    if ctx.max_machines < 1:
        raise Refused("max_machines", "must be at least 1")
    var known = _known_fields()
    for key in _keys(table):
        var is_known = False
        for each in known:
            if each == key:
                is_known = True
        if not is_known:
            raise Refused(key, "unknown field; known: " + String(_KNOWN))
    var project = _required(table, "project")
    var zones = _strings(table, "zones")
    if not zones:
        raise Refused("zones", "required")
    var purchase = _strings(table, "purchase")
    var allowed = _strings(table, "allowed_machine_types")
    var settings: GceCatalogSettings
    try:
        settings = GceCatalogSettings.new(
            project,
            zones.value(),
            _purchase_of(purchase),
            allowed.copy(),
        )
    except error:
        raise _settings_refusal(error)
    var network = _network(_required(table, "network"))
    var subnetwork = _subnetwork(_required(table, "subnetwork"), settings.zones())
    var images = _images(table)
    var config = GceConfig.new(
        ctx.scheduler.copy(),
        settings.project(),
        images^,
        NetworkInterface(network=network^, subnetwork=subnetwork^),
        ctx.max_machines,
    )
    if allowed:
        var names = List[MachineTypeName]()
        for name in allowed.value():
            names.append(MachineTypeName(name))
        config = config.allowed(names^)
    if ctx.live:
        config = config.enable().live()
    return _Parsed(settings^, config^)


def _assemble[
    A: GceApi, K: Clock & Copyable
](parsed: _Parsed, ctx: Context[K], var api: A) -> Built[K, A]:
    """The provider of `parsed` over `api`."""
    return Built[K, A](
        GceProvider[A, K, GoogleIdentityVerifier].new(
            api^,
            ctx.clock.copy(),
            parsed.settings.copy(),
            parsed.config.copy(),
            GoogleIdentityVerifier.new(),
            ctx.log.copy(),
        )
    )


def build_over[
    A: GceApi, K: Clock & Copyable
](table: TomlValue, ctx: Context[K], var api: A) raises Refused -> Built[K, A]:
    """The provider `table` describes, over `api` instead of the cloud's
    client. It checks the same rules as `build` and reads no credential; tests
    give it the in-memory project.

    Raises `Refused` as `build` does, but for the credential."""
    return _assemble(_parse(table, ctx), ctx, api^)


def build_with[
    E: EnvSource, F: FileSource, K: Clock & Copyable
](table: TomlValue, ctx: Context[K], mut env: E, mut files: F) raises Refused -> Built[K, HttpGce]:
    """`build` with the credential read through `env` and `files`, once, after
    the table has been checked."""
    var parsed = _parse(table, ctx)
    var credentials: Credentials
    try:
        credentials = Credentials.from_sources(env, files)
    except error:
        raise Refused(String(KEY_FILE_VARIABLE), String(error))
    var api: HttpGce
    try:
        api = HttpGce.new(credentials, Endpoints.google(), API_TIMEOUT_MS, TokenTime.system())
    except error:
        raise Refused("client", String(error))
    return _assemble(parsed, ctx, api^)


def build[K: Clock & Copyable](table: TomlValue, ctx: Context[K]) raises Refused -> Built[K, HttpGce]:
    """The provider `table` describes, over the HTTPS client of the cloud,
    which reads the application-default credentials once here
    (`Credentials.standard`).

    Raises `Refused` naming the field when the table has a field it does not
    know, lacks a required one, has a field of the wrong type or a value that
    breaks a rule of the file header; and naming `GOOGLE_APPLICATION_CREDENTIALS`
    when that variable names a key file that cannot be read as a service-account
    key."""
    var env = ProcessEnv()
    var files = ProcessFiles()
    return build_with(table, ctx, env, files)
