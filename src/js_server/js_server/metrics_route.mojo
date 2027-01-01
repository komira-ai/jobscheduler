# =============================================================================
# metrics_route.mojo: the answer of `GET /metrics`: who may read it, what a
# scrape reads, and the text it answers, with the process's figures, the
# server's own work and the build after the families of the snapshot.
#
# The port of `router` and `metrics` of crates/js-lease-server/src/metrics/
# scrape.rs, and of `peer_may_read_status` of api.rs.
#
# Differences from the Rust code:
# - There is no router: the listener of the program asks `serves` whether a
#   request is for the page and, if it is, reads the parts of a snapshot (the
#   registry's hosts, the placer's views) and calls `answer`, which reads the
#   job tables itself and answers a `ScrapeAnswer` (a status, a content type
#   and a body) the listener writes. A request it does not serve is answered
#   `not_found()`, which the listener writes as its answer to an unknown
#   route.
# - The warning a failed read logs (`a scrape could not read the job tables`
#   and the store's error) is the caller's: `answer` gives the error text
#   back in `ScrapeAnswer.failure`.
# - The work (`Work`) and the build are given by the caller, which owns the
#   counters of its runtime and the build's version and commit.
# =============================================================================

from js_config.address import SocketAddr, is_private_address
from js_jobs import IdSource, JobStore, JobStoreError
from js_registry import HostView
from js_server_metrics import Build, Process, Recorder, Work, write_build, write_process, write_work
from js_state import Store

from .metrics_render import render
from .metrics_snapshot import JobsRead, PlacerViews, Snapshot, combine, read_jobs

comptime TEXT_FORMAT = "text/plain; version=0.0.4; charset=utf-8"
"""The content type of the Prometheus text format."""

comptime UNREADABLE_BODY = "the job tables could not be read\n"
"""The body of the 503 a scrape whose read of the job tables failed gets."""

comptime METRICS_PATH = "/metrics"
"""The path of the page."""


@fieldwise_init
struct ScrapeAnswer(Copyable, Movable):
    """What the listener writes for a request: the status, the content type
    (empty for an unknown route, which writes its own), the body, and for a
    scrape that could not read the job tables the error's text to log."""

    var status: Int
    """200, 503 or 404."""
    var content_type: String
    """`TEXT_FORMAT` for a scrape; empty otherwise."""
    var body: String
    """The text of the scrape, the line of a 503, or empty for a 404."""
    var failure: String
    """The text of the store's error behind a 503; empty otherwise."""


def peer_may_read(peer: Optional[SocketAddr]) -> Bool:
    """Whether `peer` may read the page: only a private address (an IPv4-mapped
    IPv6 address counts as its IPv4 form). An unknown peer may not."""
    if not peer:
        return False
    return is_private_address(peer.value())


def serves(peer: Optional[SocketAddr], path: String) -> Bool:
    """Whether a GET of `path` from `peer` is answered with the scrape: the
    path is `/metrics` and the peer is a private address."""
    return path == METRICS_PATH and peer_may_read(peer)


def not_found() -> ScrapeAnswer:
    """The answer of a request the page does not serve, which the listener
    writes as its answer to an unknown route."""
    return ScrapeAnswer(404, String(), String(), String())


def scraped(
    snapshot: Snapshot,
    recorder: Recorder,
    process: Process,
    work: Work,
    build: Build,
) -> ScrapeAnswer:
    """The 200 answer of a scrape that read `snapshot`: its families with the
    recorder's, then the process's figures, the server's own work and the
    build."""
    var text = render(snapshot, recorder)
    write_process(text, process.read())
    write_work(text, work)
    write_build(text, build)
    return ScrapeAnswer(200, String(TEXT_FORMAT), text^, String())


def answer_without_jobs(
    peer: Optional[SocketAddr],
    path: String,
    hosts: List[HostView],
    var views: PlacerViews,
    recorder: Recorder,
    process: Process,
    work: Work,
    build: Build,
) -> ScrapeAnswer:
    """The answer to a GET of `path` from `peer` by a server without the job
    service: `not_found()` for a request the page does not serve, else the 200
    scrape of `hosts` and `views` (there are no job tables to read, so it
    cannot fail)."""
    if not serves(peer, path):
        return not_found()
    var snapshot = combine(hosts, Optional[JobsRead](), views^)
    return scraped(snapshot^, recorder, process, work, build)


def answer[
    S: Store, I: IdSource
](
    peer: Optional[SocketAddr],
    path: String,
    jobs: JobStore[S, I],
    hosts: List[HostView],
    var views: PlacerViews,
    recorder: Recorder,
    process: Process,
    work: Work,
    build: Build,
) -> ScrapeAnswer:
    """The answer to a GET of `path` from `peer`: a request the page does not
    serve gets `not_found()`; a scrape reads the job tables of `jobs` and
    answers 200 with the text, or 503 with `UNREADABLE_BODY` when a read
    fails, so that a scrape never shows a part of the state as all of it.
    `hosts` and `views` are what the caller read of the registry and the
    placer for this scrape (a caller reads them only after `serves` said
    yes)."""
    if not serves(peer, path):
        return not_found()
    var seen = Optional[JobsRead]()
    try:
        seen = Optional[JobsRead](read_jobs(jobs))
    except error:
        return ScrapeAnswer(503, String(), String(UNREADABLE_BODY), String(error))
    var snapshot = combine(hosts, seen^, views^)
    return scraped(snapshot^, recorder, process, work, build)
