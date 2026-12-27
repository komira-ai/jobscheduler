# js_bundle

The bundle format of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3): the port of the Rust
crate `js-bundle`. Step J35 built the slice that `js-treestore` and `js-mac-pool` use; step J33 ports the rest: the config document and its validation,
placeholder templates, `materialise`, the packer and the extractor for hostile layers. Except for the packer and the extractor,
which read and write directories, it is pure: no clock, no socket, no hashed collections.

The examples below are built and run as tests with the package.

## A diff id names a tree's directory

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_bundle import DiffId, tree_path

var id = DiffId.parse("sha256:" + String("ab") * 32)
assert_equal(id.hex(), String("ab") * 32)
assert_equal(tree_path("/store", id), "/store/v1/objects/trees/" + String("ab") * 32)
```

## A symlink target is checked before it is made

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_bundle import NameDefect, check_target

var text = String("../lib/libz.dylib")
assert_equal(check_target(text.as_bytes()), "../lib/libz.dylib")

var refused = False
try:
    _ = check_target(String("/etc/passwd").as_bytes())
except e:
    refused = e == NameDefect.Absolute
assert_true(refused)
```

## A config is read, checked and written back

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_bundle import BundleConfig

var text = String(
    '{"version":1,"layers":[],"entrypoints":{}}'
)
var refused = False
try:
    _ = BundleConfig.parse(text)
except e:
    refused = True
assert_true(refused)
```

## A path template names the trees it needs

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_bundle import Template

var template = Template.parse("${tree:toolchain}/bin/tool")
assert_equal(len(template.segments()), 2)
assert_equal(template.trees()[0].as_str(), "toolchain")
var refused = False
try:
    _ = Template.parse("${tree:}/x")
except e:
    refused = True
assert_true(refused)
```

## A tree is packed and unpacked again, byte for byte

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_bundle import LayerEncoding, Limits, pack_layer, unpack_layer
from js_bundle._testing import Scratch, fixture, snapshot

var source = Scratch()
fixture(source.root(), False)
var packed = pack_layer(source.root())
var out = Scratch()
var limits = Limits(entries=packed.entries, bytes=packed.uncompressed_bytes, model_bytes=1 << 28)
var done = unpack_layer(Span(packed.blob), LayerEncoding.TarZstd, out.root_raw(), packed.diff_id, limits)
assert_equal(done.entries, packed.entries)
assert_true(snapshot(source.root()) == snapshot(out.root()))
```
