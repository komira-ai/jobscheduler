# =============================================================================
# testing.mojo: what the tests of this package build artifacts, layouts and
# registries with. It is library code, in the package so that the tests of the
# package and of its callers (step J33's `js_bundle_cli`) share it; no
# production code imports it.
#
# The port of crates/js-oci/tests/support/mod.rs, with the registry in memory:
#   - `Scratch`: a directory of its own, removed when it is dropped;
#   - `Artifact`: the bytes of a manifest, its config and its layers, built as
#     `Artifact::build` of the Rust support module builds them;
#   - `write_layout`, `write_index`, `blob_path`, `write_file`, `remove_tree`:
#     an image-layout directory to publish from, and to damage;
#   - `Fixture`: an `OciTransport` that is a registry (komira's
#     `FakeOciRegistry`) with a token realm, and the faults a test switches on.
#     It serves every host name it is sent a request for, logs each request
#     before answering it, and binds nothing: no socket is opened and no name
#     is looked up.
# =============================================================================

from async_rt.reactor.reactor import Reactor
from async_rt.runtime.runtime_trait import Runtime
from http_core.codec.types import (
    HTTP_METHOD_GET,
    HTTP_METHOD_HEAD,
    HTTP_METHOD_POST,
    HTTP_METHOD_PUT,
)
from libc.at_calls import OpenFlags, at_cwd, mkdirat, openat, unlinkat
from libc.dir_walk import list_dir
from libc.fd_write_all import write_all_fd
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind
from oci.oci_fake_registry import FakeOciRegistry
from oci.oci_transport import OciRequest, OciResponse, OciTransport
from std.tempfile import mkdtemp

from . import media
from .digest import Digest

comptime REGISTRY: String = "registry.test:5000"
"""The registry the tests publish to: a name only, nothing is bound to it."""
comptime OTHER: String = "other.test:5000"
"""A second host, for a realm or an upload that goes elsewhere."""
comptime REPO: String = "team/bundle"
"""The repository the tests publish to."""



def remove_tree(path: String):
    """Removes `path` and everything under it, following no link; a failure
    is ignored (the caller is a destructor)."""
    try:
        var entries = list_dir(path)
        for i in range(len(entries)):
            var child = path + "/" + entries[i].path
            if entries[i].stat.kind == FileKind.DIRECTORY:
                remove_tree(child)
            else:
                unlinkat(at_cwd(), child, False)
        unlinkat(at_cwd(), path, True)
    except:
        pass


struct Scratch(Movable):
    """A directory of its own under the system's temporary directory. It is
    not removed when the scratch value is dropped, because Mojo drops a value
    after its last use, which can be before the test has finished with the
    directory; the temporary directory of a test run belongs to the harness,
    which removes it with the run. `remove_tree` removes one by hand."""

    var path: String
    """The directory."""

    def __init__(out self, name: String) raises:
        self.path = mkdtemp(prefix="js-oci-" + name + "-")

    def join(self, relative: String) -> String:
        """`relative` below the directory."""
        return self.path + "/" + relative



def _bytes(text: String) -> List[UInt8]:
    return List[UInt8](Span(text.as_bytes()))


