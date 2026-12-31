# =============================================================================
# curve_table.mojo: a curve host's CPU as the walk judges it: the host's sum
# over time (`HostSum`) in millicores, with the host's cores as its limit.
#
# The port of crates/js-sched-placer/src/curve_table.rs (the whole file,
# including the two accessors the Rust tests alone read).
#
# A host the settings book by curve has, for each walk, a table whose total at
# offset `s` is what its running jobs are predicted to use `s` from now, each
# at its own age, plus what the scheduler holds on it beyond them, plus the
# reading's correction faded in. A job's term, and a new job's, is held to the
# host's cores at every point. The limit is the host's cores.
#
# Differences from Rust:
#   - Rust's `terms()` accessor is dropped: `terms` is a public field (Mojo
#     forbids a field and a method of one name).
#   - `now` and `correction_at`, `#[cfg(test)]` in Rust, are ordinary methods.
#   - `HostSum.fit`'s `Err` is a raised `Binding`, caught in `fits` and
#     `first_over`.
#   - `first_over` answers a `js_sched.Refusal`; `Binding.correction` (`Int64`)
#     is widened to `Int128` in its `CurveTerms`.
#   - `FOR_LIFE_MS` is imported from `memory_room` and `PREDICTION_SLOT_MS` from
#     `sizes_profile_ahead`.
# =============================================================================

from js_sched import CurveTerms, Refusal, RefusalKind
from js_sizing import HostSum, JobCurve, JobTerm, Peak
from js_types import PREDICTION_SLOTS

from ._arith import sat_add, sat_sub
from .curves import SumView, TermTotals
from .memory_room import FOR_LIFE_MS
from .sizes_profile_ahead import PREDICTION_SLOT_MS


struct HostTable(Copyable, Movable):
    """A curve host's CPU, in millicores, over the offsets ahead."""

    var sum: HostSum
    """What the host's jobs and leases are predicted to use at each offset, the
    readings' correction faded in."""
    var cores: UInt64
    """The host's cores, in millicores: the most a job can use there at any
    offset, and the limit of the sum."""
    var terms: TermTotals
    """What the live jobs' terms the table was built with add up to, by the
    history each is read from: not the jobs the walk adds."""

    def __init__(out self, var sum: HostSum, cores: UInt64, var terms: TermTotals):
        """A table of `sum` on a host of `cores` millicores with `terms`."""
        self.sum = sum^
        self.cores = cores
        self.terms = terms^

    @staticmethod
    def new(var sum: HostSum, cores: UInt64) -> Self:
        """The table of `sum` on a host of `cores` millicores."""
        return Self(sum^, cores, TermTotals())

    def with_terms(var self, var terms: TermTotals) -> Self:
        """The table with `terms`, what the live jobs' terms of its sum add up
        to by the history each is read from."""
        self.terms = terms^
        return self^

    def limit(self) -> UInt64:
        """The most the host may be predicted to use at an offset: its cores."""
        return self.cores

    def held(self, term: JobCurve) -> JobCurve:
        """`term` with each point held to the host's cores."""
        return term.capped(self.cores)

    def leases(self) -> UInt64:
        """What the scheduler holds on the host beyond its jobs, at every
        offset."""
        return self.sum.leases()

    def fits(self, term: JobCurve) -> Bool:
        """Whether a new job's `term`, started now and held to the host's cores,
        fits at every point where it is above 0."""
        try:
            self.sum.fit(self.held(term), 0, self.cores)
            return True
        except refused:
            return False

    def first_over(self, term: JobCurve) -> Optional[Refusal]:
        """Why a new job's `term`, started now and held to the host's cores,
        does not fit: a refusal that names the sum at the first point that does
        not, the job's figure there, the limit, the offset at which the sum is
        largest over the point and the readings' correction in it. None when it
        fits."""
        try:
            self.sum.fit(self.held(term), 0, self.cores)
            return Optional[Refusal]()
        except over:
            return Optional[Refusal](
                Refusal(
                    kind=RefusalKind.CpuCurve,
                    counted=over.total,
                    new=over.new_term,
                    limit=over.limit,
                    measured_cpu_millis=Optional[UInt64](),
                    terms=Optional[CurveTerms](
                        CurveTerms(offset_ms=over.at_ms, correction=Int128(over.correction))
                    ),
                )
            )

    def earliest(self, term: JobCurve, from_ms: UInt64) -> Optional[UInt64]:
        """The first start at or after `from_ms`, in milliseconds from now, from
        which a new job's `term`, held to the host's cores, fits at every point
        where it is above 0 (`HostSum.earliest_start_from`); none when it fits
        from no start, even once every job has ended and the fade is gone, and
        when its first point above 0 would come only where a job charged for its
        life ends (`FOR_LIFE_MS`), which is no moment the host has room."""
        var held = self.held(term)
        var lead = UInt64(0)
        var steps = held.steps()
        for i in range(len(steps)):
            if steps[i].value > 0:
                lead = steps[i].from_ms
                break
        var start = self.sum.earliest_start_from(held, self.cores, from_ms)
        if start and sat_add(start.value(), lead) < FOR_LIFE_MS:
            return start
        return Optional[UInt64]()

    def fullest(self, term: JobCurve) -> UInt64:
        """The fullest the sum gets over a new job's `term`, held to the host's
        cores, with the term added (`HostSum.fullest`). The walk offers a job
        first the curve host where this is the lowest, and the pack limit reads
        it as the host's booked CPU."""
        return self.sum.fullest(self.held(term))

    def peak(self) -> Peak:
        """The largest total the sum reaches over all offsets, and where it
        first does."""
        return self.sum.peak()

    def total_at(self, s_ms: UInt64) -> UInt64:
        """The total `s_ms` ahead (`HostSum.total_at`)."""
        return self.sum.total_at(s_ms)

    def now(self) -> UInt64:
        """The sum now."""
        return self.sum.total_at(0)

    def correction_at(self, s_ms: UInt64) -> Int64:
        """What the readings add to the total `s_ms` ahead
        (`HostSum.correction_at`)."""
        return self.sum.correction_at(s_ms)

    def view(self) -> SumView:
        """The sum as `/metrics` reads it: the total now, the largest total and
        where it first is."""
        var peak = self.peak()
        return SumView(self.sum.total_at(0), peak.total, peak.at_ms)

    def with_waiter(self, term: JobCurve, start_ms: UInt64) -> Self:
        """The table with a job that waits for the host in it: its `term`, held
        to the host's cores, from `start_ms` from now, when it is expected to
        start (`JobTerm.starting`)."""
        var with_ = self.copy()
        with_.sum.add(JobTerm.starting(self.held(term), start_ms))
        return with_^

    def add(mut self, term: JobCurve):
        """Adds a job placed now, its `term` held to the host's cores, with no
        correction."""
        self.sum.add(JobTerm(self.held(term)))

    def projected(self) -> List[UInt64]:
        """The sum as a stored prediction records it, in the 65 slots it keeps
        (the first 64 of 2 s and one of the rest, each the largest total over
        it), less what the scheduler holds beyond the jobs, which the prediction
        keeps apart (`leases`)."""
        var leases = self.sum.leases()
        var totals = self.sum.peaks(PREDICTION_SLOT_MS, PREDICTION_SLOTS)
        var out = List[UInt64]()
        for i in range(len(totals)):
            out.append(sat_sub(totals[i], leases))
        return out^
