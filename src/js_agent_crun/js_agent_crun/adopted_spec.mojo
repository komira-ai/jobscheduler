# =============================================================================
# adopted_spec.mojo: the container of an adopted run, rebuilt from what its
# sidecar records, and what a container's end becomes for the lifecycle: the
# exit, the tail of what the run wrote, and whether its host's memory killed
# it.
#
# The port of `adopted_spec`, `exit_of`, `end_of`, `concluded`,
# `not_run_words`, `log_tail_of` and `stream_text` of
# `crates/js-agent/src/crun/spec.rs`, of `text_of` of
# `crates/js-agent/src/cli_runtime/logs.rs`, and of `Oci::ended_as` of
# `crates/js-contain/src/oci/lease.rs` (the reading of `crun`'s log and the
# init's report).
#
# Differences from Rust:
# - The `Result<Ended, String>` of `ended_as` is an `EndedAs`: an exit code,
#   or the words of a container that did not run (a `NotRun` and an `Err` are
#   told apart by nothing after it, and both give the code 126).
# - `lossy_text` (js_contain) writes one replacement character for each byte
#   that is not part of a well-formed sequence, where `from_utf8_lossy` writes
#   one for each maximal run of them; a tail with invalid bytes may differ in
#   the number of replacement characters.
# - The warning `end_of` logs when the memory events cannot be read is a
#   field of the `Conclusion` for the caller to log.
# =============================================================================

from js_agent_core.runtime import Exit
from js_contain import (
    ContainerLimits,
    ContainerSpec,
    CrunDriver,
    DeviceNode,
    EnvVar,
    HostMount,
    Isolation,
    LeaseCgroup,
    OomOutcome,
    SharedMount,
    crun_words,
    init_words,
    lossy_text,
    read_text_or_empty,
    report_path,
)
from js_supervise import LogTail as Captured
from js_supervise import RunEnd, StreamTail
from js_wire import LogTail
from js_wire.limits import MAX_LOG_STREAM_LEN

from .lease_dirs import LeaseDirs

comptime EXEC_ROOT: StaticString = "/work"
"""Where the container sees the overlay of its (empty) input root, and where
the job starts."""
comptime NOT_RUN: Int32 = 126
"""The exit code of a container that did not run to an exit: `crun` or the
init reported an error, or `crun` could not be run."""
comptime KILLED: Int32 = 137
"""The exit code of a process the kernel killed (`SIGKILL`)."""


def adopted_spec(name: String, image_digest: String, lease: LeaseDirs, cgroup_parent: String) -> ContainerSpec:
    """The container of an adopted run, rebuilt from what its sidecar records:
    what a stop, an end, the pid ask and the image collection read of it (its
    name, directory, image digest and cgroup). The bundle exists already and
    the container is never made again, so the rest is empty, and the isolation
    is left contained."""
    return ContainerSpec(
        name=name.copy(),
        image=image_digest.copy(),
        image_digest=image_digest.copy(),
        dir=lease.dir.copy(),
        mounted_root=Optional[String](),
        cgroup_parent=cgroup_parent.copy(),
        isolation=Isolation.CONTAINED,
        exec_root=String(EXEC_ROOT),
        input_root=lease.root.copy(),
        upper=lease.upper.copy(),
        overlay_work=lease.work.copy(),
        working_directory=String(),
        env=List[EnvVar](),
        argv=List[String](),
        limits=ContainerLimits(),
        shared=List[SharedMount](),
        mounts=List[HostMount](),
        devices=List[DeviceNode](),
        fuse=False,
        fuse_device=False,
        listen_ports=List[UInt16](),
    )


struct EndedAs(Copyable, Movable):
    """How a container ended, as `crun`'s log and the init's report read it:
    it ran and exited with `code`, or it did not run and `words` say why."""

    var code: Int32
    """The exit code, when `words` is none."""
    var words: Optional[String]
    """What `crun` or the init gave for a container that did not run to an
    exit."""

    def __init__(out self, code: Int32, var words: Optional[String]):
        self.code = code
        self.words = words^

    @staticmethod
    def exited(code: Int32) -> Self:
        """It ran and exited with `code`."""
        return Self(code, None)

    @staticmethod
    def not_run(var words: String) -> Self:
        """It did not run to an exit."""
        return Self(NOT_RUN, Optional[String](words^))


def ended_as(lease: String, end: RunEnd) -> EndedAs:
    """How the run whose lease directory is `lease` and whose `crun run` ended
    as `end` ended: the exit 0 as it is; another code as it is, unless `crun`'s
    log or the init's report in the lease hold an error, which makes it a
    container that did not run (`exited <code>`); a failure of `crun` itself as
    one that did not run, with its words."""
    if end.is_failed():
        return EndedAs.not_run(end.why.copy())
    if end.code == 0:
        return EndedAs.exited(0)
    var log = read_text_or_empty(CrunDriver.log_path(lease))
    var report = read_text_or_empty(report_path(lease))
    if crun_words(log).byte_length() == 0 and init_words(report).byte_length() == 0:
        return EndedAs.exited(end.code)
    return EndedAs.not_run("exited " + String(end.code))


