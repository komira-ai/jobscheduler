# =============================================================================
# unpacker.mojo: the extractor the store calls, as an injected trait.
#
# Rust's store calls `js_bundle::unpack_layer(blob, encoding, root, diff_id,
# limits)` and uses only whether it failed. The Mojo extractor of js_bundle is
# step J33's, so the store takes it as a value of a type that implements
# `Unpacker`, with the one method that call is.
#
# Differences from the Rust call: the blob and the stage are named by path (the
# store has the blob on disk in `tmp/` and the stage in `stage/`, both its
# own), not by open descriptors; the extractor opens them. The answer is
# nothing: the store never used the extractor's answer.
# =============================================================================

from js_bundle import DiffId, LayerEncoding, Limits


struct UnpackError(Copyable, Equatable, Movable, Writable):
    """The layer was refused or could not be extracted. It writes its message;
    the store's error writes `layer: <message>`."""

    var message: String
    """Why."""

    def __init__(out self, var message: String):
        self.message = message^

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


trait Unpacker(Deinitable, Movable):
    """Extracts a layer blob into a directory."""

    def unpack_layer(
        mut self,
        blob: String,
        encoding: LayerEncoding,
        stage: String,
        diff_id: DiffId,
        limits: Limits,
    ) raises UnpackError:
        """Extracts the layer stored in the file `blob` as `encoding` into the
        empty directory `stage`, under `limits`, and checks that its
        uncompressed tar is the one `diff_id` names. Raises when the layer
        breaks a rule, is not the one the diff id names, or cannot be written."""
        ...
