# =============================================================================
# materialise.mojo: where a tree is in the store.
#
# The port of `tree_path` of crates/js-bundle/src/materialise.rs; the rest of
# that file (resolving a config into a run) stays for step J33. Rust takes a
# `&Path` and returns a `PathBuf`; here both are `String`s, and the join is
# Rust's `Path::join`: no second `/` after a root that ends in one, no leading
# `/` for an empty root.
# =============================================================================

from .names import DiffId


def tree_path(store_root: String, diff_id: DiffId) -> String:
    """The directory of a tree in the store:
    `<store_root>/v1/objects/trees/<hex>`. A function of the store root and the
    diff id, so one bundle has one absolute path on every host that uses the
    same root."""
    var tail = String("v1/objects/trees/", diff_id.hex())
    if store_root.byte_length() == 0:
        return tail
    if store_root.as_bytes()[store_root.byte_length() - 1] == UInt8(ord("/")):
        return store_root + tail
    return store_root + "/" + tail
