# =============================================================================
# validate.mojo: `BundleConfig.validate`: every rule of format section 1.3
# that the types leave. The port of crates/js-bundle/src/validate.rs; the
# public limits are in `limits.mojo`. The first failing field wins, in the
# order of Rust's `validate`: schema, os, architecture, name, version, the
# layers, the environment, the entrypoints, the writable trees, the reads, the
# Xcode components and the tool.
# =============================================================================

from .config import BundleConfig, EnvOp, Layer
from .env import check_env_name
from .error import ConfigError, Defect, EnvNameError
from .limits import (
    MAX_ENTRIES,
    MAX_ENV_RULES,
    MAX_LAYERS,
    MAX_TOTAL_BYTES,
    MAX_VALUES_PER_RULE,
)
from .names import DiffId, TreeName
from .template import Segment, Template

# The most entrypoints a config has.
comptime MAX_ENTRYPOINTS: Int = 64
comptime _SCHEMA: UInt32 = 1
comptime _MAX_NAME: Int = 64
comptime _MAX_LICENSE: Int = 256
comptime _MAX_URL: Int = 2048
comptime _MAX_TOOL: Int = 128


def _bad(field: String, defect: Defect) -> ConfigError:
    return ConfigError.invalid(field, defect)


def _non_empty(field: String, text: String, max: Int) raises ConfigError:
    var size = text.byte_length()
    if size == 0:
        raise _bad(field, Defect.empty())
    if size > max:
        raise _bad(field, Defect.too_long(max))


def _exactly(field: String, text: String, want: String) raises ConfigError:
    if text != want:
        raise _bad(field, Defect.unsupported(want))


def _is_lower(b: UInt8) -> Bool:
    return b >= UInt8(ord("a")) and b <= UInt8(ord("z"))


def _is_upper(b: UInt8) -> Bool:
    return b >= UInt8(ord("A")) and b <= UInt8(ord("Z"))


def _is_digit(b: UInt8) -> Bool:
    return b >= UInt8(ord("0")) and b <= UInt8(ord("9"))


def _lower_ident_ok(text: String) -> Bool:
    """`[a-z0-9][a-z0-9._-]*`."""
    var bytes = text.as_bytes()
    if len(bytes) == 0 or not (_is_lower(bytes[0]) or _is_digit(bytes[0])):
        return False
    for i in range(1, len(bytes)):
        var b = bytes[i]
        if not (
            _is_lower(b) or _is_digit(b) or b == UInt8(ord(".")) or b == UInt8(ord("_")) or b == UInt8(ord("-"))
        ):
            return False
    return True


def _mixed_ident_ok(text: String) -> Bool:
    """`[A-Za-z0-9][A-Za-z0-9._+-]*`."""
    var bytes = text.as_bytes()
    if len(bytes) == 0 or not (_is_lower(bytes[0]) or _is_upper(bytes[0]) or _is_digit(bytes[0])):
        return False
    for i in range(1, len(bytes)):
        var b = bytes[i]
        if not (
            _is_lower(b)
            or _is_upper(b)
            or _is_digit(b)
            or b == UInt8(ord("."))
            or b == UInt8(ord("_"))
            or b == UInt8(ord("+"))
            or b == UInt8(ord("-"))
        ):
            return False
    return True


def _ident(field: String, text: String, lower: Bool, want: String) raises ConfigError:
    _non_empty(field, text, _MAX_NAME)
    var ok = _lower_ident_ok(text) if lower else _mixed_ident_ok(text)
    if not ok:
        raise _bad(field, Defect.malformed(want))


def _is_spdx_byte(b: UInt8) -> Bool:
    return (
        _is_lower(b)
        or _is_upper(b)
        or _is_digit(b)
        or b == UInt8(ord(" "))
        or b == UInt8(ord("."))
        or b == UInt8(ord("-"))
        or b == UInt8(ord("+"))
        or b == UInt8(ord("("))
        or b == UInt8(ord(")"))
    )


def _check_layer(index: Int, layer: Layer) raises ConfigError:
    var prefix = String("layers[", index, "].")
    if layer.uncompressed_bytes == 0:
        raise _bad(prefix + "uncompressed_bytes", Defect.zero())
    if layer.uncompressed_bytes > MAX_TOTAL_BYTES:
        raise _bad(prefix + "uncompressed_bytes", Defect.over_limit(MAX_TOTAL_BYTES))
    if layer.entries == 0:
        raise _bad(prefix + "entries", Defect.zero())
    if layer.entries > MAX_ENTRIES:
        raise _bad(prefix + "entries", Defect.over_limit(MAX_ENTRIES))
    _non_empty(prefix + "license", layer.license, _MAX_LICENSE)
    for b in layer.license.as_bytes():
        if not _is_spdx_byte(b):
            raise _bad(prefix + "license", Defect.malformed("an SPDX expression"))
    _non_empty(prefix + "source_url", layer.source_url, _MAX_URL)
    var url_ok = layer.source_url.startswith("https://")
    for b in layer.source_url.as_bytes():
        if b < UInt8(0x21) or b > UInt8(0x7E):
            url_ok = False
            break
    if not url_ok:
        raise _bad(
            prefix + "source_url", Defect.malformed("an https URL without spaces or control characters")
        )


def _has_tree(trees: List[TreeName], tree: TreeName) -> Bool:
    for i in range(len(trees)):
        if trees[i] == tree:
            return True
    return False


