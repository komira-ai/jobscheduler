# =============================================================================
# pack.mojo: `pack`: directories into a bundle in a new layout directory.
#
# The port of crates/js-bundle-cli/src/pack.rs. Everything is packed and checked in memory first; the layout directory
# is made only when the whole bundle is good, so a refusal leaves nothing behind.
# =============================================================================

from js_bundle import (
    Built,
    BundleConfig,
    DottedVersion,
    Entrypoint,
    EnvRule,
    Layer,
    Packed,
    Seatbelt,
    Template,
    TreeName,
    pack_layer,
)

from ._layout_out import Blob, write_layout
from .command import PackArgs, Pair
from .error import BundleError
from .services import Output, put
from .text import forbidden
from .version import VERSION

comptime _MAX_KEY_BYTES: Int = 256
"""The most bytes of an annotation key: the manifest stays far below the reader's limit."""
comptime _MAX_VALUE_BYTES: Int = 4096
"""The most bytes of an annotation value."""
comptime _MAX_ANNOTATIONS: Int = 64
"""The most annotations: with the caps above the manifest cannot reach the reader's size limit."""


struct _Map(Movable):
    """A map of text to text that keeps what was put in it: `NAME=VALUE` flags with their names unique."""

    var keys: List[String]
    var values: List[String]

    def __init__(out self):
        self.keys = List[String]()
        self.values = List[String]()

    def index_of(self, key: String) -> Int:
        """The position of `key`, or -1."""
        for i in range(len(self.keys)):
            if self.keys[i] == key:
                return i
        return -1

    def take(mut self, key: String) -> Optional[String]:
        """Removes `key` and answers its value, if it had one."""
        var at = self.index_of(key)
        if at < 0:
            return None
        var value = self.values[at].copy()
        _ = self.keys.pop(at)
        _ = self.values.pop(at)
        return Optional[String](value^)

    def smallest(self) -> Optional[String]:
        """The least key, as the first one of a sorted map."""
        if len(self.keys) == 0:
            return None
        var least = self.keys[0].copy()
        for i in range(1, len(self.keys)):
            if self.keys[i] < least:
                least = self.keys[i].copy()
        return Optional[String](least^)

    def sorted_order(self) -> List[Int]:
        """The positions of the entries in the order of their keys."""
        var order = List[Int]()
        for i in range(len(self.keys)):
            var at = len(order)
            while at > 0 and self.keys[i] < self.keys[order[at - 1]]:
                at -= 1
            order.insert(at, i)
        return order^


def _unique(flag: String, pairs: List[Pair]) raises BundleError -> _Map:
    """`pairs` as a map; a name given twice is refused."""
    var map = _Map()
    for pair in pairs:
        if map.index_of(pair.key) >= 0:
            raise BundleError.duplicate(flag, pair.key)
        map.keys.append(pair.key.copy())
        map.values.append(pair.value.copy())
    return map^


def _none_left(flag: String, left: _Map) raises BundleError:
    """Refuses a flag that still has a value after every tree took its own: it names no tree."""
    var key = left.smallest()
    if key:
        raise BundleError.no_such_tree(flag, key.value())


def _label_ok(label: String) -> Bool:
    """A label of a reverse-domain key: not empty, lowercase letters, digits, `-` and `_`."""
    if label.byte_length() == 0:
        return False
    for b in label.as_bytes():
        var plain = (b >= UInt8(ord("a")) and b <= UInt8(ord("z"))) or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        if not plain and b != UInt8(ord("-")) and b != UInt8(ord("_")):
            return False
    return True


def _annotation_ok(key: String, value: String, count: Int) -> Bool:
    """Whether the annotation holds to every rule: a key of two or more dot-separated labels, a value that is not
    empty and holds no control, bidirectional or invisible character, both within their caps, and not too many."""
    if "." not in key:
        return False
    for label in key.split("."):
        if not _label_ok(String(label)):
            return False
    if key.byte_length() > _MAX_KEY_BYTES or value.byte_length() == 0 or value.byte_length() > _MAX_VALUE_BYTES:
        return False
    for c in value.codepoints():
        if forbidden(Int(c.to_u32())):
            return False
    return count <= _MAX_ANNOTATIONS


