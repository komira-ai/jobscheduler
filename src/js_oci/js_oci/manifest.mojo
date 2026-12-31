# =============================================================================
# manifest.mojo: reading a manifest and a config: checked against the digest
# the artifact is pinned by, and against what the caller's `Kind` of artifact
# takes.
#
# The port of the items of crates/js-oci/src/manifest.rs that `Kind.bundle()`
# reaches. What differs from Rust: the words of a JSON refusal come from
# komira's `json` (no line and column of serde's), and a field of the wrong
# JSON type is named by its key.
# =============================================================================

from json import JsonValue, parse_json_bytes

from .media import (
    BUNDLE_ARTIFACT_TYPE,
    BUNDLE_CONFIG,
    BUNDLE_LAYER_TAR,
    BUNDLE_LAYER_TAR_ZSTD,
    DOCKER_LIST,
    OCI_INDEX,
    OCI_MANIFEST,
)
from .digest import Digest
from .error import (
    OciError,
    artifact_type_error,
    index_error,
    malformed_error,
    manifest_digest_error,
    platform_error,
    too_large_error,
    unsupported_error,
)
from .text import clip, escape, shown

comptime _MIB: UInt64 = 1 << 20
comptime _GIB: UInt64 = 1 << 30


struct Limits(Copyable, Equatable, Movable):
    """What a pull may read, so a wrong pin or a hostile registry cannot fill
    the memory or the disk of a host."""

    var manifest: UInt64
    """The manifest, in bytes."""
    var config: UInt64
    """The config blob, in bytes."""
    var layers: Int
    """The layers of an artifact."""
    var total_bytes: UInt64
    """The sum of the config's and the layers' sizes, as the manifest declares them."""

    def __init__(out self, manifest: UInt64, config: UInt64, layers: Int, total_bytes: UInt64):
        self.manifest = manifest
        self.config = config
        self.layers = layers
        self.total_bytes = total_bytes

    def __eq__(self, other: Self) -> Bool:
        return (
            self.manifest == other.manifest
            and self.config == other.config
            and self.layers == other.layers
            and self.total_bytes == other.total_bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Kind(Copyable, Movable):
    """A kind of artifact: what its manifest, config and layers may be, which
    platform it is for, and how much of it may be read. A manifest of another
    kind is refused."""

    var _manifest_types: List[String]
    var _artifact_type: Optional[String]
    var _config_types: List[String]
    var _layer_types: List[String]
    var _os: String
    var _architecture: String
    var _platform_stated: Bool
    var limits: Limits
    """What may be read."""

    def __init__(out self):
        self._manifest_types = List[String]()
        self._artifact_type = None
        self._config_types = List[String]()
        self._layer_types = List[String]()
        self._os = String()
        self._architecture = String()
        self._platform_stated = False
        self.limits = Limits(0, 0, 0, 0)

    @staticmethod
    def bundle() -> Kind:
        """A bundle: an OCI manifest of the bundle artifact type for
        darwin/arm64, whose config states its platform, with at most 32
        layers and 16 GiB."""
        var kind = Kind()
        kind._manifest_types.append(OCI_MANIFEST)
        kind._artifact_type = String(BUNDLE_ARTIFACT_TYPE)
        kind._config_types.append(BUNDLE_CONFIG)
        kind._layer_types.append(BUNDLE_LAYER_TAR_ZSTD)
        kind._layer_types.append(BUNDLE_LAYER_TAR)
        kind._os = "darwin"
        kind._architecture = "arm64"
        kind._platform_stated = True
        kind.limits = Limits(4 * _MIB, _MIB, 32, 16 * _GIB)
        return kind^

    def accept(self) -> String:
        """The `Accept` header of a manifest request: the types this kind
        takes, and the index types too, so a refusing kind gets an index back
        and says so, rather than getting a 404."""
        var out = String()
        for t in self._manifest_types:
            out += t + ", "
        return out + OCI_INDEX + ", " + DOCKER_LIST


struct Descriptor(Copyable, Equatable, Movable):
    """A blob a manifest names. The only descriptors there are come out of a
    `Manifest` that passed the checks of its `Kind`, so the kind's media types
    and limits hold for every blob that is fetched."""

    var _media_type: String
    var _digest: Digest
    var _size: UInt64

    def __init__(out self, var media_type: String, var digest: Digest, size: UInt64):
        self._media_type = media_type^
        self._digest = digest^
        self._size = size

    def media_type(self) -> String:
        """The blob's media type."""
        return self._media_type.copy()

    def digest(self) -> Digest:
        """The blob's digest."""
        return self._digest.copy()

    def size(self) -> UInt64:
        """The blob's length in bytes."""
        return self._size

    def __eq__(self, other: Self) -> Bool:
        return (
            self._media_type == other._media_type
            and self._digest == other._digest
            and self._size == other._size
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Manifest(Copyable, Movable):
    """A manifest that passed the checks of its `Kind`."""

    var _digest: Digest
    var _bytes: List[UInt8]
    var _media_type: Optional[String]
    var _artifact_type: Optional[String]
    var _config: Descriptor
    var _layers: List[Descriptor]
    var _keys: List[String]
    var _values: List[String]

    def __init__(
        out self,
        var digest: Digest,
        var bytes: List[UInt8],
        var media_type: Optional[String],
        var artifact_type: Optional[String],
        var config: Descriptor,
        var layers: List[Descriptor],
        var keys: List[String],
        var values: List[String],
    ):
        self._digest = digest^
        self._bytes = bytes^
        self._media_type = media_type^
        self._artifact_type = artifact_type^
        self._config = config^
        self._layers = layers^
        self._keys = keys^
        self._values = values^

    def digest(self) -> Digest:
        """The digest the manifest's bytes were pinned by."""
        return self._digest.copy()

    def bytes(self) -> List[UInt8]:
        """The manifest exactly as received: it hashes to `digest`, so these
        are the bytes to store."""
        return self._bytes.copy()

    def media_type(self) -> String:
        """The media type to store the manifest under: the one it states, or
        an OCI image manifest's when it states none."""
        if self._media_type:
            return self._media_type.value()
        return String(OCI_MANIFEST)

    def artifact_type(self) -> Optional[String]:
        """The `artifactType` the manifest states, if it does."""
        return self._artifact_type.copy()

    def config(self) -> Descriptor:
        """The config blob."""
        return self._config.copy()

    def layers(self) -> List[Descriptor]:
        """The layers, in the manifest's order."""
        return self._layers.copy()

    def annotation_keys(self) -> List[String]:
        """The keys of the manifest's annotations, sorted; none if it has none."""
        return self._keys.copy()

    def annotation(self, key: String) -> Optional[String]:
        """The annotation `key`, if the manifest has it."""
        for i in range(len(self._keys)):
            if self._keys[i] == key:
                return self._values[i].copy()
        return None


# ---- the document ----


struct _Wire(Copyable, Movable):
    var media_type: String
    var digest: String
    var size: UInt64
    var has_urls: Bool

    def __init__(out self, var media_type: String, var digest: String, size: UInt64, has_urls: Bool):
        self.media_type = media_type^
        self.digest = digest^
        self.size = size
        self.has_urls = has_urls


struct _Document(Movable):
    var schema_version: Optional[UInt64]
    var media_type: Optional[String]
    var artifact_type: Optional[String]
    var has_manifests: Bool
    var config: Optional[_Wire]
    var layers: Optional[List[_Wire]]
    var keys: List[String]
    var values: List[String]

    def __init__(out self):
        self.schema_version = None
        self.media_type = None
        self.artifact_type = None
        self.has_manifests = False
        self.config = None
        self.layers = None
        self.keys = List[String]()
        self.values = List[String]()


def _present(obj: JsonValue, key: String) -> Bool:
    """Whether the object has `key` with a value that is not null."""
    if not obj.has(key):
        return False
    try:
        return not obj.get(key).is_null()
    except:
        return False


def _text_of(obj: JsonValue, key: String) raises -> Optional[String]:
    """The string `key` holds: none when it is absent or null."""
    if not _present(obj, key):
        return None
    var v = obj.get(key)
    if not v.is_string():
        raise Error("invalid type for `" + key + "`, expected a string")
    return v.as_string()


def _u64_of(v: JsonValue, key: String) raises -> UInt64:
    """The non-negative integer `v` holds."""
    if not (v.is_number() and v.is_integral_number()):
        raise Error("invalid type for `" + key + "`, expected u64")
    try:
        return v.as_uint64()
    except:
        raise Error("invalid value for `" + key + "`, expected u64")


def _wire(v: JsonValue, key: String) raises -> _Wire:
    """A descriptor object."""
    if not v.is_object():
        raise Error("invalid type for `" + key + "`, expected a descriptor")
    var media_type = _text_of(v, "mediaType")
    if not media_type:
        raise Error("missing field `mediaType` in `" + key + "`")
    var digest = _text_of(v, "digest")
    if not digest:
        raise Error("missing field `digest` in `" + key + "`")
    if not _present(v, "size"):
        raise Error("missing field `size` in `" + key + "`")
    var size = _u64_of(v.get("size"), "size")
    var has_urls = False
    if _present(v, "urls"):
        var urls = v.get("urls")
        if not urls.is_array():
            raise Error("invalid type for `urls`, expected a sequence")
        for i in range(urls.array_len()):
            if not urls.element_at(i).is_string():
                raise Error("invalid type for `urls`, expected a string")
        has_urls = urls.array_len() > 0
    return _Wire(media_type.take(), digest.take(), size, has_urls)


def _read_document(bytes: List[UInt8]) raises -> _Document:
    """The fields of a manifest the checks read; raises the reason when the
    bytes are not JSON of the shape of a manifest."""
    var root = parse_json_bytes(bytes)
    if not root.is_object():
        raise Error("invalid type: expected a manifest object")
    var doc = _Document()
    if _present(root, "schemaVersion"):
        doc.schema_version = _u64_of(root.get("schemaVersion"), "schemaVersion")
    doc.media_type = _text_of(root, "mediaType")
    doc.artifact_type = _text_of(root, "artifactType")
    doc.has_manifests = _present(root, "manifests")
    if _present(root, "config"):
        doc.config = _wire(root.get("config"), "config")
    if _present(root, "layers"):
        var layers = root.get("layers")
        if not layers.is_array():
            raise Error("invalid type for `layers`, expected a sequence")
        var out = List[_Wire]()
        for i in range(layers.array_len()):
            out.append(_wire(layers.element_at(i), "layers"))
        doc.layers = out^
    if _present(root, "annotations"):
        var annotations = root.get("annotations")
        if not annotations.is_object():
            raise Error("invalid type for `annotations`, expected a map")
        for i in range(annotations.num_members()):
            var value = annotations.value_at(i)
            if not value.is_string():
                raise Error("invalid type for annotation `" + annotations.key_at(i) + "`, expected a string")
            _set_annotation(doc.keys, doc.values, annotations.key_at(i), value.as_string())
    return doc^


def _set_annotation(mut keys: List[String], mut values: List[String], key: String, value: String):
    """Puts `key` in the sorted `keys` with its `value` (a later duplicate wins)."""
    for i in range(len(keys)):
        if keys[i] == key:
            values[i] = value.copy()
            return
    var at = len(keys)
    for i in range(len(keys)):
        if key < keys[i]:
            at = i
            break
    keys.insert(at, key.copy())
    values.insert(at, value.copy())


def check_digest(bytes: List[UInt8], pinned: Digest) raises OciError:
    """Refuses `bytes` that do not hash to `pinned`.

    Raises:
        `OciError` of kind `MANIFEST_DIGEST`.
    """
    var actual = Digest.of(bytes)
    if actual == pinned:
        return
    raise manifest_digest_error(pinned.as_str(), actual.as_str())


def _document(bytes: List[UInt8], pinned: Digest) raises OciError -> _Document:
    try:
        return _read_document(bytes)
    except e:
        raise malformed_error(
            "the manifest " + pinned.as_str() + " is not a manifest: " + escape(String(e))
        )


def _contains(list: List[String], text: String) -> Bool:
    for item in list:
        if item == text:
            return True
    return False


def parse_manifest(bytes: List[UInt8], pinned: Digest, kind: Kind) raises OciError -> Manifest:
    """Reads `bytes`, the manifest pinned by `pinned`.

    Raises:
        `OciError` when the bytes do not hash to `pinned`, are an image
        index, state another artifact type than `kind` takes, use a schema,
        media type or layer kind `kind` does not take (foreign layers, layers
        served from elsewhere), are not a manifest, or are beyond `kind`'s
        limits.
    """
    check_digest(bytes, pinned)
    var doc = _document(bytes, pinned)
    var is_index = doc.has_manifests
    if doc.media_type:
        var m = doc.media_type.value()
        if m == OCI_INDEX or m == DOCKER_LIST:
            is_index = True
    if is_index:
        raise index_error(pinned.as_str())
    if not doc.schema_version or doc.schema_version.value() != 2:
        var seen = String("None")
        if doc.schema_version:
            seen = "Some(" + String(doc.schema_version.value()) + ")"
        raise unsupported_error(
            "the manifest " + pinned.as_str() + " has schema version " + seen
            + "; only version 2 is supported"
        )
    if doc.media_type:
        var m = doc.media_type.value()
        if not _contains(kind._manifest_types, m):
            raise unsupported_error("the manifest " + pinned.as_str() + " has media type " + shown(m))
    if kind._artifact_type:
        var want = kind._artifact_type.value()
        var matches = False
        if doc.artifact_type:
            matches = doc.artifact_type.value() == want
        if not matches:
            raise artifact_type_error(want, doc.artifact_type)
    if not doc.config:
        raise malformed_error("the manifest " + pinned.as_str() + " has no config")
    var config = doc.config.take()
    if not _contains(kind._config_types, config.media_type):
        raise unsupported_error("the config has media type " + shown(config.media_type))
    if not doc.layers:
        raise malformed_error("the manifest " + pinned.as_str() + " has no layers")
    var layers = doc.layers.take()
    var limits = kind.limits.copy()
    if len(layers) > limits.layers:
        raise too_large_error("the manifest's " + String(len(layers)) + " layers", UInt64(limits.layers))
    if config.size > limits.config:
        raise too_large_error("the config", limits.config)
    var total = config.size
    for layer in layers:
        total = _saturating_add(total, layer.size)
    if total > limits.total_bytes:
        raise too_large_error("the artifact's blobs", limits.total_bytes)
    for layer in layers:
        var foreign = layer.has_urls or layer.media_type.find("foreign").or_else(-1) >= 0
        if foreign or not _contains(kind._layer_types, layer.media_type):
            raise unsupported_error(
                "the layer " + shown(layer.digest) + " has media type " + shown(layer.media_type)
                + " (or is served from elsewhere than the registry), which is not taken here"
            )
    var descriptors = List[Descriptor]()
    for layer in layers:
        descriptors.append(Descriptor(layer.media_type.copy(), Digest.parse(layer.digest), layer.size))
    var config_descriptor = Descriptor(config.media_type.copy(), Digest.parse(config.digest), config.size)
    return Manifest(
        pinned.copy(),
        bytes.copy(),
        doc.media_type.copy(),
        doc.artifact_type.copy(),
        config_descriptor^,
        descriptors^,
        doc.keys.copy(),
        doc.values.copy(),
    )


def _saturating_add(a: UInt64, b: UInt64) -> UInt64:
    var sum = a + b
    if sum < a:
        return UInt64(0xFFFFFFFFFFFFFFFF)
    return sum


def check_platform(kind: Kind, config: List[UInt8]) raises OciError:
    """Refuses a config whose stated platform is not `kind`'s.

    Raises:
        `OciError` of kind `MALFORMED` for a config that is not JSON, and of
        kind `PLATFORM` for another platform.
    """
    var os_value = Optional[String]()
    var architecture = Optional[String]()
    try:
        var root = parse_json_bytes(config)
        if not root.is_object():
            raise Error("invalid type: expected a config object")
        os_value = _text_of(root, "os")
        architecture = _text_of(root, "architecture")
    except e:
        raise malformed_error("the config is not JSON: " + escape(String(e)))
    var os_ok = _field_ok(os_value, kind._os, kind._platform_stated)
    var arch_ok = _field_ok(architecture, kind._architecture, kind._platform_stated)
    if os_ok and arch_ok:
        return
    raise platform_error(
        kind._os + "/" + kind._architecture,
        _say(os_value) + "/" + _say(architecture),
    )


def _field_ok(have: Optional[String], want: String, stated: Bool) -> Bool:
    if have:
        return have.value() == want
    return not stated


def _say(field: Optional[String]) -> String:
    if field:
        return escape(field.value())
    return String("unstated")
