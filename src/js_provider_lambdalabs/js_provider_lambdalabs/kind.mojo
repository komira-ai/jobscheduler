# =============================================================================
# kind.mojo: the `lambdalabs` kind of a service's table of provider kinds: a
# pool whose machines are Lambda Cloud GPU instances.
#
# The port of `kind.rs` of the Rust crate js-provider-lambdalabs. A pool of
# this kind is written in the service's configuration file as
#
#     provider = { kind = "lambdalabs", api_key_file = "/run/credentials/js/lambda-key",
#                  types = [{ name = "gpu_1x_a10" }] }
#
# with `regions`, `ssh_key` and `api_url` as optional keys. `build` reads the
# table the service hands it (everything but `kind`) and the facts the pool
# decides, checks every rule that needs no network and returns the provider
# with the facts the service needs of it offline (`Built`). It makes no network
# call: the client is built, not used.
#
# `types` is the allow list of instance types the pool may launch. The GPU
# facts of each type come from the catalog table (`catalog.mojo`); the pool
# floor is the fewest GPUs of any listed type and the one canonical model they
# share. A row may still carry `gpu` and `gpus`, as rows did before the facts
# moved into the package: they are accepted and ignored, and each such row
# gives one warning naming the row and its type (returned in `Built.warnings`
# and logged).
#
# The rules, each refusal naming the field relative to the provider table:
#   - a type's `name` is 1 to 64 lower case letters, digits or `_`, and no two
#     types have one name;
#   - a type's `name` is a type the catalog table knows (a listed type the table
#     does not know is refused: without its facts the pool has no floor);
#   - a pool has one GPU model, and a refusal names both models;
#   - `api_key_file` is read through the service's reader of secret files,
#     never directly, and holds one key.
#
# The pool's `launch` setting decides the second lock the provider has: `live`
# builds it enabled and live, anything else builds it disabled and in dry-run
# mode.
#
# This file is the one place that holds the production address of the API.
# =============================================================================

from clock import Clock
from toml import TomlKind, TomlValue

from js_elastic import SchedulerId
from js_types import Accelerator, Model

from . import catalog
from .api import LambdaApi
from .config import ElasticConfig
from .`guard` import warn
from .http_api import HttpApi
from .key import ApiKey
from .options import OptionRow, OptionTable, instance_type_name
from .provider import LambdaProvider

comptime DEFAULT_API_URL: StaticString = "https://cloud.lambdalabs.com"
"""The address of the API unless the configuration names another."""

comptime API_TIMEOUT_SECONDS: Int = 30
"""The most one call of the API may take, in seconds, from its start to its
whole answer."""

comptime _KNOWN: StaticString = "api_key_file, regions, types, ssh_key, api_url"
comptime _ROW_KNOWN: StaticString = "name, gpu, gpus"