struct TailText(Copyable, Movable):
    """The text of one stream of a tail, and whether the job wrote bytes that
    it lacks."""

    var text: String
    """The text."""
    var cut: Bool
    """Whether bytes the job wrote are missing from it."""

    def __init__(out self, var text: String, cut: Bool):
        self.text = text^
        self.cut = cut


def text_of(bytes: List[UInt8], started_inside: Bool) -> TailText:
    """`bytes` as text of at most `MAX_LOG_STREAM_LEN` bytes, keeping the end,
    and whether the end was cut again to fit. `started_inside` says the bytes
    may begin inside a character, whose rest is skipped."""
    var start = 0
    if started_inside:
        while start < 3 and start < len(bytes) and (bytes[start] & 0xC0) == 0x80:
            start += 1
    var rest = List[UInt8]()
    for i in range(start, len(bytes)):
        rest.append(bytes[i])
    var text = lossy_text(rest)
    var over = text.byte_length() - MAX_LOG_STREAM_LEN
    if over > 0:
        var raw = text.as_bytes()
        var at = over
        while at < len(raw) and (raw[at] & 0xC0) == 0x80:
            at += 1
        return TailText(String(text[byte=at : len(raw)]), True)
    return TailText(text^, False)


def _stream_text(stream: StreamTail, after: List[UInt8]) -> TailText:
    """One stream's text, with `after` appended to it (on a line of its own),
    and whether the job wrote bytes that the text lacks."""
    var dropped = stream.total > UInt64(len(stream.bytes))
    var bytes = stream.bytes.copy()
    if len(after) > 0 and len(bytes) > 0 and bytes[len(bytes) - 1] != 10:
        bytes.append(10)
    bytes.extend(Span(after))
    var made = text_of(bytes, dropped)
    return TailText(made.text.copy(), dropped or made.cut)


def log_tail_of(captured: Captured, report: Optional[String]) -> LogTail:
    """The tail of what a run wrote, as the result carries it: each stream at
    most `MAX_LOG_STREAM_LEN` bytes of UTF-8 (invalid bytes replaced, the cut
    at a character), `truncated` when the job wrote more than a tail holds. A
    ring that dropped older bytes may begin inside a character: its first
    bytes are skipped. `report`, the words of a container that did not run,
    ends the standard error, so that they reach the result."""
    var out = _stream_text(captured.stdout, List[UInt8]())
    var words = List[UInt8]()
    if report:
        var line = "crun: " + String(report.value().rstrip()) + "\n"
        words.extend(Span(line.as_bytes()))
    var err = _stream_text(captured.stderr, words)
    return LogTail(out.text.copy(), err.text.copy(), out.cut or err.cut)


struct Conclusion(Copyable, Movable):
    """What a run's end is to the lifecycle."""

    var exit: Exit
    """The exit status of the job, or `NOT_RUN`; `KILLED` and flagged out of
    memory when the kernel's killer ran for a limit inside the lease."""
    var tail: LogTail
    """The tail of what the run wrote."""
    var host_memory: Bool
    """Whether its host's memory killed it (the killer ran in the lease for no
    limit of its own)."""
    var warning: Optional[String]
    """Why the memory events of the lease could not be read, when they could
    not: the end is then the exit as `crun` gave it."""

    def __init__(out self, exit: Exit, var tail: LogTail, host_memory: Bool, var warning: Optional[String]):
        self.exit = exit
        self.tail = tail^
        self.host_memory = host_memory
        self.warning = warning^


def conclude(
    ended: EndedAs, captured: Captured, cgroup: LeaseCgroup, backstop: Optional[UInt64]
) -> Conclusion:
    """What a container's end is: the exit (`NOT_RUN` for one that did not
    run; flagged out of memory only when the kernel's killer ran for a limit
    inside the lease, a node short of memory is not the booking's fault), the
    tail, and whether the host's memory killed it, with the kernel's account
    read from the lease's cgroup (`memory.events`, and the actions cgroup's
    `memory.events.local`). A cgroup that cannot be read says nothing of an OOM
    kill. The lease has no `memory.max`, so js_contain is given none."""
    var tail = log_tail_of(captured, ended.words)
    var oom = Optional[OomOutcome]()
    var warning = Optional[String]()
    try:
        oom = cgroup.oom_outcome(None, backstop)
    except e:
        warning = Optional[String](
            "the memory events of the lease cannot be read, so its end is reported as crun gave it, never as an OOM kill: "
            + String(e)
        )
    var host_memory = Bool(oom) and oom.value().is_busy_node()
    var own = Bool(oom) and oom.value().is_own_limit()
    var code = ended.code
    if own:
        code = KILLED
    return Conclusion(Exit(code, own), tail^, host_memory, warning^)
