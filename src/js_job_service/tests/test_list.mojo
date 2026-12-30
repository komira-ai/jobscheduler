# =============================================================================
# test_list.mojo: ListJobs (js_job_service.read: Filter, page_size, resume_of,
# list_filtered, list_jobs), through the service.
#
# The port of the cases of crates/js-lease-server/src/job_api/list_tests.rs
# that need no listener: the filters (state, label, queued-time window,
# client), the default and the capped page size, the page token (a job row's
# key; anything else refused naming `pageToken`), the live source for states of
# jobs that have not ended, the scan bound, and a client's listing that never
# names another client's job.
#
# Differences from the Rust tests: the scan window and bound are the service's
# `ReadCtx`, set small here so a few jobs cross them.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from connect import GRPC_STATUS_INVALID_ARGUMENT

from js_proto.job import JobState as WireState
from js_proto.service import CancelJobRequest, ListJobsRequest
from js_state import Fake, Flaw

from js_job_service.caller import Caller
from js_job_service.read import (
    DEFAULT_PAGE_SIZE,
    Filter,
    MAX_PAGE_SIZE,
    ReadCtx,
    page_size,
)
from js_job_service.status import CallStatus
from js_job_service.testing import (
    Fixed,
    Rig,
    START_NS,
    blank,
    bridge,
    ci,
    expect,
    ops,
    other,
    submit_request,
    wire,
)

comptime Store_ = Fake


def _rig() raises -> Rig[Store_]:
    var clock = ManualClock(START_NS)
    var store = ArcPointer[Store_](Fake.with_flaw(clock.copy(), Flaw.NONE))
    return Rig[Store_](store^, clock^, Fixed(True))


def _add(rig: Rig[Store_], who: Optional[Caller], id: String) raises:
    _ = rig.service.submit_job(who, submit_request(wire(id)))


def _ids(rig: Rig[Store_], who: Optional[Caller], request: ListJobsRequest) raises -> List[String]:
    var answer = rig.service.list_jobs(who, request)
    var out = List[String]()
    for i in range(len(answer.jobs)):
        out.append(answer.jobs[i].id.copy())
    return out^


def _request() raises -> ListJobsRequest:
    return blank[ListJobsRequest]()


def test_a_listing_with_no_filter_names_every_job_in_id_order() raises:
    """With no filter every job is listed, in id order, with no next token."""
    var rig = _rig()
    _add(rig, ops(), "c")
    _add(rig, ops(), "a")
    _add(rig, ops(), "b")
    var answer = rig.service.list_jobs(ops(), _request())
    assert_equal(len(answer.jobs), 3)
    assert_equal(answer.jobs[0].id, "a")
    assert_equal(answer.jobs[1].id, "b")
    assert_equal(answer.jobs[2].id, "c")
    assert_equal(answer.next_page_token, "")


def test_the_state_filter_keeps_the_jobs_in_those_states() raises:
    """A filter of one live state (read from the unended jobs), one ended state
    (read from the table) and two states keeps only jobs in them."""
    var rig = _rig()
    _add(rig, ops(), "a")
    _add(rig, ops(), "b")
    _ = rig.service.cancel_job(ops(), CancelJobRequest(job_id="b"))
    var queued = _request()
    queued.states.append(WireState(WireState.JOB_STATE_QUEUED))
    assert_equal(len(_ids(rig, ops(), queued)), 1)
    assert_equal(_ids(rig, ops(), queued)[0], "a")
    var cancelled = _request()
    cancelled.states.append(WireState(WireState.JOB_STATE_CANCELLED))
    assert_equal(_ids(rig, ops(), cancelled)[0], "b")
    var both = _request()
    both.states.append(WireState(WireState.JOB_STATE_QUEUED))
    both.states.append(WireState(WireState.JOB_STATE_CANCELLED))
    assert_equal(len(_ids(rig, ops(), both)), 2)
    var running = _request()
    running.states.append(WireState(WireState.JOB_STATE_RUNNING))
    assert_equal(len(_ids(rig, ops(), running)), 0)


def test_the_label_filter_keeps_the_jobs_with_every_label() raises:
    """A job is kept only when it carries every label asked with the value
    asked."""
    var rig = _rig()
    var labeled = wire("a")
    labeled.labels[String("team")] = String("build")
    labeled.labels[String("kind")] = String("test")
    _ = rig.service.submit_job(ops(), submit_request(labeled))
    _add(rig, ops(), "b")
    var one = _request()
    one.labels[String("team")] = String("build")
    assert_equal(len(_ids(rig, ops(), one)), 1)
    var both = _request()
    both.labels[String("team")] = String("build")
    both.labels[String("kind")] = String("other")
    assert_equal(len(_ids(rig, ops(), both)), 0)