def _check_layers(config: BundleConfig) raises ConfigError -> List[TreeName]:
    var count = len(config.layers)
    if count == 0:
        raise _bad("layers", Defect.empty())
    if count > MAX_LAYERS:
        raise _bad("layers", Defect.too_many(MAX_LAYERS))
    var trees = List[TreeName]()
    var diffs = List[DiffId]()
    var total = UInt64(0)
    for index in range(count):
        ref layer = config.layers[index]
        if _has_tree(trees, layer.tree):
            raise _bad(String("layers[", index, "].tree"), Defect.duplicate())
        trees.append(layer.tree.copy())
        for k in range(len(diffs)):
            if diffs[k] == layer.diff_id:
                raise _bad(String("layers[", index, "].diff_id"), Defect.duplicate())
        diffs.append(layer.diff_id.copy())
        _check_layer(index, layer)
        if layer.uncompressed_bytes > UInt64(0xFFFFFFFFFFFFFFFF) - total:
            total = UInt64(0xFFFFFFFFFFFFFFFF)
        else:
            total += layer.uncompressed_bytes
        if total > MAX_TOTAL_BYTES:
            raise _bad("layers", Defect.over_limit(MAX_TOTAL_BYTES))
    return trees^


def _declared(field: String, template: Template, trees: List[TreeName]) raises ConfigError:
    var named = template.trees()
    for i in range(len(named)):
        if not _has_tree(trees, named[i]):
            raise _bad(field, Defect.undeclared(named[i].as_str()))


def _check_env(config: BundleConfig, trees: List[TreeName]) raises ConfigError:
    if len(config.env) > MAX_ENV_RULES:
        raise _bad("env", Defect.too_many(MAX_ENV_RULES))
    var names = List[String]()
    for index in range(len(config.env)):
        ref rule = config.env[index]
        var at = String("env[", index, "]")
        var why = Optional[EnvNameError](None)
        try:
            check_env_name(rule.name)
        except e:
            why = Optional[EnvNameError](e.copy())
        if why:
            raise _bad(at + ".name", Defect.env_name(why.value()))
        for k in range(len(names)):
            if names[k] == rule.name:
                raise _bad(at + ".name", Defect.duplicate())
        names.append(rule.name)
        var joined = rule.op == EnvOp.Prepend or rule.op == EnvOp.Append
        var count = len(rule.values)
        var arity_ok = (count >= 1 and count <= MAX_VALUES_PER_RULE) if joined else (count == 1)
        if not arity_ok:
            raise _bad(at + ".values", Defect.arity())
        for position in range(count):
            var field = String(at, ".values[", position, "]")
            _declared(field, rule.values[position], trees)
            var colon = False
            var segments = rule.values[position].segments()
            for s in range(len(segments)):
                if segments[s].kind == Segment.LIT and ":" in segments[s].text:
                    colon = True
            if joined and colon:
                raise _bad(field, Defect.malformed("free of ':' (the values are joined with it)"))


def _check_entrypoints(config: BundleConfig, trees: List[TreeName]) raises ConfigError:
    if len(config.entrypoints) > MAX_ENTRYPOINTS:
        raise _bad("entrypoints", Defect.too_many(MAX_ENTRYPOINTS))
    for index in range(len(config.entrypoints)):
        ref entry = config.entrypoints[index]
        var field = "entrypoints." + entry.name
        _ident(field, entry.name, False, "a name of letters, digits and . _ - +")
        field = field + ".path"
        var segments = entry.path.segments()
        if len(segments) == 2 and segments[0].kind == Segment.TREE and segments[1].kind == Segment.LIT:
            if not _has_tree(trees, segments[0].name):
                raise _bad(field, Defect.undeclared(segments[0].name.as_str()))
        else:
            raise _bad(field, Defect.malformed("${tree:NAME}/path below a tree"))


def validate_config(config: BundleConfig) raises ConfigError:
    """Checks every rule of format section 1.3 that the types of `config`
    leave. Raises the `ConfigError` of the first field that fails."""
    if config.schema != _SCHEMA:
        raise _bad("schema", Defect.unsupported("1"))
    _exactly("os", config.os, "darwin")
    _exactly("architecture", config.architecture, "arm64")
    _ident("name", config.name, True, "lowercase letters, digits and . _ -")
    _ident("version", config.version, False, "letters, digits and . _ - +")
    var trees = _check_layers(config)
    _check_env(config, trees)
    _check_entrypoints(config, trees)
    for index in range(len(config.writable_trees)):
        if not _has_tree(trees, config.writable_trees[index]):
            raise _bad(
                String("writable_trees[", index, "]"), Defect.undeclared(config.writable_trees[index].as_str())
            )
    for i in range(len(config.writable_trees)):
        for k in range(i):
            if config.writable_trees[k] == config.writable_trees[i]:
                raise _bad("writable_trees", Defect.duplicate())
    for i in range(len(config.seatbelt.reads)):
        for k in range(i):
            if config.seatbelt.reads[k] == config.seatbelt.reads[i]:
                raise _bad("seatbelt.reads", Defect.duplicate())
    if config.xcode:
        ref components = config.xcode.value().components
        for i in range(len(components)):
            for k in range(i):
                if components[k] == components[i]:
                    raise _bad("xcode.components", Defect.duplicate())
    _non_empty("built.tool", config.built.tool, _MAX_TOOL)
    for b in config.built.tool.as_bytes():
        if b < UInt8(0x20) or b > UInt8(0x7E):
            raise _bad("built.tool", Defect.malformed("printable ASCII"))
