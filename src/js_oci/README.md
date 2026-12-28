# js_oci

The slice of the registry client of jobscheduler that the `js-bundle` program uses, in Mojo
(`docs/design/mojo-jobscheduler.md`, step J33): the port of the items of the Rust crate `js-oci` that the Rust crate
`js-bundle-cli` uses. Step J18 ports the rest of the crate (the pull side) into this same package. A bundle is an OCI
artifact; this package reads one from a layout directory on disk and publishes it to a registry under a tag.

- **Digest and tag**: `Digest` (`sha256:` and 64 lowercase hex digits; `Digest.of(bytes)`), `Tag` (the distribution
  spec's grammar).
- **Where**: `Location` (a registry and a repository path, Docker Hub defaulting), `Authority` (a host and port as a
  connection sees them), `Allow` and `Policy` (the allow-list of registries and namespaces, the hosts that may issue
  tokens, which entries are pulled over plain http, whose credentials a repository sends), `IpAddress`, `classify` and
  `AddressClass` (the addresses a connection may not reach), `Credentials` (basic auth, printed redacted).
- **What**: `Kind.bundle()` and `parse_manifest` (the checks of a bundle's manifest and its config's platform),
  `Manifest`, `Descriptor`, `Limits`, and the `media` types.
- **From where**: `Layout` (a layout directory read as a hostile one: no link followed below the root, only regular
  files, the length and digest of every blob checked while it is read), `BundleSource` and `BlobSink`, `LayoutFault`.
- **To where**: `Repository` over an `OciTransport` of komira's `oci` (`RegistryTransport` is the one that reaches a
  registry), and `Repository.publish`: the lookup of the tag, the uploads, the manifest, the token flow of a 401.
- **Failures**: `OciError`, with the kind of each Rust `Error` variant (`OciErrorKind`) and its text, word for word.
- **For tests**: `js_oci.testing` (`Artifact`, `write_layout`, `Scratch`, and `Fixture`, a registry in memory over
  komira's `FakeOciRegistry`).

What differs from the Rust crate:

- The slice reads and publishes. There is no pull: no registry-side `BundleSource`, no image index, no platform
  selection, no redirects. A publish follows no redirect, so a redirected lookup is an error with the registry's status.
- Transport is komira's `http_client`, one request per call, where Rust has hyper and rustls with timeouts of its own.
  Nothing here asserts a time (rule T10). komira's `AddressGuard` refuses an address at connect time and a literal IP is
  judged before the first request; the Rust words of the refusal are kept.
- IPv6 is classified (the classifier is written here, since komira's has no IPv6) but not dialled: komira's connectors
  dial IPv4 only, so a registry at an IPv6 literal is a transport error.
- `escape` is Rust's `str::escape_debug` for controls, quotes and backslashes; a combining mark or an unassigned code
  point is not escaped.
- `Repository(...)` raises `OciError` (a repository the policy does not list). The toolchain's compiler crashes on a
  generic constructor whose typed error propagates into a function that raises untyped `Error`; call it in a function
  declared `raises OciError`, or in a `try` whose body raises nothing else, as the example below does.
- `Scratch` (of `js_oci.testing`) makes its directory under the temporary directory and does not remove it when the
  value is dropped (Mojo drops a value after its last use); `remove_tree` removes one.
- A failure is a raised `OciError`; `OciError.kind` stands for the Rust variant, and `String(error)` is its `Display`.

The examples below are built and run as tests with the package.

## A digest is checked, not trusted

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_oci import Digest, OciErrorKind, Tag

var empty = Digest.of(List[UInt8]())
assert_equal(empty.as_str(), "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
assert_equal(empty.hex().byte_length(), 64)

var kind = OciErrorKind.NONE
try:
    _ = Digest.parse("sha256:ABC")
except e:
    kind = e.kind
    assert_equal(String(e), '"sha256:ABC" is not sha256: and 64 lowercase hex digits')
assert_equal(kind, OciErrorKind.DIGEST)
assert_equal(Tag.parse("v1.2-rc_1").as_str(), "v1.2-rc_1")
```

## A repository must be on the allow-list, and some addresses are never reached

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_oci import Allow, IpAddress, Location, Policy, classify

var entries = List[Allow]()
entries.append(Allow.parse("ghcr.io/komira-ai/"))
var policy = Policy(entries^)
policy.admit(Location.parse("ghcr.io/komira-ai/bundle"))
var kind = -1
try:
    policy.admit(Location.parse("ghcr.io/komira-ai-evil/bundle"))
except e:
    kind = e.kind
assert_true(kind >= 0)

assert_equal(classify(IpAddress.parse("169.254.169.254").value()).value().name(), "cloud-metadata")
assert_equal(classify(IpAddress.parse("::ffff:10.1.2.3").value()).value().name(), "private")
assert_false(Bool(classify(IpAddress.parse("8.8.8.8").value())))
```

## A bundle is published from a layout, under a tag that is never moved

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_oci import Allow, Kind, Layout, Location, OciErrorKind, Policy, Published, Repository, Tag
from js_oci.testing import Artifact, Fixture, REGISTRY, REPO, Scratch, write_layout

var artifact = Artifact.bundle(List[List[UInt8]]())
var scratch = Scratch("readme")
write_layout(scratch.path, artifact)
var layout = Layout.open(scratch.path)

var entries = List[Allow]()
entries.append(Allow.parse(REGISTRY + "/team"))
var first = Published.ALREADY_THERE
var again = Published.PUSHED
var held = String()
var failure = OciErrorKind.NONE
try:
    var repo = Repository[Fixture](Policy(entries^), Location.parse(REGISTRY + "/" + REPO), Fixture())
    first = repo.publish(layout, artifact.digest, Kind.bundle(), Tag.parse("1"))
    again = repo.publish(layout, artifact.digest, Kind.bundle(), Tag.parse("1"))
    held = repo.transport.tag_digest("1")
except e:
    failure = e.kind
assert_equal(failure, OciErrorKind.NONE)
assert_true(first == Published.PUSHED)
assert_equal(held, artifact.digest.as_str())
assert_true(again == Published.ALREADY_THERE)
```