def test_the_time_window_keeps_the_jobs_queued_in_it() raises:
    """`queued_after_ms` keeps jobs queued at or after it and
    `queued_before_ms` those queued strictly before it."""
    var rig = _rig()
    _add(rig, ops(), "early")
    rig.clock.advance_ns(5_000_000_000)
    _add(rig, ops(), "late")
    var start_ms = START_NS // 1_000_000
    var after = _request()
    after.queued_after_ms = Optional[UInt64](start_ms + 1000)
    assert_equal(_ids(rig, ops(), after)[0], "late")
    var before = _request()
    before.queued_before_ms = Optional[UInt64](start_ms + 1000)
    assert_equal(_ids(rig, ops(), before)[0], "early")
    var exact = _request()
    exact.queued_after_ms = Optional[UInt64](start_ms)
    exact.queued_before_ms = Optional[UInt64](start_ms)
    assert_equal(len(_ids(rig, ops(), exact)), 0)


def test_a_client_filter_keeps_the_jobs_of_that_client() raises:
    """An operator's listing narrowed to a client keeps that client's jobs; a
    name that is not a client's matches nothing."""
    var rig = _rig()
    _add(rig, ci(), "a")
    _add(rig, other(), "b")
    var by_ci = _request()
    by_ci.client = Optional[String]("ci")
    assert_equal(_ids(rig, ops(), by_ci)[0], "a")
    var none = _request()
    none.client = Optional[String]("Not A Client!")
    assert_equal(len(_ids(rig, ops(), none)), 0)


def test_a_clients_listing_never_names_another_clients_job() raises:
    """A client's listing holds its own jobs only, whatever client it asks
    for; a reader and an operator list every client's."""
    var rig = _rig()
    _add(rig, ci(), "a")
    _add(rig, other(), "b")
    assert_equal(len(_ids(rig, ci(), _request())), 1)
    var asking = _request()
    asking.client = Optional[String]("other")
    assert_equal(len(_ids(rig, ci(), asking)), 0)
    assert_equal(len(_ids(rig, bridge(), _request())), 2)
    assert_equal(len(_ids(rig, ops(), _request())), 2)
    var queued = _request()
    queued.states.append(WireState(WireState.JOB_STATE_QUEUED))
    assert_equal(len(_ids(rig, ci(), queued)), 1)


def test_the_page_size_is_the_default_when_asked_for_none_and_capped() raises:
    """No size is 100, a size below the cap is itself, a size above is 1000."""
    assert_equal(page_size(0), Int(DEFAULT_PAGE_SIZE))
    assert_equal(Int(DEFAULT_PAGE_SIZE), 100)
    assert_equal(page_size(7), 7)
    assert_equal(page_size(MAX_PAGE_SIZE), 1000)
    assert_equal(page_size(5000), 1000)


def test_pages_are_followed_by_their_tokens_to_the_end() raises:
    """With a page of two over five jobs the tokens lead through pages of two,
    two and one, each job once, and the last has no token."""
    var rig = _rig()
    var _id_list: List[String] = ["a", "b", "c", "d", "e"]
    for id in _id_list:
        _add(rig, ops(), id)
    var request = _request()
    request.page_size = 2
    var seen = List[String]()
    var pages = 0
    while True:
        var answer = rig.service.list_jobs(ops(), request)
        pages += 1
        for i in range(len(answer.jobs)):
            seen.append(answer.jobs[i].id.copy())
        if answer.next_page_token.byte_length() == 0:
            break
        request.page_token = answer.next_page_token.copy()
    assert_equal(pages, 3)
    assert_equal(len(seen), 5)
    assert_equal(seen[4], "e")


def test_a_page_token_that_names_no_job_row_is_refused_naming_it() raises:
    """A token that is not a job row's key, or a key with a bad id, is
    INVALID_ARGUMENT `field: pageToken`."""
    var rig = _rig()
    var _bad_list: List[String] = ["junk", "job/", "job/A B"]
    for bad in _bad_list:
        var request = _request()
        request.page_token = bad.copy()
        var failed = Optional[CallStatus]()
        try:
            _ = rig.service.list_jobs(ops(), request)
        except e:
            failed = Optional[CallStatus](e^)
        expect(failed, GRPC_STATUS_INVALID_ARGUMENT, "field: pageToken")


