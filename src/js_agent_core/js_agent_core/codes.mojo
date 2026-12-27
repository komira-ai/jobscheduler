# =============================================================================
# codes.mojo: the codes the lifecycle writes: the finding codes an operator
# reads, the taint reasons a heartbeat carries, and the check codes of the
# post-job checks it names.
#
# The port of crates/js-agent/src/lifecycle/codes.rs (the `code` module), the
# `reason` module of lifecycle/taint.rs and the check codes of
# crates/js-agent/src/integrity/mod.rs that a stored taint names. The result
# `detail` strings that are also start refusals live in `js_wire.refusal`
# (`SILENCE_STOP`, `HOST_STOP`, `HOST_TAINTED`, ...) and are used from there.
#
# Differences from Rust: only the codes of the parts this package ports are
# here; the codes of the provider, quota, log-tail, VM and outputs paths come
# with the steps that port those paths.
# =============================================================================

# ---- finding codes (lifecycle/codes.rs, `code`) -----------------------------

comptime CODE_POLL_FAILED: StaticString = "poll-failed"
"""A poll of a run's container failed; the run is polled again next step."""
comptime CODE_STOP_FAILED: StaticString = "stop-failed"
"""A stop of a run's container failed; it is tried again next step."""
comptime CODE_START_FAILED: StaticString = "start-failed"
"""The runtime could not create or start a run's container."""
comptime CODE_LOGS_FAILED: StaticString = "logs-failed"
"""The end of a run's output could not be read; the result has no tail."""
comptime CODE_CONTAINER_REMOVE_FAILED: StaticString = "container-remove-failed"
"""A run's container could not be removed: the host is tainted and the run
keeps its slot."""
comptime CODE_SCRATCH_FAILED: StaticString = "scratch-failed"
"""A run's scratch directory could not be removed or made."""
comptime CODE_UNADOPTABLE_CONTAINER: StaticString = "unadoptable-container"
"""A container of an earlier process could not be taken over; it was stopped
and removed."""
comptime CODE_UNADOPTABLE_CONTAINER_KEPT: StaticString = "unadoptable-container-kept"
"""A container that could not be taken over could not be removed either; it
stays booked."""
comptime CODE_TAINT_WRITE_FAILED: StaticString = "taint-write-failed"
"""The taint marker could not be written; it is tried again each step."""
comptime CODE_OWED_FAILED: StaticString = "owed-record-failed"
"""A record of owed post-job checks could not be written or removed."""
comptime CODE_OWED_UNREADABLE: StaticString = "owed-records-unreadable"
"""The records of owed post-job checks could not be listed at the start."""
comptime CODE_OWED_INCOMPLETE: StaticString = "owed-record-incomplete"
"""A record of owed post-job checks does not name its run whole."""
comptime CODE_OWED_CHECKED: StaticString = "owed-checked"
"""The post-job checks an earlier process owed ran at the start and passed."""
comptime CODE_HELD_FAILED: StaticString = "held-record-failed"
"""A record of a held result, or the retired list, could not be written."""
comptime CODE_HELD_UNREADABLE: StaticString = "held-record-unreadable"
"""A record of a held result could not be read at the start; it is removed."""
comptime CODE_SILENCE_STOP: StaticString = "silence-stop"
"""The server was not heard for the silence bound."""
comptime CODE_HOST_STOP: StaticString = "host-stop"
"""The agent is ending and stops its jobs."""

# ---- taint reasons (lifecycle/taint.rs, `reason`) ---------------------------

comptime REASON_HOST_JOB: StaticString = "host-job"
"""A job that may change the host ran on it."""
comptime REASON_RESIDUE: StaticString = "residue"
"""A post-job check found something a job left."""
comptime REASON_UNCHECKED: StaticString = "unchecked"
"""A post-job check could not run."""
comptime REASON_CLEANUP_FAILED: StaticString = "cleanup-failed"
"""A run's cleanup failed."""
comptime REASON_MARKER_UNREADABLE: StaticString = "marker-unreadable"
"""The taint marker is there and cannot be read: it is never taken for an
absent one."""
comptime REASON_CHECK_OWED: StaticString = "check-owed"
"""An earlier process owed post-job checks this one could not pass."""

# ---- check codes (integrity/mod.rs) -----------------------------------------

comptime CHECK_PROCESS_AS_JOB_USER: StaticString = "process-as-job-user"
"""A process of the job's user is left on the host after the job."""
comptime CHECK_PROCESSES_UNREADABLE: StaticString = "processes-unreadable"
"""The host's processes could not be read, so the check could not run."""

# ---- bounds -----------------------------------------------------------------

comptime CHECK_DETAIL_MAX: Int = 256
"""The most bytes of a check's detail that are kept (lifecycle/finding.rs)."""


def cut_text(text: String, max_bytes: Int) -> String:
    """`text` cut to at most `max_bytes` bytes at a character boundary."""
    if text.byte_length() <= max_bytes:
        return text.copy()
    var bytes = text.as_bytes()
    var end = max_bytes
    # A UTF-8 continuation byte is 0b10xxxxxx: step back to the start of a
    # character.
    while end > 0 and (bytes[end] & 0xC0) == 0x80:
        end -= 1
    return String(text[byte=0:end])


def sort_strings(mut items: List[String]):
    """Sorts `items` in byte order, in place (a merge sort: stable, and at most
    n log n comparisons for the lists of a state root)."""
    var n = len(items)
    if n < 2:
        return
    var scratch = items.copy()
    var width = 1
    while width < n:
        var start = 0
        while start < n:
            var mid = min(start + width, n)
            var end = min(start + 2 * width, n)
            var i = start
            var j = mid
            var k = start
            while i < mid and j < end:
                if items[j] < items[i]:
                    scratch[k] = items[j].copy()
                    j += 1
                else:
                    scratch[k] = items[i].copy()
                    i += 1
                k += 1
            while i < mid:
                scratch[k] = items[i].copy()
                i += 1
                k += 1
            while j < end:
                scratch[k] = items[j].copy()
                j += 1
                k += 1
            start += 2 * width
        items = scratch.copy()
        width *= 2


# ---- result details the agent writes (lifecycle/codes.rs, `detail`) ---------

comptime DETAIL_SCRATCH_FAILED: StaticString = "scratch-failed"
"""A run's scratch directory could not be made: it never started."""
comptime DETAIL_RUNTIME_FAILED: StaticString = "runtime-failed"
"""The runtime could not create or start a run's container."""
comptime DETAIL_GPU_UNSUPPORTED: StaticString = "gpu-unsupported"
"""A start asks for a GPU on a host whose containers cannot use one."""
comptime DETAIL_FILES_UNSUPPORTED: StaticString = "files-unsupported"
"""A start carries run files and the agent has no run files directory."""
comptime DETAIL_FILES_NEED_CONTAINER: StaticString = "files-need-container"
"""A host start carries run files: they are delivered to contained jobs
only."""
comptime DETAIL_EGRESS_UNCHECKED: StaticString = "egress-unchecked"
"""A start asks for network the agent cannot check."""
comptime DETAIL_TAINT_FAILED: StaticString = "taint-failed"
"""The taint of a host start could not be written: it is not started."""
