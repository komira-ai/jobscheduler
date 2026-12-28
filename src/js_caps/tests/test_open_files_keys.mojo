# =============================================================================
# test_open_files_keys.mojo: the open-file keys a Mac agent reports: named,
# detected so an operator cannot claim them, not keys a request can name, and
# read all three or none.
#
# The ported tests of crates/js-caps/tests/open_files_keys.rs:
# a_flag_cannot_claim_an_open_file_table_and_a_request_cannot_name_one,
# a_reported_table_reads_back_and_charges_a_job_its_ask_or_the_default,
# a_partial_malformed_or_unordered_report_books_no_open_files.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import (
    HostOpenFiles,
    OPEN_FILES_BUDGET,
    OPEN_FILES_DEFAULT,
    OPEN_FILES_PER_JOB,
)

from js_caps import (
    CapEntry,
    FromPlatformError,
    NodeCaps,
    ReportError,
    Request,
    RequestError,
    TextMap,
    Unmet,
    detected_keys,
    node_caps_from_report,
    request_from_platform,
)


def _pairs(items: List[String]) -> List[CapEntry]:
    """The properties `items` spell: key, value, key, value, ..."""
    var out = List[CapEntry]()
    var i = 0
    while i + 1 < len(items):
        out.append(CapEntry(items[i].copy(), items[i + 1].copy()))
        i += 2
    return out^


def _map(items: List[String]) -> TextMap:
    """The map `items` spell: key, value, key, value, ..."""
    var out = TextMap()
    var i = 0
    while i + 1 < len(items):
        _ = out.insert(items[i].copy(), items[i + 1].copy())
        i += 2
    return out^


def _req(items: List[String]) raises RequestError -> Request:
    """The request `items` make."""
    return Request.parse(_pairs(items))


def _request_error(items: List[String]) -> Optional[RequestError]:
    """The error `Request.parse` raises for `items`, or None."""
    try:
        _ = Request.parse(_pairs(items))
    except e:
        return Optional[RequestError](e^)
    return None


def _report(entries: List[String]) raises ReportError -> NodeCaps:
    """The node a report of exactly `entries` describes."""
    return node_caps_from_report(_pairs(entries))


def _node(entries: List[String]) raises ReportError -> NodeCaps:
    """A node reporting `entries` beside an `x86_64` arch."""
    var report = _pairs(["arch", "x86_64"])
    report.extend(_pairs(entries))
    return node_caps_from_report(report)


def _report_error(entries: List[String]) -> Optional[ReportError]:
    """The error a report of exactly `entries` raises, or None."""
    try:
        _ = node_caps_from_report(_pairs(entries))
    except e:
        return Optional[ReportError](e^)
    return None


def _node_error(entries: List[String]) -> Optional[ReportError]:
    """The error a report of `entries` beside an `x86_64` arch raises, or
    None."""
    var report = _pairs(["arch", "x86_64"])
    report.extend(_pairs(entries))
    try:
        _ = node_caps_from_report(report)
    except e:
        return Optional[ReportError](e^)
    return None


def _from(items: List[String]) raises FromPlatformError -> Request:
    """The request the platform `items` make."""
    return request_from_platform(_pairs(items))


def _from_error(items: List[String]) -> Optional[FromPlatformError]:
    """The error `request_from_platform` raises for `items`, or None."""
    try:
        _ = request_from_platform(_pairs(items))
    except e:
        return Optional[FromPlatformError](e^)
    return None


def _only(unmet: List[Unmet], want: Unmet) -> Bool:
    """Whether `unmet` is exactly the one requirement `want`."""
    return len(unmet) == 1 and unmet[0] == want


def _shown(unmet: List[Unmet]) -> List[String]:
    """Each requirement of `unmet` as it reads in request syntax."""
    var out = List[String]()
    for i in range(len(unmet)):
        out.append(String(unmet[i]))
    return out^


def _is(err: Optional[RequestError], want: RequestError) -> Bool:
    """Whether `err` holds the error `want`."""
    return Bool(err) and err.value() == want


