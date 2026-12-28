# =============================================================================
# files.mojo: files a start delivers to the job.
#
# The port of crates/js-agent-wire/src/files.rs. Per-run secrets such as a
# presigned URL or a grant token, which `JobSpec` has no environment for.
# `RunFile` is not `Equatable` here: nothing of the port compares two.
# =============================================================================

from json import JsonValue

from js_types._debug import debug_quoted

from .check import At, count, distinct_strings, token
from .codec import (
    DecodeError,
    begin_object,
    end_object,
    expect_object,
    put_string,
    req_string,
    text_of,
)
from .error import Rule, ValidationError
from .limits import (
    MAX_RUN_FILE_LEN,
    MAX_RUN_FILE_NAME_LEN,
    MAX_RUN_FILES,
    MAX_RUN_FILES_TOTAL_BYTES,
)
from .refusal import INVALID_FILE


struct RunFile(Copyable, Movable, Writable):
    """One file the agent writes for the job before its container is created.
    The job reads it at `/run/js-files/<name>`; the directory is mounted
    read-only, so the file is `0444` there.

    The contents are secret. `write_to` prints the name and the length of the
    contents and nothing else, so no log line that prints a start can leak
    them."""

    # The file name: `[A-Za-z0-9._-]`, leading alphanumeric, at most
    # `MAX_RUN_FILE_NAME_LEN` bytes (the grammar of a mount root name), and not
    # the name of another file of the same start.
    var name: String
    # The contents, UTF-8 text such as a URL or a token: at most
    # `MAX_RUN_FILE_LEN` bytes, no NUL, and with the other files at most
    # `MAX_RUN_FILES_TOTAL_BYTES`.
    var contents: String

    def __init__(out self, var name: String, var contents: String):
        self.name = name^
        self.contents = contents^

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `{"name": .., "contents": ..}`, both required."""
        expect_object(v, "RunFile")
        return Self(req_string(v, "name"), req_string(v, "contents"))

    def write_json(self, mut buf: List[UInt8]):
        """Writes `{"name":..,"contents":..}`."""
        var sep = begin_object(buf)
        put_string(buf, sep, "name", self.name)
        put_string(buf, sep, "contents", self.contents)
        end_object(buf)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `RunFile { name: "..", contents_len: N, .. }`, as the Rust
        `Debug` does: the name and the length of the contents, never the
        contents."""
        writer.write(
            "RunFile { name: ",
            debug_quoted(self.name),
            ", contents_len: ",
            self.contents.byte_length(),
            ", .. }",
        )


def validate_files(files: List[RunFile]) raises ValidationError:
    """Checks the run files of a start: the count, each name and size, no
    repeated name and the total size. A fault reports field `files` and
    `INVALID_FILE`, and never repeats a name or any contents.

    `JobSpec.validate` calls it; the run API calls it alone so that a bad file
    is answered before the job is built."""
    var at = At("files", INVALID_FILE)
    count(at, len(files), MAX_RUN_FILES)
    var total = 0
    var lowered = List[String]()
    for file in files:
        token(at, file.name, MAX_RUN_FILE_NAME_LEN)
        if file.contents.byte_length() > MAX_RUN_FILE_LEN:
            raise at.fail(Rule.TooLong)
        for b in file.contents.as_bytes():
            if b == 0:
                raise at.fail(Rule.BadChars)
        total += file.contents.byte_length()
        lowered.append(_ascii_lower(file.name))
    if total > MAX_RUN_FILES_TOTAL_BYTES:
        raise at.fail(Rule.TooLong)
    # Compared in lower case: two names that differ only in case are one file
    # on a file system that folds case (a Mac volume), and a reader should not
    # have to tell them apart.
    distinct_strings(at, lowered)


def _ascii_lower(text: String) -> String:
    """`text` with `A-Z` made `a-z`; every other byte is kept. The names it is
    given have passed `token`, so they are ASCII."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        if b >= 0x41 and b <= 0x5A:
            out.append(b + 0x20)
        else:
            out.append(b)
    return text_of(out)
