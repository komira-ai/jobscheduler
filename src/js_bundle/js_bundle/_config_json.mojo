# =============================================================================
# _config_json.mojo: reading the config document from JSON and writing its
# canonical form. Internal to the package; `BundleConfig.parse` and
# `BundleConfig.to_canonical_json` are the entry points.
#
# Rust derives both with serde (`deny_unknown_fields`, `rename = "os.version"`,
# a visitor for the entrypoints map). komira's `json` has no struct
# deserializer, so the reader walks the parsed `JsonValue` by hand and keeps
# serde's refusals: an unknown field, a repeated field, a missing field, a
# value of the wrong type, an unknown variant, a name that is not a tree name,
# a diff id, a version or a placeholder string, a number that is not a `u32`
# or `u64`, and a repeated entrypoint name. The words of each refusal follow
# serde's (`unknown field`, `duplicate field`, `missing field`, `invalid type`,
# `invalid value`, `unknown variant`, `expected`, `EOF`), and every message is
# escaped and cut by `bounded_json_message`.
# =============================================================================

from json import (
    JSON_ARRAY,
    JSON_BOOL,
    JSON_NULL,
    JSON_NUMBER,
    JSON_OBJECT,
    JSON_STRING,
    JsonValue,
    parse_json_bytes,
    parse_uint64_text,
)

from ._debug import debug_quoted
from .config import (
    BundleConfig,
    Built,
    Entrypoint,
    EnvOp,
    EnvRule,
    Layer,
    NetworkLevel,
    ReadGrantKind,
    Seatbelt,
    XcodeComponent,
    XcodeNeed,
)
from .error import ConfigError, bounded_json_message
from .names import DiffId, TreeName
from .template import Template
from .version import DottedVersion


def _fail(message: String) -> ConfigError:
    return ConfigError.json(bounded_json_message(message))


def _what(v: JsonValue) -> String:
    """What `v` is, in serde's words."""
    if v.kind == JSON_NULL:
        return "null"
    if v.kind == JSON_BOOL:
        return String("boolean `", v.bool_val, "`").lower()
    if v.kind == JSON_NUMBER:
        if v.is_integral_number():
            return String("integer `", v.text, "`")
        return String("floating point `", v.text, "`")
    if v.kind == JSON_STRING:
        return "string " + debug_quoted(v.text)
    if v.kind == JSON_ARRAY:
        return "sequence"
    return "map"


def _wrong(v: JsonValue, expected: String) -> ConfigError:
    return _fail(String("invalid type: ", _what(v), ", expected ", expected))


def _text_of(v: JsonValue) raises ConfigError -> String:
    if v.kind != JSON_STRING:
        raise _wrong(v, "a string")
    return v.text


def _bool_of(v: JsonValue) raises ConfigError -> Bool:
    if v.kind != JSON_BOOL:
        raise _wrong(v, "a boolean")
    return v.bool_val


def _u64_of(v: JsonValue, name: String, max: UInt64) raises ConfigError -> UInt64:
    if v.kind != JSON_NUMBER or not v.is_integral_number():
        raise _wrong(v, name)
    var value = UInt64(0)
    var ok = True
    try:
        value = parse_uint64_text(v.text)
    except:
        ok = False
    if not ok or value > max:
        raise _fail(String("invalid value: integer `", v.text, "`, expected ", name))
    return value


def _array_of(v: JsonValue) raises ConfigError:
    if v.kind != JSON_ARRAY:
        raise _wrong(v, "a sequence")


def _quoted_list(names: List[String]) -> String:
    var out = String("")
    for i in range(len(names)):
        if i > 0:
            out += ", "
        out += "`" + names[i] + "`"
    return out^


