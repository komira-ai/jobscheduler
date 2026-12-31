# =============================================================================
# _layout_out.mojo: writing an OCI image-layout directory: `oci-layout`, `index.json` and `blobs/sha256/<hex>`.
#
# The port of crates/js-bundle-cli/src/layout.rs. Every document is written with its members in a fixed order, so the
# same inputs give the same bytes. The layout is built in `.NAME.partial` beside the directory asked for and renamed
# over it, so a failure at any point leaves neither.
# =============================================================================

from json import write_json_string, write_u64_dec

from js_bundle import media
from js_oci import Digest

from ._fs import make_dir, make_dirs, remove_dir, remove_tree, rename, write_file
from .error import BundleError

comptime _INDEX_TYPE = "application/vnd.oci.image.index.v1+json"
comptime _MARKER = '{"imageLayoutVersion":"1.0.0"}'


struct Blob(Copyable, Movable):
    """A blob to store: its digest and bytes."""

    var digest: Digest
    """The digest of `bytes`."""
    var bytes: List[UInt8]
    """The blob."""

    def __init__(out self, var bytes: List[UInt8]):
        """A blob of `bytes`, hashing them."""
        self.digest = Digest.of(bytes)
        self.bytes = bytes^


def _raw(mut buf: List[UInt8], text: String):
    buf.extend(Span(text.as_bytes()))


def _quoted(mut buf: List[UInt8], text: String):
    write_json_string(buf, text)


def _descriptor(mut buf: List[UInt8], media_type: String, blob: Blob):
    """`{"mediaType":..,"digest":..,"size":N}`."""
    _raw(buf, '{"mediaType":')
    _quoted(buf, media_type)
    _raw(buf, ',"digest":')
    _quoted(buf, blob.digest.as_str())
    _raw(buf, ',"size":')
    write_u64_dec(buf, UInt64(len(blob.bytes)))
    _raw(buf, "}")


def _manifest_bytes(config: Blob, layers: List[Blob], keys: List[String], values: List[String]) -> List[UInt8]:
    """The manifest document: its members in the order of the Rust struct, `annotations` only when there are any."""
    var buf = List[UInt8]()
    _raw(buf, '{"schemaVersion":2,"mediaType":')
    _quoted(buf, String(media.MANIFEST))
    _raw(buf, ',"artifactType":')
    _quoted(buf, String(media.ARTIFACT_TYPE))
    _raw(buf, ',"config":')
    _descriptor(buf, String(media.CONFIG), config)
    _raw(buf, ',"layers":[')
    for i in range(len(layers)):
        if i > 0:
            _raw(buf, ",")
        _descriptor(buf, String(media.LAYER_TAR_ZSTD), layers[i])
    _raw(buf, "]")
    if len(keys) > 0:
        _raw(buf, ',"annotations":{')
        for i in range(len(keys)):
            if i > 0:
                _raw(buf, ",")
            _quoted(buf, keys[i])
            _raw(buf, ":")
            _quoted(buf, values[i])
        _raw(buf, "}")
    _raw(buf, "}")
    return buf^


def _index_bytes(manifest: Blob) -> List[UInt8]:
    """The index document: one manifest."""
    var buf = List[UInt8]()
    _raw(buf, '{"schemaVersion":2,"mediaType":')
    _quoted(buf, String(_INDEX_TYPE))
    _raw(buf, ',"manifests":[{"mediaType":')
    _quoted(buf, String(media.MANIFEST))
    _raw(buf, ',"digest":')
    _quoted(buf, manifest.digest.as_str())
    _raw(buf, ',"size":')
    write_u64_dec(buf, UInt64(len(manifest.bytes)))
    _raw(buf, ',"artifactType":')
    _quoted(buf, String(media.ARTIFACT_TYPE))
    _raw(buf, "}]}")
    return buf^


def _staged_name(dir: String) -> String:
    """`dir` with its last component `c` replaced by `.c.partial` (Rust's `with_file_name`)."""
    var trimmed = dir.copy()
    while trimmed.byte_length() > 1 and trimmed.endswith("/"):
        var shorter = String(trimmed[byte = 0 : trimmed.byte_length() - 1])
        trimmed = shorter^
    var slash = trimmed.rfind("/").or_else(-1)
    if slash < 0:
        return "." + trimmed + ".partial"
    var parent = String(trimmed[byte = 0 : slash + 1])
    var name = String(trimmed[byte = slash + 1 : trimmed.byte_length()])
    return parent + "." + name + ".partial"


def _fill(staged: String, config: Blob, layers: List[Blob], manifest: Blob, index: List[UInt8]) raises BundleError:
    """Writes the layout into the directory `staged`."""
    var blobs = staged + "/blobs/sha256"
    make_dirs(blobs)
    for i in range(len(layers)):
        write_file(blobs + "/" + layers[i].digest.hex(), Span(layers[i].bytes))
    write_file(blobs + "/" + config.digest.hex(), Span(config.bytes))
    write_file(blobs + "/" + manifest.digest.hex(), Span(manifest.bytes))
    var marker = String(_MARKER)
    write_file(staged + "/oci-layout", marker.as_bytes())
    write_file(staged + "/index.json", Span(index))


def write_layout(
    dir: String, config: Blob, layers: List[Blob], keys: List[String], values: List[String]
) raises BundleError -> Digest:
    """Makes the layout directory `dir` (which must not exist) holding the bundle of `config` and `layers`, with the
    manifest annotations `keys` and `values` (sorted by key), and returns the digest of its manifest. A failure at any
    point leaves neither `dir` nor its staging directory."""
    var manifest = Blob(_manifest_bytes(config, layers, keys, values))
    var index = _index_bytes(manifest)
    # `dir` is claimed first (an existing one is refused), the layout is built beside it and renamed over the claim.
    make_dir(dir)
    var staged = _staged_name(dir)
    try:
        make_dir(staged)
    except e:
        # The staging name was taken or cannot be made: nothing of it is ours to remove.
        _ = remove_dir(dir)
        raise e^
    try:
        _fill(staged, config, layers, manifest, index)
        rename(staged, dir)
    except e:
        # Best effort: both were made by this run, above.
        _ = remove_tree(staged)
        _ = remove_dir(dir)
        raise e^
    return manifest.digest.copy()
