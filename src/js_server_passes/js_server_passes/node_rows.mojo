# =============================================================================
# node_rows.mojo: the hosts the job store knows by their `node/<host>` rows, as
# a server that did not take their hello reads them.
#
# The port of crates/js-lease-server/src/node_rows.rs: `Seen` and `read`.
#
# Admission of a job and the hosts listing both judge over these as well as
# over the hosts the server's own registry holds, so a submit to any instance
# sees every host. A row is `Seen` only when this server serves its pool and
# the row has a booked shape (otherwise there is nothing to judge or list it
# by). It is lost when its host was last heard longer ago than the registry's
# longest grace, by the store's clock as the rows were read, as the placement
# pass judges a row live; the phase it announced does not make it lost, as the
# registry's own view of a host does not. A row silent for longer than the
# registry's `forget_after` is left out, as the registry forgets a host lost
# past its retention.
#
# Differences from the Rust code:
# - Public here: Mojo has no crate privacy.
# - `ServerJobs` is the job store itself (`JobStore`), and the registry is
#   generic over its placer, session source and clock.
# - `read` raises `JobStoreError` where Rust returns it in a `Result`.
# - `Seen.host` answers a copy of the host id.
# =============================================================================

from clock import Clock
from js_jobs import HostTaint, IdSource, JobStore, JobStoreError, NodeRow, ScaleMark
from js_registry import Placer, Registry, SessionSource
from js_state import Store
from js_types import HostId, Shape

from .caps import reports_host_jobs as _reports_host_jobs


struct Seen(Copyable, Movable):
    """A host known by its row."""

    # The row, as read.
    var row: NodeRow
    # Whether the host was last heard longer ago than the registry's longest
    # grace.
    var lost: Bool
    # The shape the host is placed against, as the registry would place a host
    # of its pool that said hello with this claim.
    var placed: Shape
    # The scale-down mark the host carries (`hostmark/<host>`), when it has one.
    var mark: Optional[ScaleMark]
    # The taint row of the host (`taint/<host>`), when it has one.
    var taint: Optional[HostTaint]

    def __init__(
        out self,
        var row: NodeRow,
        lost: Bool,
        var placed: Shape,
        mark: Optional[ScaleMark],
        var taint: Optional[HostTaint],
    ):
        """A host known by `row`."""
        self.row = row^
        self.lost = lost
        self.placed = placed^
        self.mark = mark
        self.taint = taint^

    def host(self) -> HostId:
        """The host."""
        return self.row.record.host.copy()

    def reports_host_jobs(self) -> Bool:
        """Whether the host's hello reported that its agent runs host jobs."""
        if not self.row.record.claim:
            return False
        return _reports_host_jobs(self.row.record.claim.value().capabilities())


def read[
    S: Store, I: IdSource, P: Placer, Q: SessionSource, C: Clock
](registry: Registry[P, Q, C], jobs: JobStore[S, I]) raises JobStoreError -> List[Seen]:
    """Every host of `jobs`' `node/` rows that `registry` serves the pool of and
    that has a booked shape, in host order, with the marks and taints the store
    holds for it.

    Raises `JobStoreError` when a read of the store failed: the caller has less
    than the rows and says so."""
    var read_rows = jobs.nodes()
    var marks = jobs.host_marks()
    var taints = jobs.host_taints()
    var grace = registry.longest_grace()
    var forget = registry.forget_after()
    var seen = List[Seen]()
    for i in range(len(read_rows.rows)):
        ref row = read_rows.rows[i]
        ref record = row.record
        if not record.shape:
            continue
        var placed = registry.placement_shape_in(record.pool, record.shape.value(), record.claim)
        if not placed:
            continue
        if record.heard_at.saturating_add(forget) < read_rows.now:
            continue
        var lost = record.heard_at.saturating_add(grace) < read_rows.now
        var host = record.host.copy()
        var mark = Optional[ScaleMark]()
        var marked = marks.get(host)
        if marked:
            mark = Optional[ScaleMark](marked.value().mark)
        seen.append(Seen(row.copy(), lost, placed.take(), mark, taints.remove(host)))
    return seen^