def _is_report(err: Optional[ReportError], want: ReportError) -> Bool:
    """Whether `err` holds the error `want`."""
    return Bool(err) and err.value() == want


def _same_pairs(got: List[CapEntry], want: List[String]) -> Bool:
    """Whether the properties `got` are exactly the pairs `want` spell."""
    var expected = _pairs(want)
    if len(got) != len(expected):
        return False
    for i in range(len(expected)):
        if not (got[i] == expected[i]):
            return False
    return True


def _detected(key: String) -> Bool:
    """Whether `key` is one of the detected keys."""
    var keys = detected_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def _reported(budget: String, per_job: String, default: String) -> TextMap:
    """The capabilities that report `budget`, `per_job` and `default` under the
    three keys."""
    return _map(
        [
            String(OPEN_FILES_BUDGET), budget,
            String(OPEN_FILES_PER_JOB), per_job,
            String(OPEN_FILES_DEFAULT), default,
        ]
    )


def test_a_flag_cannot_claim_an_open_file_table_and_a_request_cannot_name_one() raises:
    var keys = [
        String(OPEN_FILES_BUDGET), String(OPEN_FILES_PER_JOB), String(OPEN_FILES_DEFAULT)
    ]
    assert_equal(keys[0], "open-files-budget")
    assert_equal(keys[1], "open-files-per-job")
    assert_equal(keys[2], "open-files-default")
    for i in range(3):
        assert_true(_detected(keys[i]))
        var refused = _request_error([keys[i].copy(), "1024"])
        assert_true(_is(refused, RequestError.UnknownKey(keys[i].copy())))


def test_a_reported_table_reads_back_and_charges_a_job_its_ask_or_the_default() raises:
    var table = HostOpenFiles.new(245_760, 65_536, 2_457).value().copy()
    var capabilities = _map(["os", "macos"])
    table.insert_into(capabilities)
    var want = _reported("245760", "65536", "2457")
    _ = want.insert(String("os"), String("macos"))
    assert_true(capabilities == want)
    assert_true(HostOpenFiles.of(capabilities).value() == table)
    assert_equal(table.budget(), UInt64(245_760))
    assert_equal(table.per_job(), UInt64(65_536))
    assert_equal(table.default(), UInt64(2_457))
    assert_equal(table.charge(0), UInt64(2_457))
    assert_equal(table.charge(16_384), UInt64(16_384))
    assert_true(table.takes(65_536))
    assert_false(table.takes(65_537))


def test_a_partial_malformed_or_unordered_report_books_no_open_files() raises:
    assert_false(Bool(HostOpenFiles.of(TextMap())))
    var names = [
        String(OPEN_FILES_BUDGET), String(OPEN_FILES_PER_JOB), String(OPEN_FILES_DEFAULT)
    ]
    for i in range(3):
        var capabilities = _reported("100", "50", "10")
        _ = capabilities.remove(names[i])
        assert_false(Bool(HostOpenFiles.of(capabilities)))
    for bad in ["", "-1", "1.5", "ten", "18446744073709551616"]:
        assert_false(Bool(HostOpenFiles.of(_reported(String(bad), "50", "10"))))
        assert_false(Bool(HostOpenFiles.of(_reported("100", String(bad), "10"))))
        assert_false(Bool(HostOpenFiles.of(_reported("100", "50", String(bad)))))
    assert_false(Bool(HostOpenFiles.new(100, 50, 0)))
    assert_false(Bool(HostOpenFiles.new(100, 50, 51)))
    assert_false(Bool(HostOpenFiles.new(100, 101, 10)))
    var tight = HostOpenFiles.new(7, 7, 7).value().copy()
    assert_true(HostOpenFiles.of(_reported("7", "7", "7")).value() == tight)
    assert_true(tight != HostOpenFiles.new(8, 7, 7).value())


def main() raises:
    test_a_flag_cannot_claim_an_open_file_table_and_a_request_cannot_name_one()
    test_a_reported_table_reads_back_and_charges_a_job_its_ask_or_the_default()
    test_a_partial_malformed_or_unordered_report_books_no_open_files()
    print("test_open_files_keys: PASS")