def _object(v: JsonValue, fields: List[String]) raises ConfigError:
    """Checks that `v` is an object whose members are all in `fields`, each
    once."""
    if v.kind != JSON_OBJECT:
        raise _wrong(v, "struct")
    var seen = List[String]()
    for i in range(len(v.obj_keys)):
        var key = v.obj_keys[i]
        var known = False
        for f in fields:
            if f == key:
                known = True
        if not known:
            raise _fail(String("unknown field `", key, "`, expected one of ", _quoted_list(fields)))
        for s in seen:
            if s == key:
                raise _fail(String("duplicate field `", key, "`"))
        seen.append(key)


def _index(v: JsonValue, name: String) -> Int:
    """The position of the member `name`, or -1."""
    for i in range(len(v.obj_keys)):
        if v.obj_keys[i] == name:
            return i
    return -1


def _required(v: JsonValue, name: String) raises ConfigError -> Int:
    var at = _index(v, name)
    if at < 0:
        raise _fail(String("missing field `", name, "`"))
    return at


def _parsed(failure: String) -> ConfigError:
    return _fail(failure)


def _tree_name(v: JsonValue) raises ConfigError -> TreeName:
    var text = _text_of(v)
    var failure = String("")
    try:
        return TreeName.parse(text)
    except e:
        failure = String(e)
    raise _fail(failure)


def _diff_id(v: JsonValue) raises ConfigError -> DiffId:
    var text = _text_of(v)
    var failure = String("")
    try:
        return DiffId.parse(text)
    except e:
        failure = String(e)
    raise _fail(failure)


def _version(v: JsonValue) raises ConfigError -> DottedVersion:
    var text = _text_of(v)
    var failure = String("")
    try:
        return DottedVersion.parse(text)
    except e:
        failure = String(e)
    raise _fail(failure)


def _template(v: JsonValue) raises ConfigError -> Template:
    var text = _text_of(v)
    var failure = String("")
    try:
        return Template.parse(text)
    except e:
        failure = String(e)
    raise _fail(failure)


def _unknown_variant(text: String, names: List[String]) -> ConfigError:
    return _fail(String("unknown variant `", text, "`, expected one of ", _quoted_list(names)))


def _read_grant(v: JsonValue) raises ConfigError -> ReadGrantKind:
    var text = _text_of(v)
    var names = List[String]()
    for kind in ReadGrantKind.all():
        if kind.as_str() == text:
            return kind
        names.append(String(kind.as_str()))
    raise _unknown_variant(text, names)


def _component(v: JsonValue) raises ConfigError -> XcodeComponent:
    var text = _text_of(v)
    var names = List[String]()
    for kind in XcodeComponent.all():
        if kind.as_str() == text:
            return kind
        names.append(String(kind.as_str()))
    raise _unknown_variant(text, names)


def _level(v: JsonValue) raises ConfigError -> NetworkLevel:
    var text = _text_of(v)
    var names = List[String]()
    for kind in NetworkLevel.all():
        if kind.as_str() == text:
            return kind
        names.append(String(kind.as_str()))
    raise _unknown_variant(text, names)


def _op(v: JsonValue) raises ConfigError -> EnvOp:
    var text = _text_of(v)
    var names = List[String]()
    for kind in EnvOp.all():
        if kind.as_str() == text:
            return kind
        names.append(String(kind.as_str()))
    raise _unknown_variant(text, names)


def _read_layer(v: JsonValue) raises ConfigError -> Layer:
    _object(v, ["tree", "diff_id", "uncompressed_bytes", "entries", "license", "source_url"])
    var tree = _tree_name(v.children[_required(v, "tree")])
    var diff_id = _diff_id(v.children[_required(v, "diff_id")])
    var bytes = _u64_of(v.children[_required(v, "uncompressed_bytes")], "u64", UInt64(0xFFFFFFFFFFFFFFFF))
    var entries = _u64_of(v.children[_required(v, "entries")], "u64", UInt64(0xFFFFFFFFFFFFFFFF))
    var license = _text_of(v.children[_required(v, "license")])
    var source_url = _text_of(v.children[_required(v, "source_url")])
    return Layer(tree^, diff_id^, bytes, entries, license^, source_url^)