def _annotations(args: PackArgs) raises BundleError -> _Map:
    """The manifest annotations the `--annotation` flags give, sorted by key."""
    var map = _unique("--annotation", args.annotations)
    var sorted = _Map()
    for at in map.sorted_order():
        var key = map.keys[at].copy()
        var value = map.values[at].copy()
        if not _annotation_ok(key, value, len(map.keys)):
            raise BundleError.annotation(key)
        sorted.keys.append(key^)
        sorted.values.append(value^)
    return sorted^


def _template(text: String) raises BundleError -> Template:
    try:
        return Template.parse(text)
    except e:
        raise BundleError.plain(String(e))


def _tree_name(text: String) raises BundleError -> TreeName:
    try:
        return TreeName.parse(text)
    except e:
        raise BundleError.plain(String(e))


def _rules(args: PackArgs) raises BundleError -> List[EnvRule]:
    """The environment rules the `--env` and `--lock-env` flags describe: the values of one variable and operation are
    one rule, in the order of the flags."""
    var rules = List[EnvRule]()
    for flag in args.env:
        var value = _template(flag.value)
        var found = False
        for i in range(len(rules)):
            if rules[i].name == flag.name and rules[i].op == flag.op:
                rules[i].values.append(value.copy())
                found = True
                break
        if not found:
            var values = List[Template]()
            values.append(value^)
            rules.append(EnvRule(flag.name.copy(), flag.op, values^, False))
    for name in args.locked_env:
        var found = False
        for i in range(len(rules)):
            if rules[i].name == name:
                rules[i].locked = True
                found = True
                break
        if not found:
            raise BundleError.no_such_env(name)
    return rules^


def _os_version(text: String) raises BundleError -> DottedVersion:
    try:
        return DottedVersion.parse(text)
    except e:
        raise BundleError.plain(String(e))


def run_pack[O: Output](args: PackArgs, mut stdout: O) raises BundleError:
    """Packs the directories of `args` into the layout `--out` and prints the manifest digest to `stdout`."""
    var licenses = _unique("--license", args.licenses)
    var sources = _unique("--source-url", args.source_urls)
    var layers = List[Layer]()
    var blobs = List[Blob]()
    for tree in args.trees:
        var name = _tree_name(tree.key)
        var packed = _pack_tree(tree)
        var licence = licenses.take(tree.key)
        if not licence:
            raise BundleError.missing("--license", tree.key)
        var source = sources.take(tree.key)
        if not source:
            raise BundleError.missing("--source-url", tree.key)
        layers.append(
            Layer(
                name^,
                packed.diff_id.copy(),
                packed.uncompressed_bytes,
                packed.entries,
                licence.take(),
                source.take(),
            )
        )
        blobs.append(Blob(packed.blob.copy()))
    _none_left("--license", licenses)
    _none_left("--source-url", sources)
    var entries = _unique("--entrypoint", args.entrypoints)
    var entrypoints = List[Entrypoint]()
    for at in entries.sorted_order():
        entrypoints.append(Entrypoint(entries.keys[at].copy(), _template(entries.values[at])))
    var os_version = _os_version(args.os_version)
    var rules = _rules(args)
    var writable = List[TreeName]()
    for tree in args.writable_trees:
        writable.append(_tree_name(tree))
    var config = BundleConfig(
        1,
        "darwin",
        "arm64",
        os_version,
        args.name.copy(),
        args.bundle_version.copy(),
        layers^,
        rules^,
        args.system_path,
        entrypoints^,
        writable^,
        Seatbelt(args.reads.copy(), args.network),
        None,
        Built(os_version, "js-bundle " + String(VERSION)),
    )
    try:
        config.validate()
    except e:
        raise BundleError.config(String(e))
    var annotations = _annotations(args)
    var config_blob = Blob(config.to_canonical_json())
    var manifest = write_layout(args.out_dir, config_blob, blobs, annotations.keys, annotations.values)
    try:
        put(stdout, manifest.as_str() + "\n")
    except e:
        raise BundleError.plain(String(e))


def _pack_tree(tree: Pair) raises BundleError -> Packed:
    try:
        return pack_layer(tree.value)
    except e:
        raise BundleError.tree(tree.key, String(e))
