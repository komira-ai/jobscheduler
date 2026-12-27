# =============================================================================
# file_fields.mojo: the file fields of a job row.
#
# The port of crates/js-jobs/src/codec/file_fields.rs: tag 19, the files'
# contents while the job is live, or tag 44, the SHA-256 of each once it has
# ended (`JobFiles`). A row holds one of them; a row written before tag 44 holds
# tag 19 alone and reads as live files, whatever the job's state.
#
# Differences from the Rust code:
# - The tags are `JOB_FILES` and `JOB_FILE_DIGESTS` (of `tags.mojo`), and the
#   entries of a map are in an `OrderedMap`.
# =============================================================================

from .._ordered import OrderedMap
from ..files import FileDigest, JobFiles
from .core import Fields, Writer, bytes_map_of, pairs_of, text_of
from .error import DecodeError
from .tags import JOB_FILES, JOB_FILE_DIGESTS


def put_files(mut row: Writer, files: JobFiles):
    """Puts `files` in `row`: the contents under `JOB_FILES`, or the digests
    under `JOB_FILE_DIGESTS`, never both."""
    if files.is_contents():
        row.put_bytes_map(JOB_FILES, files.contents_map)
        return
    var digests = OrderedMap[String, List[UInt8]]()
    for i in range(len(files.digest_map)):
        _ = digests.insert(
            files.digest_map.key_at(i), files.digest_map.value_at(i).bytes()
        )
    row.put_bytes_map(JOB_FILE_DIGESTS, digests)


def _digests_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> OrderedMap[String, FileDigest]:
    """A map of text to 32 bytes. `BadLength` for a value of another width
    (before its key is read), `NotUtf8` for a key, `BadValue` for a malformed
    map or a name twice."""
    var pairs = pairs_of(tag, value)
    var out = OrderedMap[String, FileDigest]()
    for i in range(len(pairs)):
        if len(pairs[i].value) != 32:
            raise DecodeError.bad_length(tag)
        var name = text_of(tag, pairs[i].key)
        _ = out.insert(name^, FileDigest.from_bytes(pairs[i].value))
    if len(out) != len(pairs):
        raise DecodeError.bad_value(tag)
    return out^


def take_files(mut fields: Fields) raises DecodeError -> JobFiles:
    """The files of a row: the contents of `JOB_FILES`, or the digests of
    `JOB_FILE_DIGESTS`. A build before the digests that rewrote a row holding
    them read no files and wrote an empty `JOB_FILES` beside them, which reads
    as the digests; contents beside digests are refused (`BadValue` of
    `JOB_FILES`), since no build writes them."""
    var contents = fields.opt_bytes_map(JOB_FILES)
    var raw = fields.take_raw(JOB_FILE_DIGESTS)
    if not raw:
        if contents:
            return JobFiles.of_contents(contents.take())
        return JobFiles()
    var digests = _digests_of(JOB_FILE_DIGESTS, raw.value())
    if contents is not None and len(contents.value()) != 0:
        raise DecodeError.bad_value(JOB_FILES)
    return JobFiles.of_digests(digests^)
