# js_bundle_cli

The `js-bundle` command line, in Mojo (`docs/design/mojo-jobscheduler.md`, step J33): the port of the Rust crate
`js-bundle-cli`. The library `js_bundle_cli` holds all of it; the binary `js-bundle` (`main.mojo`) only forwards `main`
to `main_program`. It builds on `js_bundle` (the bundle format and its packer and extractor) and `js_oci` (the layout
reader and the registry client).

- `run_with(args, stdout, stderr, services)`: the whole program over its arguments (those after the program's name), two
  `Output` streams and the `Services` it takes from outside; it returns the exit status and raises nothing: 0 for a
  command that worked (and for help and the version, on stdout), 1 for a failure (one `js-bundle: <text>` line on
  stderr), 2 for a command line that clap would refuse (on stderr).
- `Services`: the files the flags name (`read_text`, for `--password-file`, `/dev/stdin` included) and the registry
  `push` opens (`open_registry`, `release_registry`). `SystemServices` is the real one; the tests use `FakeServices`
  (`js_bundle_cli.testing`), whose registry is komira's in-process `FakeOciRegistry`.
- `Output`: `FdOutput` writes to a descriptor, `MemoryOutput` to a buffer a copy of it shares.
- `BundleError`: the failure a command ends with, one constructor per kind, its text what the Rust program prints.
- `run_pack`, `run_inspect`, `run_verify`, `run_push` (in the modules `pack`, `inspect`, `verify`, `push`): the four commands, as functions over their parsed arguments (`parse_command` in `command`).
- `main_program`, `program_args`, `arguments_after_name`: the program over the real services, its arguments, and the arguments of a given command line.

The examples below are built and run as tests with the package.

## Packing and inspecting a bundle

`pack` makes an OCI image-layout directory from a directory and prints the manifest digest; `inspect` prints what the
manifest and the config say:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_bundle_cli import MemoryOutput, run_with
from js_bundle_cli.testing import FakeServices, Scratch, fs_mkdir, fs_write

var work = Scratch()
var tree = work.join("tree")
fs_mkdir(tree)
fs_write(tree + "/hello.txt", "hello\n")
var layout = work.join("layout")

var args = List[String]()
for word in ("pack --out " + layout + " --name hello --bundle-version 1.0.0 --os-version 14.0 --tree main=" + tree
    + " --license main=MIT --source-url main=https://example.invalid/hello").split(" "):
    args.append(String(word))
var stdout = MemoryOutput()
var stderr = MemoryOutput()
var services = FakeServices()
assert_equal(run_with(args, stdout.copy(), stderr.copy(), services), 0)
assert_equal(stderr.text(), "")
var digest = String(stdout.text().strip())
assert_true(digest.startswith("sha256:"))

var shown = MemoryOutput()
var inspect = List[String]()
inspect.append("inspect")
inspect.append(layout)
assert_equal(run_with(inspect, shown.copy(), MemoryOutput(), services), 0)
assert_true(shown.text().startswith("manifest " + digest + "\n"))
assert_true(shown.text().find("bundle hello 1.0.0 darwin/arm64 macos>=14.0\n").or_else(-1) >= 0)
work.remove()
```

## Verifying a bundle

`verify` checks the manifest, every blob's digest and length, the config, and every layer extracted into a scratch
directory that it removes; a bundle that was altered is refused with the reason on stderr and exit 1:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_bundle_cli import MemoryOutput, run_with
from js_bundle_cli.testing import FakeServices, Scratch, fs_exists, fs_write, packed

var work = Scratch()
var made = packed(work, "out", "readme")
var scratch = work.join("scratch")
var args = List[String]()
args.append("verify")
args.append(made.layout)
args.append("--scratch")
args.append(scratch)
var stdout = MemoryOutput()
var services = FakeServices()
assert_equal(run_with(args, stdout.copy(), MemoryOutput(), services), 0)
assert_equal(stdout.text(), "verified " + made.digest + " (1 layers)\n")
assert_true(not fs_exists(scratch))

fs_write(made.layout + "/index.json", "not json")
var stderr = MemoryOutput()
assert_equal(run_with(args, MemoryOutput(), stderr.copy(), services), 1)
assert_true(stderr.text().startswith("js-bundle: "))
work.remove()
```

## Pushing a bundle

`push` publishes a bundle under a tag and prints `pushed` with the reference by digest; the same bundle again is
`unchanged`. Here the registry is the in-process fake:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from oci import FakeOciRegistry
from js_bundle_cli import MemoryOutput, run_with
from js_bundle_cli.testing import REGISTRY_HOST, FakeServices, Scratch, packed

var work = Scratch()
var made = packed(work, "layout", "readme")
var services = FakeServices()
services.serve(FakeOciRegistry(String(REGISTRY_HOST)))
var args = List[String]()
args.append("push")
args.append(made.layout)
args.append("--to")
args.append(String(REGISTRY_HOST) + "/team/bundle:1")
args.append("--plain-http")
var stdout = MemoryOutput()
assert_equal(run_with(args, stdout.copy(), MemoryOutput(), services), 0)
assert_equal(stdout.text(), "pushed " + String(REGISTRY_HOST) + "/team/bundle:1@" + made.digest + "\n")
assert_equal(services.registry.value().tag_digest("team/bundle", "1"), made.digest)
work.remove()
```

## The command line

`js-bundle --help` and the help of each verb are clap's texts, byte for byte, held to goldens under
`crates/js-bundle-cli/tests/goldens/`; so are the usage errors (exit 2). `js-bundle --version` prints `js-bundle <version>`,
the define `JS_VERSION` the program's build gives: the workspace version of Cargo.toml, which the Rust program prints,
and which `pack` records in the config as `built.tool`.

## Build files

`buck2 build //src/js_bundle_cli:js_bundle_cli` builds the library and runs the tests and the examples above;
`//src/js_bundle_cli:js-bundle` builds the program. `test_data` carries the Rust program's goldens: its help pages, its
usage errors and the config of its sample bundle.

## Where it differs from the Rust program

- No bundle fixture is compared across the two programs by manifest, layer or index digest: the zstd encoders differ, so
  those digests do; the config, which holds the diff ids of the tar streams, is equal byte for byte (`config.json`).
- A registry at an IPv6 address, and a redirect, are not followed (see `js_oci`).
- The words of a JSON error in `index.json` are komira's, not serde's (`JSON: <reason>`), and the reasons of a missing
  `manifests` or `digest` member carry no line and column.
- A write error to a descriptor has komira's text, not Rust's `io::Error` text.
- The real read of standard input for `--password-file /dev/stdin` is the same `read_text` call as for any file; the
  tests answer that path from the fake services.
