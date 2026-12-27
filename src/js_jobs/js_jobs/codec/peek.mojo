# =============================================================================
# peek.mojo: a look at a job row's labels (tag 20, `JOB_LABELS`) and client
# (tag 42, `JOB_CLIENT`) before the row is decoded: a listing passes over the
# rows its filter rules out by these two fields and decodes only the rest.
#
# Port of crates/js-jobs/src/codec/peek.rs.
#
# The look walks the row's fields as `decode_job` does (a format byte, then each
# tag, length and value). It reads a row only when the format byte is one of a
# job row's, no field runs past the row and nothing follows the last one, the
# label and client tags each appear at most once, and the label map's items pair
# up. It does not check the other tags for repeats, which decoding refuses: such
# a row is read, and a filter that rules it out passes over it undecoded.
# Anything else (an empty row, a later build's format byte, a field cut short, a
# label or client tag written twice, a label map of an odd number of items) is no
# look at all, so a listing decodes the row and answers it as decoding does. A
# row without the label tag has no labels, and one without the client tag has no
# client, as decoding reads them.
#
# Differences from the Rust code:
# - `Peek` holds copies of the label pairs and the client's bytes; Rust borrows
#   them from the row.
# - Rust's test-only `DECODES` thread-local, which `decode_job` bumps and
#   `decodes()` reads, is not here: this module decodes nothing, so it has no
#   count to keep. The decode counter is in the store's shared state, and the
#   decode counting is `job_row.decode_job`'s.
# =============================================================================

from .core import BytePair, FORMAT, pairs_of
from .tags import JOB_CLIENT, JOB_LABELS
from .rootfs_fields import FORMAT_NO_IMAGE


struct Peek(Copyable, Movable):
    """The labels and client a job row holds: each label's key and value, and
    the client's name, as bytes."""

    # The label map's keys and values.
    var labels: List[BytePair]
    # The client's name, when the row has one.
    var _client: Optional[List[UInt8]]

    def __init__(
        out self, var labels: List[BytePair], var client: Optional[List[UInt8]]
    ):
        self.labels = labels^
        self._client = client^

    def label(self, key: String) -> Optional[List[UInt8]]:
        """The value of the label `key`; `None` when the row has no such
        label."""
        var wanted = List[UInt8]()
        wanted.extend(Span(key.as_bytes()))
        for i in range(len(self.labels)):
            if self.labels[i].key == wanted:
                return Optional[List[UInt8]](self.labels[i].value.copy())
        return None

    def client(self) -> Optional[List[UInt8]]:
        """The name of the client that submitted the job; `None` for a job
        recorded with none."""
        return self._client.copy()


def _labels_of(value: Optional[List[UInt8]]) -> Optional[List[BytePair]]:
    """The label pairs of a label value; `None` when its items do not pair up.
    No value is no labels."""
    if not value:
        return Optional[List[BytePair]](List[BytePair]())
    try:
        return Optional[List[BytePair]](pairs_of(JOB_LABELS, value.value()))
    except:
        return None


def peek_job(row: List[UInt8]) -> Optional[Peek]:
    """The labels and client of the job row `row`, or `None` when its framing
    does not parse as a job row's (the module docs)."""
    var n = len(row)
    if n == 0:
        return None
    var format = row[0]
    if format < FORMAT or format > FORMAT_NO_IMAGE:
        return None
    var labels = Optional[List[UInt8]]()
    var client = Optional[List[UInt8]]()
    var pos = 1
    while n - pos >= 2:
        var tag = (UInt16(row[pos]) << 8) | UInt16(row[pos + 1])
        pos += 2
        if n - pos < 4:
            return None
        var length = 0
        for i in range(4):
            length = (length << 8) | Int(row[pos + i])
        pos += 4
        if n - pos < length:
            return None
        if tag == JOB_LABELS:
            if labels:
                return None
            labels = Optional[List[UInt8]](List[UInt8](row[pos : pos + length]))
        elif tag == JOB_CLIENT:
            if client:
                return None
            client = Optional[List[UInt8]](List[UInt8](row[pos : pos + length]))
        pos += length
    if pos != n:
        return None
    var pairs = _labels_of(labels)
    if not pairs:
        return None
    return Optional[Peek](Peek(pairs.take(), client^))