struct Artifact(Copyable, Movable):
    """The bytes of an artifact: its manifest, config and layers."""

    var manifest: List[UInt8]
    """The manifest document."""
    var digest: Digest
    """The digest of the manifest."""
    var config: List[UInt8]
    """The config blob."""
    var layers: List[List[UInt8]]
    """The layer blobs."""

    def __init__(
        out self,
        var manifest: List[UInt8],
        var digest: Digest,
        var config: List[UInt8],
        var layers: List[List[UInt8]],
    ):
        self.manifest = manifest^
        self.digest = digest^
        self.config = config^
        self.layers = layers^

    @staticmethod
    def build(
        manifest_type: String,
        artifact_type: Optional[String],
        config_type: String,
        var config: List[UInt8],
        layer_type: String,
        var layers: List[List[UInt8]],
    ) -> Artifact:
        """The artifact with the given media types, whose manifest is written
        as the Rust support module writes it."""
        var descriptors = String()
        for i in range(len(layers)):
            if i > 0:
                descriptors += ","
            descriptors += (
                '{"mediaType":"' + layer_type + '","digest":"' + Digest.of(layers[i]).as_str()
                + '","size":' + String(len(layers[i])) + "}"
            )
        var stated = String()
        if artifact_type:
            stated = '"artifactType":"' + artifact_type.value() + '",'
        var text = (
            '{"schemaVersion":2,"mediaType":"' + manifest_type + '",' + stated
            + '"config":{"mediaType":"' + config_type + '","digest":"' + Digest.of(config).as_str()
            + '","size":' + String(len(config)) + '},"layers":[' + descriptors + "]}"
        )
        var manifest = _bytes(text)
        var digest = Digest.of(manifest)
        return Artifact(manifest^, digest^, config^, layers^)

    @staticmethod
    def bundle(var layers: List[List[UInt8]]) -> Artifact:
        """A bundle of `layers` whose config states darwin/arm64."""
        return Artifact.bundle_with_config(layers^, '{"os":"darwin","architecture":"arm64","name":"toolchain"}')

    @staticmethod
    def bundle_with_config(var layers: List[List[UInt8]], config: String) -> Artifact:
        """A bundle of `layers` with the config text `config`."""
        return Artifact.build(
            media.OCI_MANIFEST,
            String(media.BUNDLE_ARTIFACT_TYPE),
            media.BUNDLE_CONFIG,
            _bytes(config),
            media.BUNDLE_LAYER_TAR_ZSTD,
            layers^,
        )

    @staticmethod
    def image(var layers: List[List[UInt8]], config: String) -> Artifact:
        """A plain image: no artifact type, an OCI config and gzip layers."""
        return Artifact.build(
            media.OCI_MANIFEST,
            None,
            media.OCI_CONFIG,
            _bytes(config),
            media.LAYER_TAR_GZIP,
            layers^,
        )


def write_file(path: String, bytes: List[UInt8]) raises:
    """Writes `bytes` as the file `path`, made or emptied; a link at `path`
    is not followed."""
    var fd = _open_for_write(path)
    _ = write_all_fd(fd.raw(), Span(bytes), path)
    _ = fd^


def _open_for_write(path: String) raises -> OwnedFd:
    try:
        return openat(
            at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE | OpenFlags.NO_FOLLOW
        )
    except e:
        raise Error(String(e))


def _make_dirs(path: String) raises:
    var bytes = path.as_bytes()
    for at in range(1, len(bytes) + 1):
        if at == len(bytes) or bytes[at] == UInt8(ord("/")):
            try:
                _ = mkdirat(at_cwd(), String(path[byte=0:at]), 0o755)
            except e:
                raise Error(String(e))


def blob_path(root: String, digest: Digest) -> String:
    """Where the layout at `root` keeps the blob `digest`."""
    return root + "/blobs/sha256/" + digest.hex()


def write_index(root: String, manifests: List[Digest]) raises:
    """Writes the `index.json` of the layout at `root`, listing `manifests`."""
    var entries = String()
    for i in range(len(manifests)):
        if i > 0:
            entries += ","
        entries += (
            '{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"'
            + manifests[i].as_str() + '","size":1}'
        )
    write_file(root + "/index.json", _bytes('{"schemaVersion":2,"manifests":[' + entries + "]}"))