def _read_rule(v: JsonValue) raises ConfigError -> EnvRule:
    _object(v, ["name", "op", "values", "locked"])
    var name = _text_of(v.children[_required(v, "name")])
    var op = _op(v.children[_required(v, "op")])
    ref list = v.children[_required(v, "values")]
    _array_of(list)
    var values = List[Template]()
    for i in range(len(list.children)):
        values.append(_template(list.children[i]))
    var locked = _bool_of(v.children[_required(v, "locked")])
    return EnvRule(name^, op, values^, locked)


def _read_entrypoints(v: JsonValue) raises ConfigError -> List[Entrypoint]:
    if v.kind != JSON_OBJECT:
        raise _wrong(v, "a map of entrypoints")
    var out = List[Entrypoint]()
    for i in range(len(v.obj_keys)):
        var name = v.obj_keys[i]
        ref entry = v.children[i]
        _object(entry, ["path"])
        var path = _template(entry.children[_required(entry, "path")])
        for k in range(len(out)):
            if out[k].name == name:
                raise _fail(String("duplicate entrypoint `", name, "`"))
        out.append(Entrypoint(name, path^))
    # a BTreeMap iterates in key order
    for i in range(1, len(out)):
        var j = i
        while j > 0 and out[j].name < out[j - 1].name:
            var held = out[j].copy()
            out[j] = out[j - 1].copy()
            out[j - 1] = held^
            j -= 1
    return out^


def _read_seatbelt(v: JsonValue) raises ConfigError -> Seatbelt:
    _object(v, ["reads", "network_max"])
    ref list = v.children[_required(v, "reads")]
    _array_of(list)
    var reads = List[ReadGrantKind]()
    for i in range(len(list.children)):
        reads.append(_read_grant(list.children[i]))
    var level = _level(v.children[_required(v, "network_max")])
    return Seatbelt(reads^, level)


def _read_xcode(v: JsonValue) raises ConfigError -> XcodeNeed:
    _object(v, ["min", "components"])
    var min = _version(v.children[_required(v, "min")])
    ref list = v.children[_required(v, "components")]
    _array_of(list)
    var components = List[XcodeComponent]()
    for i in range(len(list.children)):
        components.append(_component(list.children[i]))
    return XcodeNeed(min, components^)


def _read_built(v: JsonValue) raises ConfigError -> Built:
    _object(v, ["deployment_target", "tool"])
    var target = _version(v.children[_required(v, "deployment_target")])
    var tool = _text_of(v.children[_required(v, "tool")])
    return Built(target, tool^)


def _number_after(text: String, marker: String) -> Int:
    """The decimal number that follows `marker` in `text`, or -1."""
    var bytes = text.as_bytes()
    var m = marker.as_bytes()
    var i = 0
    while i + len(m) <= len(bytes):
        var same = True
        for k in range(len(m)):
            if bytes[i + k] != m[k]:
                same = False
                break
        if same:
            var at = i + len(m)
            var value = 0
            var any = False
            while at < len(bytes) and bytes[at] >= UInt8(ord("0")) and bytes[at] <= UInt8(ord("9")):
                value = value * 10 + Int(bytes[at] - UInt8(ord("0")))
                any = True
                at += 1
            return value if any else -1
        i += 1
    return -1


def _reported_at_end(cause: String, bytes: Span[UInt8, _]) -> Bool:
    """Whether komira's parse error `cause` (`... at line L, byte column C`)
    is reported at the end of the document: a document that stops short."""
    var line = _number_after(cause, " at line ")
    var column = _number_after(cause, ", byte column ")
    var end_line = 1
    var end_column = 1
    for i in range(len(bytes)):
        if bytes[i] == 0x0A:
            end_line += 1
            end_column = 1
        else:
            end_column += 1
    return line == end_line and column == end_column


