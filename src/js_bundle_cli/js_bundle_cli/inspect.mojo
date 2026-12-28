# =============================================================================
# inspect.mojo: `inspect`: the manifest and the config of a bundle, as lines.
#
# The port of crates/js-bundle-cli/src/inspect.rs. The bundle is read as `verify` reads it up to the layers: the
# manifest against its digest and kind, the config against its digest and the format's rules. The layers are not
# read; their descriptors are printed.
# =============================================================================

from .command import LayoutArgs
from .error import BundleError
from .load import load_bundle
from .services import Output, put
from .text import escape


def _word(flag: Bool) -> String:
    return "true" if flag else "false"


def _joined(items: List[String], separator: String) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += separator
        out += items[i]
    return out^


def run_inspect[O: Output](args: LayoutArgs, mut stdout: O) raises BundleError:
    """Prints the manifest and the config of the bundle `args` names, one fact to a line."""
    var loaded = load_bundle(args)
    var manifest = loaded.manifest.copy()
    var config = loaded.config.copy()
    var blob = manifest.config()
    var reads = List[String]()
    for read in config.seatbelt.reads:
        reads.append(String(read.as_str()))
    var writable = List[String]()
    for tree in config.writable_trees:
        writable.append(tree.as_str())
    var artifact_type = String()
    var artifact = manifest.artifact_type()
    if artifact:
        artifact_type = artifact.value()
    var lines = List[String]()
    lines.append("manifest " + manifest.digest().as_str())
    lines.append("artifact-type " + artifact_type)
    lines.append(
        "config " + blob.digest().as_str() + " " + blob.media_type() + " " + String(blob.size()) + " bytes"
    )
    lines.append(
        "bundle "
        + config.name
        + " "
        + config.version
        + " "
        + config.os
        + "/"
        + config.architecture
        + " macos>="
        + config.os_version.text()
    )
    lines.append("system-path " + _word(config.system_path))
    lines.append("network " + String(config.seatbelt.network_max.as_str()))
    lines.append("reads " + _joined(reads, " "))
    lines.append("writable-trees " + _joined(writable, " "))
    var blobs = manifest.layers()
    for index in range(len(blobs)):
        var layer = config.layers[index].copy()
        lines.append(
            "layer "
            + String(index)
            + " "
            + layer.tree.as_str()
            + " "
            + blobs[index].digest().as_str()
            + " "
            + String(blobs[index].size())
            + " bytes "
            + blobs[index].media_type()
        )
        lines.append("  diff-id " + layer.diff_id.as_str())
        lines.append("  entries " + String(layer.entries))
        lines.append("  uncompressed-bytes " + String(layer.uncompressed_bytes))
        lines.append("  license " + layer.license)
        lines.append("  source-url " + layer.source_url)
    for key in manifest.annotation_keys():
        var annotation = String()
        var value = manifest.annotation(key)
        if value:
            annotation = value.value()
        lines.append("annotation " + escape(key) + " " + escape(annotation))
    for entry in config.entrypoints:
        lines.append("entrypoint " + entry.name + " " + entry.path.as_str())
    for rule in config.env:
        var values = List[String]()
        for value in rule.values:
            values.append(value.as_str())
        lines.append(
            "env "
            + String(rule.op.as_str())
            + " "
            + rule.name
            + " "
            + _joined(values, ":")
            + " locked="
            + _word(rule.locked)
        )
    for line in lines:
        try:
            put(stdout, line + "\n")
        except e:
            raise BundleError.plain(String(e))
