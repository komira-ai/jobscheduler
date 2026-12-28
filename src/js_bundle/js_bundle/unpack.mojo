# =============================================================================
# unpack.mojo: the ceilings a layer is extracted under.
#
# The port of `Limits` and `END_BLOCKS` of crates/js-bundle/src/unpack.rs. The
# extractor (`unpack_layer`, `unpack_tar`) stays for step J33. The Rust
# `Limits` has no `Default`; `DEFAULT_MODEL_BYTES` (tree.rs) is the default of
# its `model_bytes`.
# =============================================================================

# The two zero blocks that end a tar stream: two tar blocks of 512 bytes.
comptime END_BLOCKS: UInt64 = 2 * 512


@fieldwise_init
struct Limits(ImplicitlyCopyable, Copyable, Equatable, Movable):
    """The ceilings a layer is extracted under, from its config."""

    # The most entries (directories, files and symlinks).
    var entries: UInt64
    # The most bytes of the tar stream before its end blocks, which is also the
    # most bytes of regular files. The whole raw stream, every byte after the
    # end marker included, may not pass this plus the two end blocks.
    var bytes: UInt64
    # The most bytes the model of the tree may hold, as charged: 192 bytes per
    # entry plus every path twice and every symlink target once.
    var model_bytes: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.entries == other.entries and self.bytes == other.bytes and self.model_bytes == other.model_bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
