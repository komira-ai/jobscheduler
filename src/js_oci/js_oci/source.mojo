# =============================================================================
# source.mojo: where an artifact's bytes come from, and where a blob's bytes
# go, as far as the code that publishes or unpacks it is concerned; and the
# check every blob passes, wherever its bytes come from: the length and the
# digest the manifest declares, applied while the bytes arrive.
#
# The port of crates/js-oci/src/source.rs, the `BlobSink` of client.rs and
# crates/js-oci/src/verify.rs. What differs from Rust: a sink and a source are
# traits used as type parameters (a blocking read, no futures), a sink's
# failure is any raised `Error`, and a longer blob is cut off at the first
# chunk that passes the declared length (that chunk is not written).
# =============================================================================

from crypto import Sha256

from .digest import Digest
from .error import OciError, blob_digest_error, blob_size_error, sink_error
from .manifest import Descriptor, Kind, Manifest, check_platform


trait BlobSink:
    """Where the bytes of a blob go as they arrive. The bytes are not trusted
    while they are written: the length and the digest are checked after the
    last one, and `finish` says so. A sink must treat what it received as
    unverified until `fetch_blob` has returned."""

    def write(mut self, chunk: Span[UInt8, _]) raises:
        """Takes the next `chunk` of the blob; raises when it cannot be stored."""
        ...

    def finish(mut self) raises:
        """Called once, after the last chunk and after the length and digest
        were verified; raises when the blob could not be completed."""
        ...


struct ListSink(BlobSink, Movable):
    """A sink that collects the bytes of a blob in memory."""

    var bytes: List[UInt8]
    """What was written."""
    var finished: Bool
    """Whether `finish` was called."""

    def __init__(out self):
        self.bytes = List[UInt8]()
        self.finished = False

    def write(mut self, chunk: Span[UInt8, _]) raises:
        self.bytes.extend(chunk)

    def finish(mut self) raises:
        self.finished = True


trait BundleSource:
    """A place the bytes of an artifact are read from: a layout directory, or
    a registry."""

    def fetch_manifest(self, digest: Digest, kind: Kind) raises OciError -> Manifest:
        """The manifest `digest` pins, checked as `kind` says."""
        ...

    def fetch_blob[S: BlobSink](self, blob: Descriptor, mut sink: S) raises OciError:
        """Sends the bytes of `blob` to `sink`, counting and hashing them as
        they arrive; `sink` is finished only after the length and digest agree."""
        ...


def fetch_config[S: BundleSource](source: S, manifest: Manifest, kind: Kind) raises OciError -> List[UInt8]:
    """The bytes of the manifest's config, with the platform they state
    checked against `kind`'s."""
    var sink = ListSink()
    source.fetch_blob(manifest.config(), sink)
    check_platform(kind, sink.bytes)
    var bytes = sink.bytes.copy()
    return bytes^


struct Receiving(Movable):
    """A blob arriving: its length and digest are checked as the bytes come."""

    var _digest: Digest
    var _size: UInt64
    var _got: UInt64
    var _hasher: Sha256

    def __init__(out self, blob: Descriptor):
        self._digest = blob.digest()
        self._size = blob.size()
        self._got = 0
        self._hasher = Sha256()

    def _size_error(self) -> OciError:
        return blob_size_error(self._digest.as_str(), self._size, self._got)

    def accept[S: BlobSink](mut self, data: Span[UInt8, _], mut sink: S) raises OciError:
        """Counts and hashes `data`, then hands it to `sink`.

        Raises:
            `OciError` of kind `BLOB_SIZE` when the blob passed its declared
            length, or of kind `SINK` when the sink failed.
        """
        self._got += UInt64(len(data))
        if self._got > self._size:
            raise self._size_error()
        self._hasher.update(data)
        try:
            sink.write(data)
        except e:
            raise sink_error(String(e))

    def finish[S: BlobSink](mut self, mut sink: S) raises OciError:
        """Checks the length and the digest, then finishes `sink`.

        Raises:
            `OciError` of kind `BLOB_SIZE`, `BLOB_DIGEST` or `SINK`.
        """
        if self._got != self._size:
            raise self._size_error()
        var actual = Digest.of_hash(self._hasher)
        if actual != self._digest:
            raise blob_digest_error(self._digest.as_str(), actual.as_str())
        try:
            sink.finish()
        except e:
            raise sink_error(String(e))
