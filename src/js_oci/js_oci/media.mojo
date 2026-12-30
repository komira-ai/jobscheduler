# =============================================================================
# media.mojo: media types of the formats this client reads and the artifact
# types it knows (the `media` module of crates/js-oci/src/manifest.rs).
# =============================================================================

comptime OCI_MANIFEST: String = "application/vnd.oci.image.manifest.v1+json"
"""An OCI image manifest."""
comptime OCI_INDEX: String = "application/vnd.oci.image.index.v1+json"
"""An OCI image index, refused by a bundle."""
comptime DOCKER_LIST: String = "application/vnd.docker.distribution.manifest.list.v2+json"
"""A Docker manifest list, refused by a bundle."""
comptime OCI_CONFIG: String = "application/vnd.oci.image.config.v1+json"
"""An OCI image config."""
comptime LAYER_TAR_GZIP: String = "application/vnd.oci.image.layer.v1.tar+gzip"
"""A gzip tar layer of an image."""
comptime BUNDLE_ARTIFACT_TYPE: String = "application/vnd.komira.js.bundle.v1"
"""The artifact type of a bundle."""
comptime BUNDLE_CONFIG: String = "application/vnd.komira.js.bundle.config.v1+json"
"""The config of a bundle."""
comptime BUNDLE_LAYER_TAR_ZSTD: String = "application/vnd.komira.js.bundle.layer.v1.tar+zstd"
"""A zstd-compressed tar layer of a bundle."""
comptime BUNDLE_LAYER_TAR: String = "application/vnd.komira.js.bundle.layer.v1.tar"
"""An uncompressed tar layer of a bundle."""