@fieldwise_init
struct Refused(Copyable, Movable, Writable):
    """A table that `build` refused: the field at fault, relative to the
    provider table, and why. The reason holds nothing the table said except
    what it names, and no secret."""

    # The field at fault, such as `api_key_file` or `types[2].gpu`.
    var field: String
    # What is wrong with it.
    var reason: String

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<field>: <reason>`."""
        writer.write(self.field, ": ", self.reason)


def _refused(field: String, reason: String) -> Refused:
    return Refused(field, reason)


trait SecretFiles(Movable, Deinitable):
    """How `build` reads a secret file: the service's one reader, which refuses
    a file that anyone else can read."""

    def read(self, path: String) raises -> List[UInt8]:
        """The bytes of the file at `path`. Raises an `Error` whose text is
        the reason the file was refused: it names the path and never the
        content."""
        ...


struct Context[F: SecretFiles, C: Clock & Copyable](Movable):
    """What the pool decides and the service supplies besides the table."""

    # The scheduler's id, which marks everything the provider launches.
    var scheduler: SchedulerId
    # The most machines the provider holds: the pool's `max_instances`, as its
    # own backstop.
    var max_machines: Int
    # Whether the pool's `launch` is `live`.
    var live: Bool
    # The provider's monotonic clock.
    var clock: Self.C
    # How the key file is read.
    var files: Self.F

    def __init__(
        out self, *, var scheduler: SchedulerId, max_machines: Int, live: Bool, var clock: Self.C, var files: Self.F
    ):
        self.scheduler = scheduler^
        self.max_machines = max_machines
        self.live = live
        self.clock = clock^
        self.files = files^


struct Built[A: LambdaApi, C: Clock](Movable):
    """A provider and what the service learns of it offline."""

    # The provider.
    var provider: LambdaProvider[Self.A, Self.C]
    # The fewest GPUs of any type of the pool, from the catalog table.
    var gpus: UInt64
    # The canonical model of the pool's GPUs, from the catalog table.
    var gpu_class: Model
    # One warning for each `types` row that carries `gpu` or `gpus`.
    var warnings: List[String]

    def __init__(
        out self,
        var provider: LambdaProvider[Self.A, Self.C],
        gpus: UInt64,
        var gpu_class: Model,
        var warnings: List[String],
    ):
        self.provider = provider^
        self.gpus = gpus
        self.gpu_class = gpu_class^
        self.warnings = warnings^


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


def _unknown_key(table: TomlValue, known: List[String]) -> Optional[String]:
    """The least key of `table` that is not in `known`."""
    var keys = List[String]()
    try:
        keys = table.keys()
    except:
        pass
    var found = Optional[String]()
    for key in keys:
        var is_known = False
        for each in known:
            if each == key:
                is_known = True
        if is_known:
            continue
        if not found or key < found.value():
            found = Optional[String](key)
    return found^


def _string(table: TomlValue, field: String) raises Refused -> Optional[String]:
    """A string field, if the table has it."""
    if not table.has(field):
        return None
    var value = _member(table, field)
    if value.kind() != TomlKind.STRING:
        raise _refused(field, "must be a string")
    return Optional[String](_text(value))


def _row_string(at: String, row: TomlValue, field: String) raises Refused -> String:
    """A field of a row of `types`, named `at.field` in a refusal, that must be
    a string."""
    var named = at + "." + field
    if not row.has(field):
        raise _refused(named, "required")
    var value = _member(row, field)
    if value.kind() != TomlKind.STRING:
        raise _refused(named, "must be a string")
    return _text(value)


struct _TypeRow(Copyable, Movable):
    """One row of `types` with what the catalog table says of its type."""

    var name: String
    var gpus: UInt32
    var model: Model

    def __init__(out self, var name: String, gpus: UInt32, var model: Model):
        self.name = name^
        self.gpus = gpus
        self.model = model^


def _row_keys() -> List[String]:
    return ["name", "gpu", "gpus"]


def _top_keys() -> List[String]:
    return ["api_key_file", "regions", "types", "ssh_key", "api_url"]


def _type_row(at: String, value: TomlValue, earlier: List[_TypeRow]) raises Refused -> _TypeRow:
    """The row `value` of `types`, named `at`, after the `earlier` ones."""
    if value.kind() != TomlKind.TABLE:
        raise _refused(at, "must be a table with a name")
    var unknown = _unknown_key(value, _row_keys())
    if unknown:
        raise _refused(at + "." + unknown.value(), "unknown field; known: " + String(_ROW_KNOWN))
    var name = _row_string(at, value, "name")
    if not instance_type_name(name):
        raise _refused(at + ".name", "must be 1 to 64 lower case letters, digits or '_'")
    for each in earlier:
        if each.name == name:
            raise _refused(at + ".name", '"' + name + '" is listed twice')
    var known = catalog.entry(name)
    var accelerator = known.value().accelerator() if known else Optional[Accelerator]()
    if not accelerator:
        raise _refused(
            at + ".name",
            '"'
            + name
            + '" is not an instance type this release knows the GPUs of; the known types are listed in'
            " js-provider-lambdalabs",
        )
    var model = accelerator.value().model.copy()
    if len(earlier) > 0 and earlier[0].model.as_str() != model.as_str():
        raise _refused(
            at + ".name",
            'a pool has one gpu model; types[1] ("'
            + earlier[0].name
            + '") has "'
            + earlier[0].model.as_str()
            + '", "'
            + name
            + '" has "'
            + model.as_str()
            + '"',
        )
    return _TypeRow(name^, accelerator.value().count, model^)


struct _Types(Movable):
    """What the `types` rows say."""

    var rows: List[OptionRow]
    var gpus: UInt64
    var gpu_class: Model
    var warnings: List[String]

    def __init__(out self, var rows: List[OptionRow], gpus: UInt64, var gpu_class: Model, var warnings: List[String]):
        self.rows = rows^
        self.gpus = gpus
        self.gpu_class = gpu_class^
        self.warnings = warnings^


def _types(table: TomlValue, mut logged: List[String]) raises Refused -> _Types:
    """The rows of `types`, the fewest GPUs of any of them and their model,
    both from the catalog table. A row that carries `gpu` or `gpus` gives one
    warning, logged as soon as every row is accepted, before the config, the key
    file or the address can refuse the table."""
    if not table.has("types"):
        raise _refused("types", "required")
    var items = _member(table, "types")
    if items.kind() != TomlKind.ARRAY:
        raise _refused("types", "must be an array of tables")
    var rows = List[_TypeRow]()
    for index in range(len(items)):
        var row = _type_row("types[" + String(index + 1) + "]", _element(items, index), rows)
        rows.append(row^)
    if len(rows) == 0:
        raise _refused("types", "must list at least one type")
    var gpus = UInt64(rows[0].gpus)
    var options = List[OptionRow]()
    var warnings = List[String]()
    for index in range(len(rows)):
        if UInt64(rows[index].gpus) < gpus:
            gpus = UInt64(rows[index].gpus)
        options.append(OptionRow(rows[index].name))
        var value = _element(items, index)
        if value.has("gpu") or value.has("gpus"):
            warnings.append(
                "types["
                + String(index + 1)
                + "] ("
                + rows[index].name
                + "): gpu and gpus are ignored; the GPU facts of an instance type come from"
                " js-provider-lambdalabs, so remove them from the row"
            )
    for line in warnings:
        warn(line)
        logged.append(line)
    return _Types(options^, gpus, rows[0].model.copy(), warnings^)


def _regions(table: TomlValue) raises Refused -> Optional[List[String]]:
    """The regions the table limits the pool to, if it does."""
    if not table.has("regions"):
        return None
    var items = _member(table, "regions")
    if items.kind() != TomlKind.ARRAY:
        raise _refused("regions", "must be an array of strings")
    var names = List[String]()
    for index in range(len(items)):
        var item = _element(items, index)
        if item.kind() != TomlKind.STRING:
            raise _refused("regions", "must be an array of strings")
        names.append(_text(item))
    return Optional[List[String]](names^)


def _config[F: SecretFiles, C: Clock & Copyable](table: TomlValue, ctx: Context[F, C]) raises Refused -> ElasticConfig:
    """The provider's configuration: its scheduler and ssh key, regions, and
    the second lock of the pool's `launch`."""
    if ctx.max_machines < 1:
        raise _refused("max_instances", "max_machines must be above 0")
    var key = _string(table, "ssh_key")
    var settings = ElasticConfig(ctx.scheduler.copy(), None, ctx.max_machines)
    try:
        if key:
            settings = ElasticConfig.new(ctx.scheduler.copy(), key.value(), ctx.max_machines)
        else:
            settings = ElasticConfig.with_account_key(ctx.scheduler.copy(), ctx.max_machines)
    except why:
        raise _refused("ssh_key", String(why))
    var only = _regions(table)
    if only:
        try:
            settings = settings.regions(only.value())
        except why:
            raise _refused("regions", String(why))
    if ctx.live:
        settings = settings.enable().live()
    return settings^


def _read[F: SecretFiles, C: Clock & Copyable](ctx: Context[F, C], path: String) raises Refused -> List[UInt8]:
    """The bytes of the key file, read through the service's reader."""
    try:
        return ctx.files.read(path)
    except why:
        raise _refused("api_key_file", String(why))


def _key(path: String, bytes: List[UInt8]) raises Refused -> ApiKey:
    """The key the bytes of the file at `path` hold."""
    try:
        return ApiKey.parse(path, bytes)
    except why:
        raise _refused("api_key_file", String(why))


def _client(base: String, key: ApiKey) raises Refused -> HttpApi:
    """The client for the API at `base`: built, not used."""
    try:
        return HttpApi.connect(base, key, None, API_TIMEOUT_SECONDS * 1000)
    except why:
        raise _refused("api_url", String(why))


def build[
    F: SecretFiles, C: Clock & Copyable
](table: TomlValue, ctx: Context[F, C]) raises Refused -> Built[HttpApi, C]:
    """`build_logging` for a caller that does not want the log lines back."""
    var logged = List[String]()
    return build_logging(table, ctx, logged)


def build_logging[
    F: SecretFiles, C: Clock & Copyable
](table: TomlValue, ctx: Context[F, C], mut logged: List[String]) raises Refused -> Built[HttpApi, C]:
    """The provider `table` describes, with the facts the service needs of it
    offline.

    Raises `Refused` naming the field when the table has a field it does not
    know, lacks `api_key_file` or `types`, has a field of the wrong type or a
    value that breaks a rule of the header, names a key file the reader refuses
    or one that holds no key, or gives an `api_url` the client cannot use.

    Each warning is logged as soon as the `types` rows are accepted, so a
    table that is refused later (by the config, the key file or the address)
    has logged them; `logged` receives a copy of every line logged, in order,
    even when the call then raises."""
    var unknown = _unknown_key(table, _top_keys())
    if unknown:
        raise _refused(unknown.value(), "unknown field; known: " + String(_KNOWN))
    var file = _string(table, "api_key_file")
    if not file:
        raise _refused("api_key_file", "required")
    var found = _types(table, logged)
    var settings = _config(table, ctx)
    var path = file.value()
    var key = _key(path, _read(ctx, path))
    var url = _string(table, "api_url")
    var api = _client(url.value() if url else String(DEFAULT_API_URL), key)
    var provider = LambdaProvider[HttpApi, C].new(
        api^, ctx.clock.copy(), OptionTable.from_rows(found.rows.copy()), settings^
    )
    return Built[HttpApi, C](provider^, found.gpus, found.gpu_class.copy(), found.warnings.copy())
