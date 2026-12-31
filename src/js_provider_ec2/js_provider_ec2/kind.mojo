# =============================================================================
# kind.mojo: the `ec2` kind of a service's table of provider kinds: a pool whose
# machines are AWS EC2 instances.
#
# The port of `kind.rs` of the Rust crate js-provider-ec2. A pool of this kind
# is written in the service's configuration file as
#
#     provider = { kind = "ec2", region = "us-east-2",
#                  images = { x86_64 = "ami-0123456789abcdef0" },
#                  allowed_instance_types = ["m7i.large"] }
#
# `build` and `build_over` read the table the service hands it (everything but `kind`) and
# the facts the pool decides, checks every rule that needs no network and returns
# the `Ec2Provider` over the client it is given. There is no credential key: the
# client signs with the provider-standard variables or the machine's instance
# role, never with anything the table holds.
#
# The keys, each refusal naming the field relative to the provider table:
#   - `region` (required): the region code the provider launches into;
#   - `images` (required): a table from architecture to machine image id. The
#     keys are `arm64` (or its alias `aarch64`, which is read as `arm64`; naming
#     both is refused) and `x86_64`, at least one of them, and each value is
#     `ami-` and 8 to 17 lower-case hexadecimal digits. An architecture with no
#     image is one the provider does not launch;
#   - `purchase` (optional): the purchase options in order, from `on-demand`,
#     `spot` and `capacity-block`. When absent it is `["on-demand"]`;
#   - `allowed_instance_types` (optional): the instance types the pool may launch
#     and, in the catalog, offer. When absent the catalog lists the types with a
#     GPU and the provider launches any type it is offered;
#   - `capacity_block_hours` (optional): the length of the Capacity Blocks the
#     catalog offers, required when `purchase` lists `capacity-block`.
#
# The pool's `launch` setting decides the second lock the provider has: `live`
# builds it enabled and live, anything else builds it disabled and in dry-run
# mode, so a scaler that ignored `launch` still could not launch from it.
# =============================================================================

from clock import Clock
from toml import TomlKind, TomlValue

from js_elastic import SchedulerId

from .api import Ec2Api
from .catalog import Ec2CatalogSettings
from .config import Ec2Config, Images
from .credential import Credentials
from .error import SettingsError
from .http_api import RealEc2, connect
from .identity import AwsIdentityVerifier
from .launch import ImageId
from .model import InstanceType
from .provider import Ec2Provider

comptime API_TIMEOUT_NS: UInt64 = 30_000_000_000
"""How long one call to the cloud may take, connect and TLS included, in
nanoseconds."""

comptime _KNOWN: StaticString = "region, purchase, images, allowed_instance_types, capacity_block_hours"
comptime _DEFAULT_PURCHASE: StaticString = "on-demand"
comptime _IMAGE_RULE: StaticString = "must be ami- followed by 8 to 17 lower-case hexadecimal digits"


