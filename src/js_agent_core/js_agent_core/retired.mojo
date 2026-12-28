# =============================================================================
# retired.mojo: the fences the agent retired: a job with an allocation it will
# not start again, or a job it will start under no allocation at all.
#
# The port of `Retired` (crates/js-agent/src/lifecycle/machine/job.rs). A fence
# is retired when its job leaves the listing (its container gone and its
# result acknowledged), when the job is stopped, or when a stop names a job the
# agent does not hold (then for every allocation of the job). The list keeps
# the newest `RETIRED_CAP` fences: it is bounded by construction.
#
# Differences from Rust: the fences are one list in retirement order, searched
# from the newest; Rust keeps a `BTreeSet` beside its `VecDeque`. The answers
# are the same: a lookup reads every fence at most once, and the list never
# holds more than `RETIRED_CAP`.
# =============================================================================


comptime RETIRED_CAP: Int = 4096
"""The most fences the agent keeps (the wire's `MAX_HELD`)."""


@fieldwise_init
struct Fence(Copyable, Movable, Equatable):
    """A job with the allocation it is retired for, or with none: every
    allocation of the job."""

    # The job's id.
    var job_id: String
    # The allocation's id; none retires every allocation of the job.
    var allocation_id: Optional[String]

    def __eq__(self, other: Self) -> Bool:
        if self.job_id != other.job_id:
            return False
        if Bool(self.allocation_id) != Bool(other.allocation_id):
            return False
        if not self.allocation_id:
            return True
        return self.allocation_id.value() == other.allocation_id.value()

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct Retired(Copyable, Movable, Sized):
    """The retired fences, oldest first, at most `RETIRED_CAP`."""

    var _fences: List[Fence]

    def __init__(out self):
        """No fence retired."""
        self._fences = List[Fence]()

    def __init__(out self, var fences: List[Fence]):
        """The fences of a list read back, oldest first; the oldest beyond the
        cap are dropped."""
        self._fences = List[Fence]()
        for fence in fences:
            _ = self.insert_fence(fence.copy())

    def __len__(self) -> Int:
        return len(self._fences)

    def fences(self) -> List[Fence]:
        """Every fence, oldest first."""
        return self._fences.copy()

    def insert(mut self, job_id: String) -> Bool:
        """Retires every allocation of `job_id`. True when the fence is new."""
        return self.insert_fence(Fence(job_id.copy(), None))

    def insert_with(mut self, job_id: String, allocation_id: String) -> Bool:
        """Retires `job_id` under `allocation_id`. True when the fence is new."""
        return self.insert_fence(Fence(job_id.copy(), allocation_id.copy()))

    def insert_fence(mut self, var fence: Fence) -> Bool:
        """Retires `fence`; the oldest fence goes when the list is past the
        cap. True when the fence is new."""
        var fresh = not self._holds(fence)
        if fresh:
            self._fences.append(fence^)
        while len(self._fences) > RETIRED_CAP:
            _ = self._fences.pop(0)
        return fresh

    def _holds(self, fence: Fence) -> Bool:
        var i = len(self._fences)
        while i > 0:
            i -= 1
            if self._fences[i] == fence:
                return True
        return False

    def fenced(self, job_id: String, allocation_id: String) -> Bool:
        """Whether a start of `job_id` under `allocation_id` is retired: the
        job is retired for every allocation, or for this one."""
        var i = len(self._fences)
        while i > 0:
            i -= 1
            ref fence = self._fences[i]
            if fence.job_id != job_id:
                continue
            if not fence.allocation_id:
                return True
            if fence.allocation_id.value() == allocation_id:
                return True
        return False

    def attempt_retired(self, job_id: String) -> Bool:
        """Whether some allocation of `job_id` is retired by name."""
        for fence in self._fences:
            if fence.job_id == job_id and Bool(fence.allocation_id):
                return True
        return False
