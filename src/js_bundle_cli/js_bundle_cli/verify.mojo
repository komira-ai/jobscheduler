# =============================================================================
# verify.mojo: `verify`: a bundle, checked as an agent would take it, layer by layer.
#
# The port of crates/js-bundle-cli/src/verify.rs. `load` reads the manifest and the config (digests, kind, media
# types, limits, the config's rules). Each layer is then fetched with its length and digest checked, and extracted by
# the same extractor an agent's helper runs into a scratch directory, under the ceilings the config declares: that
# checks the layer's diff id and every path, mode, symlink and entry rule of a tree. The scratch directory is made
# here and removed when the command ends, whatever the result.
# =============================================================================

from js_bundle import DEFAULT_MODEL_BYTES, LayerEncoding, Limits, unpack_layer
from js_oci import ListSink

from ._fs import join_path, make_dir, open_directory, remove_tree
from .command import VerifyArgs
from .error import BundleError
from .load import Loaded, load_bundle
from .services import Output, put


def _extract_layer(loaded: Loaded, index: Int, scratch: String) raises BundleError:
    """Fetches layer `index` and extracts it into a new directory of `scratch`."""
    var blobs = loaded.manifest.layers()
    var layer = loaded.config.layers[index].copy()
    var encoding = LayerEncoding.from_media_type(blobs[index].media_type())
    if not encoding:
        raise BundleError.layer_type()
    var sink = ListSink()
    try:
        loaded.layout.fetch_blob(blobs[index], sink)
    except e:
        raise BundleError.plain(String(e))
    var dir = join_path(scratch, String(index))
    make_dir(dir)
    var root = open_directory(dir)
    var limits = Limits(layer.entries, layer.uncompressed_bytes, DEFAULT_MODEL_BYTES)
    try:
        _ = unpack_layer(Span(sink.bytes), encoding.value(), root.raw(), layer.diff_id, limits)
    except e:
        raise BundleError.layer(index, layer.tree.as_str(), String(e))
    # the descriptor must outlive the extraction above: a value is destroyed after its last use
    _ = root.is_valid()


def _extract_all(loaded: Loaded, scratch: String) raises BundleError:
    for index in range(len(loaded.manifest.layers())):
        _extract_layer(loaded, index, scratch)


def run_verify[O: Output](args: VerifyArgs, mut stdout: O) raises BundleError:
    """Checks the bundle `args` names and prints `verified <digest> (<n> layers)`. The scratch directory is made here
    (one that exists is refused and left alone) and removed on every path after that."""
    var loaded = load_bundle(args.source)
    make_dir(args.scratch)
    var failure = Optional[BundleError](None)
    try:
        _extract_all(loaded, args.scratch)
    except e:
        failure = Optional[BundleError](e^)
    # Best effort: the directory is ours and holds only what the extractor wrote.
    _ = remove_tree(args.scratch)
    if failure:
        var error = failure.take()
        raise error^
    var summary = "verified " + loaded.manifest.digest().as_str() + " (" + String(len(loaded.manifest.layers())) + " layers)\n"
    try:
        put(stdout, summary)
    except e:
        raise BundleError.plain(String(e))
