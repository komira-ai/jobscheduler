# =============================================================================
# checks.mojo: the post-job check seam: what the lifecycle asks of the host
# after a run's container and scratch are gone, before it frees the run's slot.
#
# The port of `CheckHook` (crates/js-agent/src/lifecycle/mod.rs) and of
# `CheckFinding` (lifecycle/finding.rs).
#
# Differences from Rust: the hook is asked by run id alone (the Rust
# `Finished` also carries the live containers, the slots and the held mounts
# of the other runs, which the integrity checks of step J20 read); it answers
# at once (no `Checked::Wait`), keeps no notes and has no `idle` (the baseline
# retake comes with step J20's checks). `run_restored` is the
# baseline-free check of the owed runs of an earlier process.
# =============================================================================

from .codes import CHECK_DETAIL_MAX, cut_text


struct CheckFinding(Copyable, Movable, Writable):
    """What a post-job check found: something a job left (a residue), or that
    the check could not run (unchecked). Either taints the host."""

    # True for a residue, false for a check that could not run.
    var residue: Bool
    # The check's code (`process-as-job-user`, `processes-unreadable`, ...).
    var code: String
    # What was found, at most `CHECK_DETAIL_MAX` bytes.
    var detail: String

    def __init__(out self, residue: Bool, var code: String, detail: String):
        """A finding; the detail is cut to `CHECK_DETAIL_MAX` bytes."""
        self.residue = residue
        self.code = code^
        self.detail = cut_text(detail, CHECK_DETAIL_MAX)

    @staticmethod
    def found_residue(var code: String, detail: String) -> Self:
        """Something a job left on the host."""
        return Self(True, code^, detail)

    @staticmethod
    def found_unchecked(var code: String, detail: String) -> Self:
        """The check could not run."""
        return Self(False, code^, detail)

    def message(self) -> String:
        """The finding's text: the detail of a residue, or `the check could
        not run: <detail>`."""
        if self.residue:
            return self.detail.copy()
        return "the check could not run: " + self.detail

    def write_to(self, mut writer: Some[Writer]):
        """Writes `code: message`."""
        writer.write(self.code, ": ", self.message())


trait CheckHook(Movable, Deinitable):
    """The post-job checks of the host."""

    def run(mut self, run_id: String) -> Optional[CheckFinding]:
        """Checks the host after `run_id` ended; none when it is clean."""
        ...

    def run_restored(mut self, run_id: String) -> Optional[CheckFinding]:
        """Checks the host for the runs an earlier process owed checks of,
        `run_id` the first of them, without a baseline."""
        ...

    def checks_owed_at_start(self) -> Bool:
        """Whether the hook can judge, at the start, the runs an earlier
        process owed checks of. A hook that cannot leaves the host tainted."""
        ...


@fieldwise_init
struct NoChecks(CheckHook, Copyable, Movable):
    """A hook with no checks: every run passes."""

    def run(mut self, run_id: String) -> Optional[CheckFinding]:
        """Nothing is found."""
        return None

    def run_restored(mut self, run_id: String) -> Optional[CheckFinding]:
        """Nothing is found."""
        return None

    def checks_owed_at_start(self) -> Bool:
        """It cannot judge a run an earlier process owed checks of, so such a
        run taints the host."""
        return False
