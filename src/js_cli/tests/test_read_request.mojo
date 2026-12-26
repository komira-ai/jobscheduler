# =============================================================================
# test_read_request.mojo: `--request` reading: from a file or from standard
# input (`-`), the source named in every refusal, and the refusals of a text
# that is not JSON or not the call's message, ported from
# `call_bad_json_exit_code_and_stderr_text` of `tests/cli/call.rs`.
# =============================================================================

from std.testing import assert_equal

from js_cli import FileSource, not_a_message, read_request, request_source


struct MemoryFiles(FileSource):
    """Files held in memory: a path with its text, or the words of the error
    reading it; any other path is missing."""

    var paths: List[String]
    var texts: List[String]
    var errors: List[String]

    def __init__(out self):
        self.paths = List[String]()
        self.texts = List[String]()
        self.errors = List[String]()

    def add(mut self, path: String, text: String):
        self.paths.append(path)
        self.texts.append(text)
        self.errors.append(String())

    def add_unreadable(mut self, path: String, why: String):
        self.paths.append(path)
        self.texts.append(String())
        self.errors.append(why)

    def read_text(self, path: String) raises -> String:
        for k in range(len(self.paths)):
            if self.paths[k] == path:
                if self.errors[k] != "":
                    raise Error(self.errors[k])
                return self.texts[k].copy()
        raise Error("No such file or directory (os error 2)")


def _read(path: String, stdin: String, mut files: MemoryFiles) -> String:
    """The text read, or `failure:` with the exit status and the message."""
    try:
        return read_request(path, stdin, files)
    except f:
        return "failure:" + String(f.exit_status()) + ":" + f.message()


def test_the_request_of_a_file_is_its_text() raises:
    var files = MemoryFiles()
    files.add("req.json", '{"jobId": "j-1"}')
    assert_equal(_read("req.json", "ignored", files), '{"jobId": "j-1"}')


def test_a_dash_reads_the_standard_input_text_and_no_file() raises:
    var files = MemoryFiles()
    files.add("-", "from a file named dash")
    assert_equal(_read("-", '{"jobId": "j-1"}', files), '{"jobId": "j-1"}')


def test_a_source_is_named_standard_input_or_by_its_path() raises:
    assert_equal(request_source("-"), "standard input")
    assert_equal(request_source("a/b.json"), "a/b.json")


def test_an_open_object_from_standard_input_is_refused_naming_the_source_and_the_column() raises:
    var files = MemoryFiles()
    assert_equal(
        _read("-", "{", files),
        "failure:2:--request: standard input: is not JSON: EOF while parsing an object at line 1 column 1",
    )


def test_an_empty_standard_input_is_refused_as_eof_while_parsing_a_value() raises:
    var files = MemoryFiles()
    assert_equal(
        _read("-", "", files),
        "failure:2:--request: standard input: is not JSON: EOF while parsing a value at line 1 column 0",
    )


def test_a_second_value_after_the_first_is_refused_as_trailing_characters() raises:
    var files = MemoryFiles()
    assert_equal(
        _read("-", '{"jobId": "j-1"} {}', files),
        "failure:2:--request: standard input: is not JSON: trailing characters at line 1 column 18",
    )


def test_a_file_that_is_not_json_is_refused_naming_its_path() raises:
    var files = MemoryFiles()
    files.add("bad.json", "[1,]")
    assert_equal(
        _read("bad.json", "", files),
        "failure:2:--request: bad.json: is not JSON: trailing comma at line 1 column 4",
    )


def test_a_missing_file_is_refused_with_the_operating_systems_words() raises:
    var files = MemoryFiles()
    assert_equal(
        _read("missing.json", "", files),
        "failure:2:--request: missing.json: No such file or directory (os error 2)",
    )


def test_a_file_that_cannot_be_read_is_refused_with_why() raises:
    var files = MemoryFiles()
    files.add_unreadable("locked.json", "Permission denied (os error 13)")
    files.add_unreadable("binary.json", "stream did not contain valid UTF-8")
    assert_equal(
        _read("locked.json", "", files),
        "failure:2:--request: locked.json: Permission denied (os error 13)",
    )
    assert_equal(
        _read("binary.json", "", files),
        "failure:2:--request: binary.json: stream did not contain valid UTF-8",
    )


def test_a_request_that_is_json_but_not_the_message_is_refused_naming_the_message() raises:
    var f = not_a_message("-", "jobscheduler.v1.GetJobRequest", "unrecognized field name 'jobIdd'")
    assert_equal(f.exit_status(), 2)
    assert_equal(
        f.message(),
        "--request: standard input: is not a jobscheduler.v1.GetJobRequest: unrecognized field name 'jobIdd'",
    )
    assert_equal(
        not_a_message("req.json", "jobscheduler.v1.GetJobRequest", "invalid type: integer `5`, expected a string").message(),
        "--request: req.json: is not a jobscheduler.v1.GetJobRequest: invalid type: integer `5`, expected a string",
    )


def main() raises:
    test_the_request_of_a_file_is_its_text()
    test_a_dash_reads_the_standard_input_text_and_no_file()
    test_a_source_is_named_standard_input_or_by_its_path()
    test_an_open_object_from_standard_input_is_refused_naming_the_source_and_the_column()
    test_an_empty_standard_input_is_refused_as_eof_while_parsing_a_value()
    test_a_second_value_after_the_first_is_refused_as_trailing_characters()
    test_a_file_that_is_not_json_is_refused_naming_its_path()
    test_a_missing_file_is_refused_with_the_operating_systems_words()
    test_a_file_that_cannot_be_read_is_refused_with_why()
    test_a_request_that_is_json_but_not_the_message_is_refused_naming_the_message()
