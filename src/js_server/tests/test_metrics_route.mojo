# =============================================================================
# test_metrics_route.mojo: who the scrape answers and what it answers
# (js_server.metrics_route).
#
# Ported from crates/js-lease-server/src/metrics/tests.rs:
# `only_a_private_peer_is_answered_and_only_on_metrics` and
# `a_failed_read_of_the_job_tables_answers_503`.
#
# Differences from the Rust tests: the route is a function the listener calls,
# so the tests call it with a peer and a path; the 503 is the read of the job
# tables failing, which the rig's store does after a number of reads it is told
# (the log line is the caller's, so the test asserts the failure text the
# answer carries).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.address import SocketAddr
from js_server.metrics_route import (
    ScrapeAnswer,
    TEXT_FORMAT,
    UNREADABLE_BODY,
    answer,
    answer_without_jobs,
    not_found,
    peer_may_read,
    serves,
)
from js_server.metrics_snapshot import PlacerViews
from js_server_metrics import Build, HeadHolds, Process, Recorder, StoreTally, Work
from js_server_metrics.testing import known_procfs
from js_server_passes.limits import JobLimits
from js_server_passes.testing import spec
from js_server_passes.testing_rig import PassRig


def _peer(text: String) raises -> Optional[SocketAddr]:
    return Optional[SocketAddr](SocketAddr.parse(text))


def _work() -> Work:
    return Work(7, 5, Optional[StoreTally](), List[HeadHolds]())


def _scrape(rig: PassRig, recorder: Recorder, process: Process) raises -> ScrapeAnswer:
    return answer(
        _peer("127.0.0.1:1"),
        "/metrics",
        rig.jobs[],
        rig.server.registry.hosts(),
        PlacerViews(),
        recorder,
        process,
        _work(),
        Build("1.2.3", "0123abc"),
    )


def test_only_a_private_peer_is_answered_and_only_on_metrics() raises:
    """A private peer (v4 or v6) gets 200 with the text format's content type
    and the scrape followed by the process's figures, the server's own work and
    the build; a public peer, an unknown peer and another path get the answer
    of an unknown route."""
    var rig = PassRig.clocked(JobLimits.default())
    rig.register("host-a", True)
    var recorder = Recorder()
    var process = Process.start(known_procfs())
    for peer in ["10.0.0.9:4000", "[::1]:4000"]:
        var got = answer_without_jobs(
            _peer(String(peer)),
            "/metrics",
            rig.server.registry.hosts(),
            PlacerViews(),
            recorder,
            process,
            _work(),
            Build("1.2.3", "0123abc"),
        )
        assert_equal(got.status, 200)
        assert_equal(got.content_type, String(TEXT_FORMAT))
        assert_true("\njs_blocking_tasks_total 7\n" in got.body)
        assert_true("\nprocess_open_fds 3\n" in got.body)
        assert_true(got.body.endswith('js_build_info{version="1.2.3",commit="0123abc"} 1\n'))
        assert_true(got.body.find("\nprocess_open_fds 3\n").value() < got.body.find("\njs_blocking_tasks_total 7\n").value())
        assert_true(got.body.find("\njs_blocking_tasks_total 7\n").value() < got.body.find("\njs_build_info{").value())
    var unknown = not_found()
    assert_equal(unknown.status, 404)
    var refused = [("192.0.2.1:4000", "/metrics"), ("", "/metrics"), ("10.0.0.9:4000", "/other")]
    for item in refused:
        var peer = Optional[SocketAddr]()
        if item[0].byte_length() > 0:
            peer = _peer(String(item[0]))
        assert_false(serves(peer, String(item[1])))
        var got = answer_without_jobs(
            peer,
            String(item[1]),
            rig.server.registry.hosts(),
            PlacerViews(),
            recorder,
            process,
            _work(),
            Build("1.2.3", "0123abc"),
        )
        assert_equal(got.status, 404)
        assert_equal(got.body, "")
        assert_equal(got.content_type, "")


def test_a_failed_read_of_the_job_tables_answers_503() raises:
    """A scrape whose read of the job tables fails, whichever read it is,
    answers 503 with the line that says so and carries the store's error; one
    that fails no read answers 200."""
    var rig = PassRig.clocked(JobLimits.default())
    rig.register("host-a", True)
    _ = rig.queue("job-a", spec(None))
    var recorder = Recorder()
    var process = Process.start(known_procfs())
    _ = rig.store[].take_reads()
    var ok = _scrape(rig, recorder, process)
    assert_equal(ok.status, 200)
    var total = len(rig.store[].take_reads())
    assert_true(total >= 3)
    for reads in range(total):
        rig.store[].fail_read_after(reads)
        var got = _scrape(rig, recorder, process)
        assert_equal(got.status, 503, "after " + String(reads) + " reads")
        assert_equal(got.body, String(UNREADABLE_BODY))
        assert_equal(got.content_type, "")
        assert_true(got.failure.byte_length() > 0)


def test_a_peer_may_read_only_from_a_private_address() raises:
    """Loopback, private ranges and an IPv4-mapped private address may read;
    a public address and an unknown peer may not."""
    assert_true(peer_may_read(_peer("127.0.0.1:1")))
    assert_true(peer_may_read(_peer("[::1]:1")))
    assert_true(peer_may_read(_peer("192.168.1.1:1")))
    assert_true(peer_may_read(_peer("[::ffff:10.0.0.1]:1")))
    assert_false(peer_may_read(_peer("192.0.2.1:1")))
    assert_false(peer_may_read(_peer("[::ffff:192.0.2.1]:1")))
    assert_false(peer_may_read(Optional[SocketAddr]()))


def main() raises:
    test_only_a_private_peer_is_answered_and_only_on_metrics()
    test_a_failed_read_of_the_job_tables_answers_503()
    test_a_peer_may_read_only_from_a_private_address()
    print("test_metrics_route: PASS")