def test_the_scan_bound_cuts_a_listing_and_names_where_to_resume() raises:
    """With a window of one row and a bound of two, a listing that keeps
    nothing of the first two rows stops with a token naming where to go on,
    and the listing from that token finds the job; a client's listing reads on
    past the bound, as its token could not name another client's row."""
    var rig = _rig()
    _add(rig, other(), "a")
    _add(rig, other(), "b")
    _add(rig, ci(), "c")
    rig.service = rig.service^.with_read(ReadCtx(1, 2))
    var request = _request()
    request.client = Optional[String]("ci")
    var first = rig.service.list_jobs(ops(), request)
    assert_equal(len(first.jobs), 0)
    assert_true(first.next_page_token.byte_length() > 0)
    request.page_token = first.next_page_token.copy()
    var second = rig.service.list_jobs(ops(), request)
    assert_equal(len(second.jobs), 1)
    assert_equal(second.jobs[0].id, "c")
    var own = rig.service.list_jobs(ci(), _request())
    assert_equal(len(own.jobs), 1)
    assert_equal(own.jobs[0].id, "c")


def test_a_filter_with_no_state_reads_the_table_and_is_not_live() raises:
    """A filter with no state is not read from the unended jobs; one of live
    states only is; one with an ended state too is not."""
    var none = Filter([], List[Tuple[String, String]](), None, None, None, None)
    assert_false(none.is_live())
    var live = Filter(
        [WireState.JOB_STATE_QUEUED, WireState.JOB_STATE_RUNNING],
        List[Tuple[String, String]](),
        None,
        None,
        None,
        None,
    )
    assert_true(live.is_live())
    var mixed = Filter(
        [WireState.JOB_STATE_QUEUED, WireState.JOB_STATE_FAILED],
        List[Tuple[String, String]](),
        None,
        None,
        None,
        None,
    )
    assert_false(mixed.is_live())
    assert_false(Bool(mixed.scan_state()))
    var failed = Filter(
        [WireState.JOB_STATE_FAILED],
        List[Tuple[String, String]](),
        None,
        None,
        None,
        None,
    )
    assert_true(Bool(failed.scan_state()))


def test_one_ended_state_asked_alone_is_the_scan_state() raises:
    """Each of the four ended states, asked for alone, is the table's scan
    state; a state of a job that has not ended is not."""
    var succeeded = Filter([WireState.JOB_STATE_SUCCEEDED], List[Tuple[String, String]](), None, None, None, None)
    assert_true(Bool(succeeded.scan_state()))
    var cancelled = Filter([WireState.JOB_STATE_CANCELLED], List[Tuple[String, String]](), None, None, None, None)
    assert_true(Bool(cancelled.scan_state()))
    var lost = Filter([WireState.JOB_STATE_LOST], List[Tuple[String, String]](), None, None, None, None)
    assert_true(Bool(lost.scan_state()))
    var queued = Filter([WireState.JOB_STATE_QUEUED], List[Tuple[String, String]](), None, None, None, None)
    assert_false(Bool(queued.scan_state()))


def test_a_clients_page_that_fills_resumes_after_its_last_job() raises:
    """With a window of one row, a client's page of one job is cut with a
    token that names the job it ended on, and the next page goes on from it."""
    var rig = _rig()
    _add(rig, ci(), "a")
    _add(rig, ci(), "b")
    rig.service = rig.service^.with_read(ReadCtx(1, 10))
    var request = _request()
    request.page_size = 1
    var first = rig.service.list_jobs(ci(), request)
    assert_equal(len(first.jobs), 1)
    assert_equal(first.jobs[0].id, "a")
    request.page_token = first.next_page_token.copy()
    var second = rig.service.list_jobs(ci(), request)
    assert_equal(len(second.jobs), 1)
    assert_equal(second.jobs[0].id, "b")


def main() raises:
    test_one_ended_state_asked_alone_is_the_scan_state()
    test_a_clients_page_that_fills_resumes_after_its_last_job()
    test_a_listing_with_no_filter_names_every_job_in_id_order()
    test_the_state_filter_keeps_the_jobs_in_those_states()
    test_the_label_filter_keeps_the_jobs_with_every_label()
    test_the_time_window_keeps_the_jobs_queued_in_it()
    test_a_client_filter_keeps_the_jobs_of_that_client()
    test_a_clients_listing_never_names_another_clients_job()
    test_the_page_size_is_the_default_when_asked_for_none_and_capped()
    test_pages_are_followed_by_their_tokens_to_the_end()
    test_a_page_token_that_names_no_job_row_is_refused_naming_it()
    test_the_scan_bound_cuts_a_listing_and_names_where_to_resume()
    test_a_filter_with_no_state_reads_the_table_and_is_not_live()
    print("test_list: PASS")