def _parse_document(bytes: Span[UInt8, _]) raises ConfigError -> JsonValue:
    """The JSON value of `bytes`, or the refusal that words komira's parse
    error the way serde does: `EOF` for a document that ends early and
    `expected` for any other."""
    var copy = List[UInt8](bytes)
    var failure = String("")
    try:
        return parse_json_bytes(copy)
    except e:
        failure = String(e)
    var cause = failure
    if cause.startswith("JsonError: "):
        var rest = String(cause[byte=11:])
        cause = rest
    if "end of input" in cause or "unterminated" in cause or _reported_at_end(cause, bytes):
        raise _fail("EOF while parsing a value: " + cause)
    raise _fail("expected a JSON document: " + cause)


def read_config(bytes: Span[UInt8, _]) raises ConfigError -> BundleConfig:
    """Reads the config document in `bytes` (not yet validated): the fields
    of `BundleConfig`, refusing what serde's `deny_unknown_fields` derive
    refuses."""
    var doc = _parse_document(bytes)
    _object(
        doc,
        [
            "schema",
            "os",
            "architecture",
            "os.version",
            "name",
            "version",
            "layers",
            "env",
            "system_path",
            "entrypoints",
            "writable_trees",
            "seatbelt",
            "xcode",
            "built",
        ],
    )
    var schema = _u64_of(doc.children[_required(doc, "schema")], "u32", UInt64(0xFFFFFFFF))
    var os = _text_of(doc.children[_required(doc, "os")])
    var architecture = _text_of(doc.children[_required(doc, "architecture")])
    var os_version = _version(doc.children[_required(doc, "os.version")])
    var name = _text_of(doc.children[_required(doc, "name")])
    var version = _text_of(doc.children[_required(doc, "version")])
    ref layer_list = doc.children[_required(doc, "layers")]
    _array_of(layer_list)
    var layers = List[Layer]()
    for i in range(len(layer_list.children)):
        layers.append(_read_layer(layer_list.children[i]))
    ref rule_list = doc.children[_required(doc, "env")]
    _array_of(rule_list)
    var env = List[EnvRule]()
    for i in range(len(rule_list.children)):
        env.append(_read_rule(rule_list.children[i]))
    var system_path = _bool_of(doc.children[_required(doc, "system_path")])
    var entrypoints = _read_entrypoints(doc.children[_required(doc, "entrypoints")])
    ref writable_list = doc.children[_required(doc, "writable_trees")]
    _array_of(writable_list)
    var writable = List[TreeName]()
    for i in range(len(writable_list.children)):
        writable.append(_tree_name(writable_list.children[i]))
    var seatbelt = _read_seatbelt(doc.children[_required(doc, "seatbelt")])
    var xcode = Optional[XcodeNeed](None)
    var xcode_at = _index(doc, "xcode")
    if xcode_at >= 0 and doc.children[xcode_at].kind != JSON_NULL:
        xcode = Optional[XcodeNeed](_read_xcode(doc.children[xcode_at]))
    var built = _read_built(doc.children[_required(doc, "built")])
    return BundleConfig(
        UInt32(schema),
        os^,
        architecture^,
        os_version,
        name^,
        version^,
        layers^,
        env^,
        system_path,
        entrypoints^,
        writable^,
        seatbelt^,
        xcode^,
        built^,
    )


def _string_array(texts: List[String]) raises -> JsonValue:
    var out = JsonValue.empty_array()
    for i in range(len(texts)):
        out.push(JsonValue.from_string(texts[i]))
    return out^


