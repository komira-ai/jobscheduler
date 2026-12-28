# js_bundle

The bundle format of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3): the port of the Rust
crate `js-bundle`: the config document and its validation, the placeholder templates, `materialise`, the tree model with
its symlink walker, the zstd layer, the packer and the extractor for hostile layers. Except for the packer and the
extractor, which read and write directories, it is pure: no clock, no socket, no hashed collections.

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
    _ = BundleConfig.parse(text.as_bytes())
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

## An environment name is checked before a rule or a job sets it

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_bundle import EnvNameError, check_env_name

check_env_name("CC")

var refused = False
try:
    check_env_name("HOME")
except e:
    refused = e == EnvNameError.forbidden()
assert_true(refused)

var malformed = False
try:
    check_env_name("1CC")
except e:
    malformed = e == EnvNameError.malformed()
assert_true(malformed)
```

## A config is resolved for a run

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_bundle import BundleConfig, Inputs, NamedPath, materialise

var text = String(
    '{"schema":1,"os":"darwin","architecture":"arm64","os.version":"15.2.1","name":"mini","version":"1",'
    '"layers":[{"tree":"tool","diff_id":"sha256:' + String("c") * 64 + '","uncompressed_bytes":1,"entries":1,'
    '"license":"MIT","source_url":"https://example.invalid/s"}],"env":[],"system_path":false,"entrypoints":{},'
    '"writable_trees":["tool"],"seatbelt":{"reads":[],"network_max":"off"},'
    '"built":{"deployment_target":"15.2.1","tool":"x"}}'
)
var config = BundleConfig.parse(text.as_bytes())
var inputs = Inputs("/store")
inputs.writable.append(NamedPath("tool", "/run/1/bundle-w/tool"))
var bundle = materialise(config, inputs)
assert_equal(bundle.tree("tool"), "/run/1/bundle-w/tool")
assert_equal(len(bundle.trees), 1)
assert_equal(len(bundle.env), 0)
assert_equal(len(bundle.entrypoints), 0)
assert_equal(len(bundle.reads), 0)
```

## A packed layer decodes to the tar stream the packer hashed

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_bundle import decode_layer, pack_layer, pack_tar
from js_bundle._testing import Scratch, diff_id_of, fixture

var source = Scratch()
fixture(source.root(), False)
var tar = pack_tar(source.root())
var packed = pack_layer(source.root())
assert_equal(packed.diff_id.as_str(), tar.diff_id.as_str())
var stream = decode_layer(Span(packed.blob), UInt64(len(tar.bytes)))
assert_true(stream == tar.bytes)
assert_equal(diff_id_of(Span(stream)).as_str(), packed.diff_id.as_str())
```

## A layer is compressed to one frame whose head is read before decoding

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_bundle import MAX_WINDOW_BYTES, StreamError, compress, decode_layer, read_frame_head

var tar = List[UInt8]()
for i in range(2048):
    tar.append(UInt8(i % 7))
var blob = compress(Span(tar))
var head = read_frame_head(Span(blob))
assert_true(head.window_bytes <= MAX_WINDOW_BYTES)
assert_true(decode_layer(Span(blob), UInt64(len(tar))) == tar)

var capped = False
try:
    _ = decode_layer(Span(blob), UInt64(len(tar) - 1))
except e:
    capped = e == StreamError.ceiling(UInt64(len(tar) - 1))
assert_true(capped)

var plain = List[UInt8]()
plain.append(UInt8(1))
var not_zstd = False
try:
    _ = read_frame_head(Span(plain))
except e:
    not_zstd = e == StreamError.truncated() or e == StreamError.not_zstd()
assert_true(not_zstd)
```

## An entry path is checked against the naming rules

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_bundle import MAX_COMPONENT_BYTES, MAX_DEPTH, MAX_PATH_BYTES, NameDefect, check_path

var path = String("bin/tool")
assert_equal(check_path(path.as_bytes()), "bin/tool")
assert_equal(MAX_PATH_BYTES, 512)
assert_equal(MAX_COMPONENT_BYTES, 255)
assert_equal(MAX_DEPTH, 64)

var refused = False
try:
    _ = check_path(String("/abs").as_bytes())
except e:
    refused = e == NameDefect.Absolute
assert_true(refused)
```

## The limits and media types of a bundle are fixed numbers and names

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_bundle import (
    ARTIFACT_TYPE,
    CONFIG,
    LAYER_TAR,
    LAYER_TAR_ZSTD,
    MANIFEST,
    MAX_CONFIG_BYTES,
    MAX_ENV_BYTES,
    MAX_LAYERS,
    SYSTEM_PATH,
)

assert_equal(MAX_CONFIG_BYTES, 1 << 20)
assert_equal(MAX_LAYERS, 32)
assert_equal(MAX_ENV_BYTES, 256 * 1024)
assert_equal(String(SYSTEM_PATH), "/usr/bin:/bin:/usr/sbin:/sbin")
assert_equal(String(ARTIFACT_TYPE), "application/vnd.komira.js.bundle.v1")
assert_equal(String(CONFIG), "application/vnd.komira.js.bundle.config.v1+json")
assert_equal(String(LAYER_TAR_ZSTD), "application/vnd.komira.js.bundle.layer.v1.tar+zstd")
assert_equal(String(LAYER_TAR), "application/vnd.komira.js.bundle.layer.v1.tar")
assert_equal(String(MANIFEST), "application/vnd.oci.image.manifest.v1+json")
```