@fieldwise_init
struct Refused(Copyable, Movable, Equatable, Writable):
    """A table that `build_over` refused: the field at fault, relative to the
    provider table, and why. The reason holds nothing the table said except what
    it names."""

    # The field at fault, such as `region` or `images.x86_64`.
    var field: String
    # What is wrong with it.
    var reason: String

    def __eq__(self, other: Self) -> Bool:
        return self.field == other.field and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<field>: <reason>`."""
        writer.write(self.field, ": ", self.reason)


struct Context[K: Clock & Copyable](Copyable, Movable):
    """What the pool decides and the service supplies besides the table."""

    # The scheduler's id, which marks everything the provider launches.
    var scheduler: SchedulerId
    # The most machines the provider holds: the pool's `max_instances`, as its
    # own backstop. Above zero.
    var max_machines: Int
    # Whether the pool's `launch` is `live`.
    var live: Bool
    # The provider's monotonic clock.
    var clock: Self.K

    def __init__(out self, *, var scheduler: SchedulerId, max_machines: Int, live: Bool, var clock: Self.K):
        self.scheduler = scheduler^
        self.max_machines = max_machines
        self.live = live
        self.clock = clock^


struct Built[A: Ec2Api, K: Clock](Movable):
    """A provider built from a table."""

    # The provider.
    var provider: Ec2Provider[Self.A, Self.K, AwsIdentityVerifier]

    def __init__(out self, var provider: Ec2Provider[Self.A, Self.K, AwsIdentityVerifier]):
        self.provider = provider^


struct _Parsed(Movable):
    """What the table says, checked."""

    var settings: Ec2CatalogSettings
    var config: Ec2Config

    def __init__(out self, var settings: Ec2CatalogSettings, var config: Ec2Config):
        self.settings = settings^
        self.config = config^


def _sorted(var keys: List[String]) -> List[String]:
    """`keys` in ascending order."""
    for i in range(1, len(keys)):
        var j = i
        while j > 0 and keys[j] < keys[j - 1]:
            var low = keys[j].copy()
            keys[j] = keys[j - 1].copy()
            keys[j - 1] = low^
            j -= 1
    return keys^


def _keys(table: TomlValue) -> List[String]:
    """The keys of the table `table`, in ascending order."""
    try:
        return _sorted(table.keys())
    except:
        return List[String]()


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


def _string(table: TomlValue, field: String) raises Refused -> Optional[String]:
    """A string field, if the table has it."""
    if not table.has(field):
        return None
    var value = _member(table, field)
    if value.kind() != TomlKind.STRING:
        raise Refused(field, "must be a string")
    return Optional[String](_text(value))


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


def _block_hours(table: TomlValue) raises Refused -> Optional[UInt32]:
    """The length of the Capacity Blocks, if the table gives one."""
    if not table.has("capacity_block_hours"):
        return None
    var value = _member(table, "capacity_block_hours")
    var hours = Int64(-1)
    if value.kind() == TomlKind.INTEGER:
        try:
            hours = value.as_int()
        except:
            pass
    if hours < 0 or hours > Int64(UInt32.MAX):
        raise Refused("capacity_block_hours", "must be a whole number of hours")
    return Optional[UInt32](UInt32(hours))


def _image(field: String, value: TomlValue) raises Refused -> ImageId:
    """The image id `value`, named `field` in a refusal."""
    if value.kind() != TomlKind.STRING:
        raise Refused(field, "must be a string")
    var image = ImageId.new(_text(value))
    if not image:
        raise Refused(field, String(_IMAGE_RULE))
    return image.value()


def _images(table: TomlValue) raises Refused -> Images:
    """The images of the `images` table: one per architecture, `aarch64` read
    as `arm64`."""
    if not table.has("images"):
        raise Refused("images", "required")
    var rows = _member(table, "images")
    if rows.kind() != TomlKind.TABLE:
        raise Refused("images", "must be a table from architecture to image id")
    if rows.has("aarch64") and rows.has("arm64"):
        raise Refused("images.aarch64", "arm64 is given twice")
    var arm64 = Optional[ImageId]()
    var x86_64 = Optional[ImageId]()
    for key in _keys(rows):
        var field = "images." + key
        var value = _member(rows, key)
        if key == "arm64" or key == "aarch64":
            arm64 = Optional[ImageId](_image(field, value))
        elif key == "x86_64":
            x86_64 = Optional[ImageId](_image(field, value))
        else:
            raise Refused(field, "unknown architecture; known: arm64, aarch64, x86_64")
    try:
        return Images.new(arm64^, x86_64^)
    except:
        raise Refused("images", "must name an image for arm64 or x86_64")


def _settings_refusal(error: SettingsError) -> Refused:
    """The refusal of a catalog setting: the error's text starts with the key it
    names."""
    var text = String(error)
    var at = text.find(": ").or_else(-1)
    if at < 0:
        return Refused(String(), String())
    return Refused(String(text[byte=:at]), String(text[byte = at + 2 :]))


def _parse[K: Clock & Copyable](table: TomlValue, ctx: Context[K]) raises Refused -> _Parsed:
    """Checks the table and the context, and makes the settings of the catalog
    and the configuration of the provider from them. A context that allows no
    machine (`max_machines` below one) is refused naming `max_machines`."""
    if ctx.max_machines < 1:
        raise Refused("max_machines", "must be at least one")
    var known: List[String] = ["region", "purchase", "images", "allowed_instance_types", "capacity_block_hours"]
    for key in _keys(table):
        var is_known = False
        for each in known:
            if each == key:
                is_known = True
        if not is_known:
            raise Refused(key, "unknown field; known: " + String(_KNOWN))
    var region = _string(table, "region")
    if not region:
        raise Refused("region", "required")
    var images = _images(table)
    var purchase = _strings(table, "purchase")
    if not purchase:
        var default: List[String] = [String(_DEFAULT_PURCHASE)]
        purchase = Optional[List[String]](default^)
    var allowed = _strings(table, "allowed_instance_types")
    var hours = _block_hours(table)
    var settings: Ec2CatalogSettings
    try:
        settings = Ec2CatalogSettings.new(region.value(), purchase.value(), allowed, hours)
    except why:
        raise _settings_refusal(why)
    var config = Ec2Config.new(ctx.scheduler.copy(), settings.region(), images^, ctx.max_machines)
    if allowed:
        var types = List[InstanceType]()
        for name in allowed.value():
            types.append(InstanceType(name))
        config = config.with_allowed(types)
    if ctx.live:
        config = config.enable().live()
    return _Parsed(settings^, config^)


def build_over[
    A: Ec2Api, K: Clock & Copyable
](table: TomlValue, ctx: Context[K], var api: A) raises Refused -> Built[A, K]:
    """The provider `table` describes, over `api`. Raises `Refused` naming the
    field when the table has a field it does not know, lacks `region` or
    `images`, has a field of the wrong type or a value that breaks a rule of the
    module documentation, or whose context has `max_machines` below one."""
    var parsed = _parse(table, ctx)
    return Built[A, K](
        Ec2Provider[A, K, AwsIdentityVerifier](
            api^, ctx.clock.copy(), parsed.settings.copy(), parsed.config.copy(), AwsIdentityVerifier.new()
        )
    )


def build[K: Clock & Copyable](table: TomlValue, ctx: Context[K]) raises Refused -> Built[RealEc2, K]:
    """The provider `table` describes over the cloud's own client (signed HTTPS
    requests, the credential of `Credentials.standard()`, which reads no secret
    here; one call may take `API_TIMEOUT_NS`). It checks the same rules as
    `build_over` before it makes any client. Raises `Refused` as `build_over`
    does, and naming `endpoint` when the client cannot be made."""
    var parsed = _parse(table, ctx)
    var api: RealEc2
    try:
        api = connect(parsed.settings.region(), Credentials.standard(), Optional[String](), API_TIMEOUT_NS)
    except why:
        raise _settings_refusal(why)
    return Built[RealEc2, K](
        Ec2Provider[RealEc2, K, AwsIdentityVerifier](
            api^, ctx.clock.copy(), parsed.settings.copy(), parsed.config.copy(), AwsIdentityVerifier.new()
        )
    )
