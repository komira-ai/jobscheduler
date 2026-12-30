# js_treestore

The tree store of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, step J35): the port of the Rust crate
`js-treestore`. A layer blob is fetched from a `LayerSource` into `tmp/`, checked for size and digest before any byte
is parsed, extracted by an injected `Unpacker` into `stage/`, sealed by a `Sealer`, renamed to `trees/<diff id hex>`
and recorded beside it (`<hex>.sealed`, JSON written byte for byte as serde_json writes it, so a Mojo store and a Rust
store read each other's records). When a new tree would take the used bytes over the budget, or the volume's free
space under the low-water mark, the least recently used tree that no run pins, that is not kept and that was not used
within the minimum age is deleted, until there is room or nothing is left to delete (`NO_SPACE`, retriable).

The `mac` subpackage is the macOS side of a `Sealer` (`FlagSealer`: owned by one user, read-only, `uchg` on every file
and directory, over komira's `macos_sys`) and the checks made before a store starts on a Mac (the volume and the
securelevel, over readings the caller gives).

What differs from the Rust crate, in short (each point is also in the header of the file it concerns):

- **One caller.** The store is a value one lane uses, so it has no mutex around its table, no flight shared between
  callers, no waiting counter and no panic guards; `TreeStats` has `trees`, `used` and `pinned`. The lock file still
  refuses a second store on one directory.
- **The extractor is not here.** The store takes an `Unpacker`, which a caller wires to `js_bundle`'s `unpack_layer_file`. The tests use
  `fakes.TarUnpacker`, which reads uncompressed tars (`LayerEncoding.Tar`).
- **Seams are values.** The clock is komira's `Clock` (`ManualClock` in tests); free space is a `SpaceReader`; the crash
  hook is a `CrashHook` (`NoCrash` in production).
- **Unique names have no process id** (komira has no `getpid`): `<name>-<n>`, with `n` counted by the store.
- **The sealed bytes are sizes rounded up to 4096** (komira's `FileStat` has no `st_blocks`).
- **Ensuring a tree is `ensure(want)`, pinning one is `pin(id, run)`**, and `ensure_pinned(want, run)` does both in one
  step; a `TreeHandle` is given back with `unpin`.

The release beta stage does not build Mojo packages yet: this package is built and tested by the Buck2 farm build
(`buck2 build //src/js_treestore:js_treestore`), not by the beta jobs. The tests that need a Mac (a real `uchg`) are
`comptime if` branches that run only where `CompilationTarget.is_macos()`; off macOS they assert komira's ENOSYS
refusal.

The examples below are built and run as tests with the package.

## A record is JSON, byte for byte

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_treestore import Record

var record = Record("sha256:" + String("ab") * 32, "sha256:" + String("cd") * 32, 1, 15)
var text = String(unsafe_from_utf8=record.to_bytes())
assert_equal(
    text,
    '{"diff_id":"sha256:' + String("ab") * 32 + '","blob":"sha256:' + String("cd") * 32
    + '","extractor_version":1,"bytes":15}',
)
```

## A layer becomes a tree, and a second ensure fetches nothing

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_treestore import Config
from js_treestore.fakes import FakeSealer, FakeSource, Rig, have, open_plain, sized_layer, wanted

var rig = Rig()
var layer = sized_layer("f", 10, 1)
var source = FakeSource()
have(source, layer)
var store = open_plain(rig, source^, FakeSealer(), Config())
var first = store.ensure(wanted(layer))
var second = store.ensure(wanted(layer))
assert_equal(first.path, rig.root() + "/trees/" + layer.diff_id.hex())
assert_equal(store.source.fetches, 1)
assert_equal(store.stats().used, 10)
rig.finish()
```

## Not ported

- `a_panicking_*`, `a_sealer_panic_*`, `a_panic_*` and `tests/poison.rs`: Mojo has no unwinding, so there is no panic to
  guard against.
- `two_callers_for_one_blob_share_one_extraction`, `concurrent_ensures_of_two_trees_hold_the_budget`,
  `a_tree_being_deleted_cannot_be_pinned_*`, `a_second_extraction_of_a_tree_waits_*` and
  `two_blobs_of_one_tree_extract_alike_*`: they need a second caller, or the compressed encoding of J33's extractor.
- `a_file_with_an_extended_attribute_is_refused`, `a_pipe_in_the_clone_is_refused`, `a_fifo_is_refused` as a fifo:
  komira has no call that lists extended attributes or makes a pipe (the fifo case runs with a unix socket file).
- The root-only and Seatbelt runtime tests of `privileged.rs` and `children/*` (they need root on a Mac).
