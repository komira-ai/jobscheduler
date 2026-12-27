# =============================================================================
# media.mojo: the media types of a bundle (format section 1.1) and the layer
# encoding they name.
#
# The port of crates/js-bundle/src/media.rs. Rust's `media::LAYER_TAR_ZSTD`
# is `media.LAYER_TAR_ZSTD` here. They are on the wire and in registries, so
# changing one is a format break.
# =============================================================================

# The artifact type of a bundle manifest.
comptime ARTIFACT_TYPE: StaticString = "application/vnd.komira.js.bundle.v1"
# The media type of the config blob.
comptime CONFIG: StaticString = "application/vnd.komira.js.bundle.config.v1+json"
# A layer that is a zstd-compressed tar of one tree.
comptime LAYER_TAR_ZSTD: StaticString = "application/vnd.komira.js.bundle.layer.v1.tar+zstd"
# A layer that is an uncompressed tar of one tree.
comptime LAYER_TAR: StaticString = "application/vnd.komira.js.bundle.layer.v1.tar"
# The OCI image manifest media type a bundle manifest carries.
comptime MANIFEST: StaticString = "application/vnd.oci.image.manifest.v1+json"


struct LayerEncoding(ImplicitlyCopyable, Copyable, Comparable, Equatable, Movable):
    """How a layer's bytes are stored."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # A zstd-compressed tar.
    comptime TarZstd = LayerEncoding(_v=0)
    # A plain tar.
    comptime Tar = LayerEncoding(_v=1)

    @staticmethod
    def from_media_type(media_type: String) -> Optional[LayerEncoding]:
        """The encoding a layer media type names; empty for any other type,
        including the generic OCI layer types, which a bundle never uses (a
        generic tool might unpack them as a root filesystem)."""
        if media_type == LAYER_TAR_ZSTD:
            return Self.TarZstd
        if media_type == LAYER_TAR:
            return Self.Tar
        return None

    def media_type(self) -> StaticString:
        """The media type of a layer stored this way."""
        if self == Self.TarZstd:
            return LAYER_TAR_ZSTD
        return LAYER_TAR

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v