def write_layout(root: String, artifact: Artifact) raises:
    """Writes `artifact` as an image-layout directory at `root` (which
    exists): the `oci-layout` marker, an `index.json` listing its manifest, and
    every blob under its digest."""
    _make_dirs(root + "/blobs/sha256")
    write_file(root + "/oci-layout", _bytes('{"imageLayoutVersion":"1.0.0"}'))
    var listed = List[Digest]()
    listed.append(artifact.digest.copy())
    write_index(root, listed)
    write_file(blob_path(root, artifact.digest), artifact.manifest)
    write_file(blob_path(root, Digest.of(artifact.config)), artifact.config)
    for i in range(len(artifact.layers)):
        write_file(blob_path(root, Digest.of(artifact.layers[i])), artifact.layers[i])


def _method_name(method: UInt8) -> String:
    if method == HTTP_METHOD_GET:
        return "GET"
    if method == HTTP_METHOD_POST:
        return "POST"
    if method == HTTP_METHOD_PUT:
        return "PUT"
    if method == HTTP_METHOD_HEAD:
        return "HEAD"
    return "OTHER"


def _answer(status: Int, body: String) -> OciResponse:
    var response = OciResponse(status)
    response.with_body(_bytes(body))
    return response^


def _without(response: OciResponse, name: String, replacement: Optional[String]) -> OciResponse:
    """`response` with the header `name` removed, and set to `replacement`
    when that says a value."""
    var out = OciResponse(response.status)
    for i in range(len(response.header_names)):
        if response.header_names[i].lower() != name:
            out.with_header(response.header_names[i].copy(), response.header_values[i].copy())
    if replacement and replacement.value().byte_length() > 0:
        out.with_header(name.copy(), replacement.value())
    out.with_body(response.body.copy())
    return out^