def _object_of(config: BundleConfig) raises -> JsonValue:
    var doc = JsonValue.empty_object()
    doc.set_member("schema", JsonValue.from_u64(UInt64(config.schema)))
    doc.set_member("os", JsonValue.from_string(config.os))
    doc.set_member("architecture", JsonValue.from_string(config.architecture))
    doc.set_member("os.version", JsonValue.from_string(config.os_version.text()))
    doc.set_member("name", JsonValue.from_string(config.name))
    doc.set_member("version", JsonValue.from_string(config.version))
    var layers = JsonValue.empty_array()
    for i in range(len(config.layers)):
        ref layer = config.layers[i]
        var item = JsonValue.empty_object()
        item.set_member("tree", JsonValue.from_string(layer.tree.as_str()))
        item.set_member("diff_id", JsonValue.from_string(layer.diff_id.as_str()))
        item.set_member("uncompressed_bytes", JsonValue.from_u64(layer.uncompressed_bytes))
        item.set_member("entries", JsonValue.from_u64(layer.entries))
        item.set_member("license", JsonValue.from_string(layer.license))
        item.set_member("source_url", JsonValue.from_string(layer.source_url))
        layers.push(item^)
    doc.set_member("layers", layers^)
    var env = JsonValue.empty_array()
    for i in range(len(config.env)):
        ref rule = config.env[i]
        var item = JsonValue.empty_object()
        item.set_member("name", JsonValue.from_string(rule.name))
        item.set_member("op", JsonValue.from_string(String(rule.op.as_str())))
        var values = JsonValue.empty_array()
        for k in range(len(rule.values)):
            values.push(JsonValue.from_string(rule.values[k].as_str()))
        item.set_member("values", values^)
        item.set_member("locked", JsonValue.from_bool(rule.locked))
        env.push(item^)
    doc.set_member("env", env^)
    doc.set_member("system_path", JsonValue.from_bool(config.system_path))
    var entrypoints = JsonValue.empty_object()
    var ordered = config.entrypoints.copy()
    for i in range(1, len(ordered)):
        var j = i
        while j > 0 and ordered[j].name < ordered[j - 1].name:
            var held = ordered[j].copy()
            ordered[j] = ordered[j - 1].copy()
            ordered[j - 1] = held^
            j -= 1
    for i in range(len(ordered)):
        var item = JsonValue.empty_object()
        item.set_member("path", JsonValue.from_string(ordered[i].path.as_str()))
        entrypoints.set_member(ordered[i].name, item^)
    doc.set_member("entrypoints", entrypoints^)
    var writable = config.writable_trees.copy()
    for i in range(1, len(writable)):
        var j = i
        while j > 0 and writable[j] < writable[j - 1]:
            var held = writable[j].copy()
            writable[j] = writable[j - 1].copy()
            writable[j - 1] = held^
            j -= 1
    var writable_names = List[String]()
    for i in range(len(writable)):
        writable_names.append(writable[i].as_str())
    doc.set_member("writable_trees", _string_array(writable_names))
    var seatbelt = JsonValue.empty_object()
    var reads = List[String]()
    for i in range(len(config.seatbelt.reads)):
        reads.append(String(config.seatbelt.reads[i].as_str()))
    seatbelt.set_member("reads", _string_array(reads))
    seatbelt.set_member("network_max", JsonValue.from_string(String(config.seatbelt.network_max.as_str())))
    doc.set_member("seatbelt", seatbelt^)
    if config.xcode:
        ref need = config.xcode.value()
        var xcode = JsonValue.empty_object()
        xcode.set_member("min", JsonValue.from_string(need.min.text()))
        var components = need.components.copy()
        for i in range(1, len(components)):
            var j = i
            while j > 0 and components[j] < components[j - 1]:
                var held = components[j]
                components[j] = components[j - 1]
                components[j - 1] = held
                j -= 1
        var names = List[String]()
        for i in range(len(components)):
            names.append(String(components[i].as_str()))
        xcode.set_member("components", _string_array(names))
        doc.set_member("xcode", xcode^)
    var built = JsonValue.empty_object()
    built.set_member("deployment_target", JsonValue.from_string(config.built.deployment_target.text()))
    built.set_member("tool", JsonValue.from_string(config.built.tool))
    doc.set_member("built", built^)
    return doc^


def write_config(config: BundleConfig) -> List[UInt8]:
    """The canonical JSON of `config` (see `BundleConfig.to_canonical_json`).
    Writing these types as JSON cannot fail; were it to, the result is empty,
    which no digest check accepts."""
    try:
        var text = _object_of(config).serialize()
        return List[UInt8](text.as_bytes())
    except:
        return List[UInt8]()
