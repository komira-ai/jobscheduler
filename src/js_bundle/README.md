# js_bundle

The bundle format of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3): the port of the Rust
crate `js-bundle`. This is the slice that step J35 needs, the items `js-treestore` and `js-mac-pool` use; step J33
ports the rest into the same package. It is pure: no clock, no socket, no hashed collections.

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
