# =============================================================================
# load.mojo: finding a bundle in a layout and reading it the way an agent would: the manifest and the config come
# through `Layout`, which checks digests, media types and limits.
#
# The port of crates/js-bundle-cli/src/bundle.rs.
# =============================================================================

from json import parse_json_bytes

from js_bundle import BundleConfig
from js_oci import Digest, Kind, Layout, Manifest, fetch_config

from ._fs import join_path, read_regular
from .command import LayoutArgs
from .error import BundleError

comptime _MAX_INDEX_BYTES: Int = 4 << 20
"""The most bytes of `index.json` read, the same cap the layout reader puts on it."""


struct Loaded(Movable):
    """A bundle read from a layout."""

    var layout: Layout
    """The layout it was read from."""
    var manifest: Manifest
    """Its manifest, checked as a bundle's."""
    var config: BundleConfig
    """Its config, parsed and validated."""

    def __init__(out self, var layout: Layout, var manifest: Manifest, var config: BundleConfig):
        """A bundle read from `layout`."""
        self.layout = layout^
        self.manifest = manifest^
        self.config = config^


def _json_reason(why: String) -> String:
    """The reason of komira's JSON error, without the package's name."""
    if why.startswith("JsonError: "):
        return String(why[byte = 11 : why.byte_length()])
    return why.copy()


def _listed_digests(layout: String) raises BundleError -> List[String]:
    """The digests `index.json` of `layout` lists, in order."""
    var path = join_path(layout, "index.json")
    var bytes = read_regular(path, _MAX_INDEX_BYTES)
    var digests = List[String]()
    var reason = String()
    try:
        var root = parse_json_bytes(bytes)
        if not root.is_object() or not root.has("manifests"):
            reason = "missing field `manifests`"
        else:
            var manifests = root.get("manifests")
            if not manifests.is_array():
                reason = "invalid type: expected a sequence for `manifests`"
            else:
                for i in range(manifests.array_len()):
                    var entry = manifests.element_at(i)
                    if not entry.is_object() or not entry.has("digest") or not entry.get("digest").is_string():
                        reason = "missing field `digest`"
                        break
                    digests.append(entry.get("digest").as_string())
    except e:
        reason = _json_reason(String(e))
    if reason.byte_length() > 0:
        raise BundleError.json(reason)
    return digests^


def _select(args: LayoutArgs) raises BundleError -> Digest:
    """The manifest digest to read: the one given, or the only one `index.json` lists."""
    var text = String()
    if args.digest:
        text = args.digest.value()
    else:
        var listed = _listed_digests(args.layout)
        if len(listed) != 1:
            raise BundleError.ambiguous(len(listed))
        text = listed[0].copy()
    try:
        return Digest.parse(text)
    except e:
        raise BundleError.plain(String(e))


def _open_layout(root: String) raises BundleError -> Layout:
    try:
        return Layout.open(root)
    except e:
        raise BundleError.plain(String(e))


def _fetch_manifest(layout: Layout, digest: Digest, kind: Kind) raises BundleError -> Manifest:
    try:
        return layout.fetch_manifest(digest, kind)
    except e:
        raise BundleError.plain(String(e))


def _fetch_config(layout: Layout, manifest: Manifest, kind: Kind) raises BundleError -> List[UInt8]:
    try:
        return fetch_config(layout, manifest, kind)
    except e:
        raise BundleError.plain(String(e))


def _parse_config(bytes: List[UInt8]) raises BundleError -> BundleConfig:
    try:
        return BundleConfig.parse(Span(bytes))
    except e:
        raise BundleError.config(String(e))


def load_bundle(args: LayoutArgs) raises BundleError -> Loaded:
    """Reads the bundle `args` names: its manifest (of the bundle kind) and its config (parsed and validated), which
    must describe as many layers as the manifest lists."""
    var layout = _open_layout(args.layout)
    var digest = _select(args)
    var kind = Kind.bundle()
    var manifest = _fetch_manifest(layout, digest, kind)
    var config = _parse_config(_fetch_config(layout, manifest, kind))
    if len(manifest.layers()) != len(config.layers):
        raise BundleError.layer_count(len(manifest.layers()), len(config.layers))
    return Loaded(layout^, manifest^, config^)
