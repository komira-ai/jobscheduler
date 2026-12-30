# =============================================================================
# curve_reading.mojo: what a host's reading says of its CPU, in the terms of
# the host sum (`js_sizing.HostSum`).
#
# The port of crates/js-sched-placer/src/curve_reading.rs (the whole file).
#
# The reading is the cores the host's newest window demanded, with the VMs'
# CPU. The host term `h` is the reading less what the jobs the host holds are
# predicted to be using and less `L`, what the scheduler holds on the host
# beyond its jobs:
#
#   - a job that had started by the time the window opened was in it for the
#     whole window: its predicted figure now is subtracted whole;
#   - a job that started inside the window was in it for the share of the
#     window it ran (`closed - started` over `closed - opened`): that share of
#     its predicted figure is subtracted;
#   - a job that started when the window closed or after, a job placed and not
#     started, and one whose start is not known are in no reading: nothing of
#     them is subtracted;
#   - a job whose host reported its end is no term of the sum: its measured
#     mean CPU is subtracted for the share of the window it ran before its end
#     (`ended_in_reading`).
#
# A reading in which no job ran is the host's own use, and its host term is
# never above 0. A host with no usable reading, or whose newest window is not
# known, has no host term.
#
# Differences from Rust:
#   - The tuples `(opened, closed)` of a window and `(started, ended)` of a run
#     are separate `UInt64` arguments, in the order `opened, closed` after the
#     job's own figures.
#   - `scale` is `js_placer._arith.scale`, where Rust has `super::scale` of
#     curve_room.rs.
#   - The host term is an `Int128`, as Rust's `i128`.
# =============================================================================

from js_sched import LoadView

from ._arith import U64_MAX, sat_add, sat_sub, scale


def leases_of(view: LoadView, flat_sum: UInt64) -> UInt64:
    """`L`: what the scheduler holds on a host beyond its jobs, in millicores:
    its leases and VMs less what the host's live jobs book, `flat_sum`. It is
    the bookings alone, also for a host in fallback: the CPU the scheduler
    charges such a host before a new lease can be more, and that floor is not
    held CPU: the jobs' terms hold what each job books, and the floor on top
    would count it a second time."""
    var bookings = sat_add(view.predicted_cpu_millis, view.vm_cpu_millis)
    return sat_sub(bookings, flat_sum)


def reading_of(view: LoadView) -> Optional[UInt64]:
    """What the host's newest window read, in millicores, with the VMs' CPU;
    none for a host with no usable reading."""
    if view.fallback or not view.measured_newest_cpu_millis:
        return Optional[UInt64]()
    var newest = UInt64(view.measured_newest_cpu_millis.value())
    return Optional[UInt64](sat_add(newest, view.vm_cpu_millis))


def in_reading(predicted: UInt64, started: Optional[UInt64], opened: UInt64, closed: UInt64) -> UInt64:
    """The part of `predicted`, what a job that started at `started`
    (milliseconds of farm time) is predicted to be using now, that the reading
    of the window `(opened, closed)` holds: all of it when the job had started
    by the time the window opened, the share of the window it ran when it
    started inside it, and none when it started when the window closed or
    later, or has not started or its start is not known."""
    if not started:
        return 0
    var at = started.value()
    if at <= opened:
        return predicted
    if at >= closed:
        return 0
    var ran = UInt128(closed - at)
    var held = UInt128(predicted) * ran // UInt128(closed - opened)
    if held > UInt128(U64_MAX):
        return U64_MAX
    return UInt64(held)


def ran_in(started: Optional[UInt64], opened: UInt64, closed: UInt64) -> Bool:
    """Whether a job that started at `started` (milliseconds of farm time) ran
    in the window `(opened, closed)`: it had started by the time the window
    opened, or started before it closed. A job not started, or whose start is
    not known, did not."""
    if not started:
        return False
    var at = started.value()
    return at <= opened or at < closed


def ran_ms(started: UInt64, ended: UInt64, opened: UInt64, closed: UInt64) -> UInt64:
    """How long, in milliseconds, a job that ran from `started` to `ended`
    (milliseconds of farm time) ran inside the window `(opened, closed)`."""
    var upper = ended if ended < closed else closed
    var lower = started if started > opened else opened
    return sat_sub(upper, lower)


def ended_in_reading(mean: UInt64, started: UInt64, ended: UInt64, opened: UInt64, closed: UInt64) -> UInt64:
    """The part of `mean`, the mean CPU of the run of a job that ended, that the
    reading of the window `(opened, closed)` holds: the share of the window it
    ran before its end (`ran_ms`)."""
    var length = sat_sub(closed, opened)
    if length < 1:
        length = 1
    return scale(mean, ran_ms(started, ended, opened, closed), length)


def host_term(reading: UInt64, in_reading: UInt64, leases: UInt64, jobs_ran: Bool) -> Int128:
    """The host term `h`, in millicores, signed: what the `reading` shows beyond
    what the jobs it holds (`in_reading`) and the scheduler's other leases
    `leases` are predicted to use; when no job ran in the reading (`jobs_ran`
    false) that is the host's own use, and the term is never above 0."""
    var term = Int128(reading) - Int128(in_reading) - Int128(leases)
    if jobs_ran or term <= 0:
        return term
    return 0