struct Fixture(OciTransport, Movable):
    """A registry in memory with a token realm. Its behaviour is read again on
    every request, so a test changes it between the steps of a run."""

    var fake: FakeOciRegistry
    """The registry's state: blobs, manifests and tags."""
    var token: String
    """The token the registry takes; empty is no sign-in."""
    var token_basic: String
    """The `Authorization` the realm requires to issue a token; empty is none."""
    var refuse_token: Bool
    """The registry never accepts a token."""
    var realm: String
    """The realm the challenge names; empty is the registry's own `/token`."""
    var challenge: Optional[String]
    """The whole `WWW-Authenticate` value, in place of the built one."""
    var no_challenge: Bool
    """A 401 carries no `WWW-Authenticate`."""
    var challenge_no_scope: Bool
    """The built challenge names no scope."""
    var challenge_no_service: Bool
    """The built challenge names no service."""
    var realm_query: Bool
    """The default realm has a query already."""
    var token_answer: Optional[String]
    """The realm's answer body, in place of `{"token": ...}`."""
    var token_status: Int
    """The realm's status; 0 is 200."""
    var upload_location: Optional[String]
    """The `Location` an upload start answers with; none is the fake's own,
    an empty text is no header."""
    var write_status: Int
    """When not 0, every POST and PUT that passed the token check answers this."""
    var status: Int
    """When not 0, every request answers this."""
    var stored_digest: Optional[String]
    """The `Docker-Content-Digest` the manifest PUT answers with; none is the
    fake's own, an empty text is no header."""
    var _plain: Bool
    var _log: List[String]
    var _content_types: List[String]
    var _accepts: List[String]
    var _manifest_digests: List[String]
    var _manifest_bodies: List[List[UInt8]]

    def __init__(out self, host: String = REGISTRY, plain: Bool = False):
        self.fake = FakeOciRegistry(host.copy())
        self.token = String()
        self.token_basic = String()
        self.refuse_token = False
        self.realm = String()
        self.challenge = None
        self.no_challenge = False
        self.challenge_no_scope = False
        self.challenge_no_service = False
        self.realm_query = False
        self.token_answer = None
        self.token_status = 0
        self.upload_location = None
        self.write_status = 0
        self.status = 0
        self.stored_digest = None
        self._plain = plain
        self._log = List[String]()
        self._content_types = List[String]()
        self._accepts = List[String]()
        self._manifest_digests = List[String]()
        self._manifest_bodies = List[List[UInt8]]()

    def requests(self) -> List[String]:
        """Each request, as `<host> <METHOD> <path> [<Authorization>]`, in the
        order they arrived."""
        return self._log.copy()

    def content_types(self) -> List[String]:
        """The `Content-Type` of each request; empty when it had none."""
        return self._content_types.copy()

    def accepts(self) -> List[String]:
        """The `Accept` of each request; empty when it had none."""
        return self._accepts.copy()

    def tag_digest(self, tag: String) -> String:
        """The digest `tag` names in the repository; empty when it names none."""
        return self.fake.tag_digest(REPO, tag)

    def has_blob(self, digest: Digest) -> Bool:
        """Whether the repository holds the blob `digest`."""
        return self.fake.has_blob(REPO, digest.as_str())

    def has_manifest(self, digest: Digest) -> Bool:
        """Whether the repository holds the manifest `digest`."""
        return self.fake.has_manifest(REPO, digest.as_str())

    def manifest_bytes(self, digest: Digest) -> Optional[List[UInt8]]:
        """The body of the manifest PUT that stored `digest`."""
        for i in range(len(self._manifest_digests)):
            if self._manifest_digests[i] == digest.as_str():
                return self._manifest_bodies[i].copy()
        return None

    def _challenge(self, host: String) -> Optional[String]:
        if self.no_challenge:
            return None
        if self.challenge:
            return self.challenge.value()
        var realm = self.realm.copy()
        if realm.byte_length() == 0:
            var scheme = "https"
            if self._plain:
                scheme = "http"
            realm = scheme + "://" + host + "/token"
            if self.realm_query:
                realm += "?client=js"
        var out = 'Bearer realm="' + realm + '"'
        if not self.challenge_no_service:
            out += ',service="fake-registry"'
        if not self.challenge_no_scope:
            out += ',scope="repository:' + REPO + ':pull"'
        return out^

    def send[RT: Runtime](mut self, var request: OciRequest, mut reactor: Reactor[RT.Sink]) raises -> OciResponse:
        var auth = request.header_value("authorization")
        self._log.append(request.registry + " " + _method_name(request.method) + " " + request.path + " [" + auth + "]")
        self._content_types.append(request.header_value("content-type"))
        self._accepts.append(request.header_value("accept"))
        if self.status != 0:
            return OciResponse(self.status)
        var path = request.path.copy()
        var query = path.find("?").or_else(-1)
        if query >= 0:
            var _cut = String(path[byte=0:query])
            path = _cut^
        if path == "/token":
            if self.token_status != 0:
                return OciResponse(self.token_status)
            if self.token_basic.byte_length() > 0 and auth != self.token_basic:
                return OciResponse(401)
            if self.token_answer:
                return _answer(200, self.token_answer.value())
            return _answer(200, '{"token":"' + self.token + '"}')
        if self.token.byte_length() > 0 and (self.refuse_token or auth != "Bearer " + self.token):
            var denied = OciResponse(401)
            var stated = self._challenge(request.registry)
            if stated:
                denied.with_header("www-authenticate", stated.value())
            return denied^
        if self.write_status != 0 and (request.method == HTTP_METHOD_POST or request.method == HTTP_METHOD_PUT):
            return OciResponse(self.write_status)
        var is_manifest_put = request.method == HTTP_METHOD_PUT and path.find("/manifests/").or_else(-1) >= 0
        var is_start = request.method == HTTP_METHOD_POST
        var body = request.body.copy()
        self.fake.host = request.registry.copy()
        var response = self.fake.send[RT](request^, reactor)
        if is_manifest_put and response.status >= 200 and response.status <= 299:
            self._manifest_digests.append(Digest.of(body).as_str())
            self._manifest_bodies.append(body^)
            if self.stored_digest:
                return _without(response, "docker-content-digest", self.stored_digest)
        if is_start and self.upload_location and response.status >= 200 and response.status <= 299:
            return _without(response, "location", self.upload_location)
        return response^
