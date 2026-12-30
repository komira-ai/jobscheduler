# =============================================================================
# test_sizes.mojo: the sizes of the jobs that book nothing (`JobSizes`): the
# first eight tests of the Rust file; the rest are in test_sizes_more.mojo.
#
# Ported from crates/js-sched-placer/src/sizes_tests.rs.
#
# The helpers of that file (`capacity`, `bounds`, `needs`, `booked`, `of_class`,
# `output`, `exited`, `ran`, `runs`, `taught`, `size`, `queued`, `queued_by`) are
# `js_placer.testing_sizes`. `Quiet`, `placer()` and `pass()` (a placer over the
# host `a` and one pass of it) are not ported: the tests that went through them
# are in test_sizes_more.mojo over `sizes_pass`. The tests of the sub-modules of
# the Rust file (cold, fallback, kill, named, client, farm, follows_use,
# memory_series, burst, at_booking, signal, swap) are in files of their own.
# A Rust `Duration` is a `UInt64` of nanoseconds here (`SEC` is one second).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobEnd, JobRecord, JobSpec, Needs, SizedFrom
from js_sizing import Bounds, Day, GIB, MIB
from js_types import ImageDigestRef
from js_types.sched import Resources
from js_placer import (
    JobSizes,
    bounds_of,
    key_of,
    observe,
    sized,
    sized_from,
    set_bounds,
)
from js_placer.testing import Tables, spec_of
from js_placer.testing_sizes import (
    MODULE_COLD,
    booked,
    bounds,
    capacity,
    needs,
    of_class,
    output,
    exited,
    queued,
    queued_by,
    ran,
    runs,
    size,
    taught,
)

comptime SEC: UInt64 = 1_000_000_000


def _books(
    sizes: JobSizes, job: JobRecord, cpu: UInt64, memory: UInt64, msg: String = ""
) raises:
    """Asserts that `sizes` books `cpu` millicores and `memory` bytes for `job`."""
    var got = size(sizes, job)
    assert_equal(got[0], cpu, msg + " (cpu)")
    assert_equal(got[1], memory, msg + " (memory)")


def _memory_of(sizes: JobSizes, job: JobRecord) raises -> UInt64:
    """The memory `sizes` books for `job`."""
    var got = size(sizes, job)
    return got[1]


def _head(jobs: List[JobRecord], n: Int) -> List[JobRecord]:
    """The first `n` of `jobs`."""
    var out = List[JobRecord]()
    for i in range(n):
        out.append(jobs[i].copy())
    return out^


def _rep(text: String, n: Int) -> String:
    """`text` `n` times."""
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _hex(value: Int, width: Int) -> String:
    """`value` in lower-case hex, zero-padded to `width` digits."""
    var digits = String("0123456789abcdef")
    var reversed = List[String]()
    var rest = value
    while rest > 0:
        reversed.append(String(digits[byte = rest % 16 : rest % 16 + 1]))
        rest //= 16
    var text = String("")
    for _ in range(width - len(reversed)):
        text += "0"
    for i in range(len(reversed) - 1, -1, -1):
        text += reversed[i]
    return text^


def _digest_image(name: String, digit: String) raises -> ImageDigestRef:
    """The image `name` at the digest of 64 times `digit`."""
    return ImageDigestRef.parse(name + "@sha256:" + _rep(digit, 64))


def _one(text: String) -> List[String]:
    """A list of the one string `text`."""
    var out = List[String]()
    out.append(text)
    return out^


# Asserts that a job that books nothing is booked the default cold size (22 cores and 4 GiB,
# held at a quarter of the largest host's cores and at its bookable memory) while neither its class nor its client
# has runs, that a job that names both its CPU and its memory, and one that books the whole
# host, are booked as they ask, and that before any host is known every job is left as it is.
# Catches a cold size held at the smallest host (half a core and 2 GiB here), a sizing that
# overrides a declared booking, and a whole-host job made a share.
def test_a_job_that_books_nothing_is_booked_the_cold_size_until_its_class_has_runs() raises:
    var sizes = JobSizes.new()
    var nothing = queued("nothing", of_class("build", needs(0, 0)))
    assert_true(sized(sizes, nothing, Day(0)) == nothing, "no host known: as it is")
    var hosts = List[Resources]()
    hosts.append(capacity(2000, 2 * GIB))
    hosts.append(capacity(16_000, 16 * GIB))
    set_bounds(sizes, bounds_of(hosts))
    _books(sizes, nothing, 4000, 4 * GIB)
    var declared = queued("declared", of_class("build", needs(500, GIB)))
    assert_true(sized(sizes, declared, Day(0)) == declared)
    var whole = queued("whole", of_class("build", Needs.whole_host()))
    assert_true(sized(sizes, whole, Day(0)) == whole)


# Asserts that a job that names only its CPU keeps it and has its memory sized, and one that
# names only its memory keeps it and has its CPU sized, every other dimension kept. Catches a
# sizing that replaces a named dimension, or drops the disk or the GPUs.
def test_a_dimension_the_job_names_is_kept_and_only_the_other_is_sized() raises:
    var sizes = JobSizes.with_cold(MODULE_COLD)
    set_bounds(sizes, Optional[Bounds](bounds()))
    var cpu_only = queued("cpu-only", of_class("build", needs(500, 0)))
    _books(sizes, cpu_only, 500, 4 * GIB)
    var disk = needs(0, GIB).resources().with_disk_bytes(7)
    var memory_only = queued("memory-only", of_class("build", Needs.shape(disk^)))
    var got = sized(sizes, memory_only, Day(0))
    assert_true(got.spec.needs.is_shape(), "a share is sized as a share")
    var resources = got.spec.needs.resources()
    assert_equal(resources.cpu_millis(), UInt64(2000))
    assert_equal(resources.memory_bytes(), GIB)
    assert_equal(resources.disk_bytes(), UInt64(7))
    assert_equal(resources.gpus(), UInt64(0))


# Asserts that the successful runs of a class size its next job from them, from even the
# first: the memory is `1.2 x` their peak plus 128 MiB rounded up to 256 MiB (2 GiB peaks give
# 2.75 GiB, whether four runs or five) and the CPU what they used per second (30 s of CPU in
# 10 s is three cores, under the quarter of the host's cores a class may book). Another class
# of the same client books from that client's history (the same figures); a class of another
# client, which has none, is still cold. Catches a young class held at the cold booking, a CPU
# not learned, and a history shared across clients.
def test_runs_size_the_class_from_their_peak_and_cpu_and_a_new_class_from_its_clients() raises:
    var tables = Tables()
    var end = exited(0, 2 * GIB, 30 * SEC)
    var jobs = runs(tables, "build", 5, "build", booked(2000, 4 * GIB), end)
    var next = queued("next", of_class("build", needs(0, 0)))
    var four = taught(_head(jobs, 4), booked(2000, 4 * GIB))
    _books(four, next, 3000, 11 * 256 * MIB)
    var five = taught(jobs, booked(2000, 4 * GIB))
    _books(five, next, 3000, 11 * 256 * MIB)
    var other = queued("other", of_class("test", needs(0, 0)))
    _books(five, other, 3000, 11 * 256 * MIB, "the client's")
    var from_other = sized_from(five, other, Day(0))
    assert_true(Bool(from_other) and from_other.value() == SizedFrom.Fallback)
    var stranger = queued_by(
        Optional[String]("stranger"), "stranger", of_class("test", needs(0, 0))
    )
    _books(five, stranger, 2000, 4 * GIB, "another client: cold")
    var from_stranger = sized_from(five, stranger, Day(0))
    assert_true(Bool(from_stranger) and from_stranger.value() == SizedFrom.Cold)


def _task(at: Int) raises -> JobSpec:
    """The spec of the action `at`: no command, and the arguments of a build farm's job."""
    var spec = spec_of(needs(0, 0), 600)
    spec.command = List[String]()
    spec.args = List[String]()
    spec.args.append("--action")
    spec.args.append(_hex(at, 64) + "/1234")
    spec.args.append("--lease")
    spec.args.append("lease-" + String(at))
    spec.args.append("--deadline-ms")
    spec.args.append(String(600_000 + at))
    return spec^


# Asserts that runs of one image and command that name no class share a history although
# each names its own action digest, lease and deadline in its arguments (as each job of a
# build farm does): after five runs of 2 GiB peak and three cores, the next run with other
# arguments books what they used, not the cold size. Catches a class that holds the
# arguments, which makes every run its own class and books every one of them cold.
def test_runs_that_differ_only_in_their_arguments_share_one_history() raises:
    var tables = Tables()
    var jobs = List[JobRecord]()
    for at in range(5):
        jobs.append(
            ran(
                tables,
                "action-" + String(at),
                Optional[String](),
                _task(at),
                booked(2000, 4 * GIB),
                exited(0, 2 * GIB, 30 * SEC),
            )
        )
    var sizes = taught(jobs, booked(2000, 4 * GIB))
    var next = queued("action-next", _task(99))
    _books(sizes, next, 3000, 11 * 256 * MIB)


def _labelled(id: String, arg: String) raises -> JobRecord:
    """The queued job `id` of the class `build` by its label, with the argument `arg`."""
    var spec = of_class("build", needs(0, 0))
    spec.args = _one(arg)
    return queued(id, spec)


def _run_of(
    id: String, digit: String, command: String, arg: String
) raises -> JobRecord:
    """The queued job `id` of the image `team/app` at the digest of `digit`, command `command`
    and argument `arg`, with no label."""
    var spec = spec_of(needs(0, 0), 600)
    spec.command = _one(command)
    spec.image = Optional[ImageDigestRef](_digest_image("team/app", digit))
    spec.args = _one(arg)
    return queued(id, spec)


# Asserts that the class is the label's value when the job has one, whatever its image's
# digest, command or arguments (each run of a build names a new commit), and its image's
# name and command otherwise, without the image's digest or the arguments; and that two
# clients, or two platforms, never share a class. Catches a key that holds the commit, the
# digest or the arguments, or that pools tenants or platforms.
def test_the_class_is_the_label_else_the_command_under_the_client_and_platform() raises:
    var tables = Tables()
    var one = _labelled("one", "abc123")
    assert_true(key_of(one) == key_of(_labelled("two", "def456")))
    var plain = key_of(_run_of("a", "a", "run", "x"))
    assert_true(
        plain == key_of(_run_of("b", "b", "run", "x")), "the digest is not the class"
    )
    assert_true(plain == key_of(_run_of("c", "a", "run", "y")), "nor are the arguments")
    assert_true(plain != key_of(_run_of("d", "a", "bench", "x")), "the command is")
    var renamed = spec_of(needs(0, 0), 600)
    renamed.image = Optional[ImageDigestRef](_digest_image("team/other", "a"))
    renamed.args = _one("x")
    assert_true(plain != key_of(queued("renamed", renamed)), "the image's name is")
    assert_true(plain != key_of(one), "a label is not a command")
    var bare = spec_of(needs(0, 0), 600)
    bare.image = Optional[ImageDigestRef]()
    assert_true(plain != key_of(queued("bare", bare)))
    var alice = ran(
        tables,
        "alice-run",
        Optional[String]("alice"),
        of_class("build", needs(0, 0)),
        booked(1, 1),
        exited(0, 1, 0),
    )
    assert_true(key_of(alice) != key_of(one), "a client is its own tenant")
    var arm = of_class("build", needs(0, 0))
    arm.constraints.os = Optional[String]("linux")
    arm.constraints.arch = Optional[String]("aarch64")
    assert_true(key_of(queued("arm", arm)) != key_of(one))


# Asserts that a run stopped for memory raises its class above the booking it died at: the
# next job of the class books twice that booking, where a cold job of it booked 4 GiB.
# Catches a kill read as a low sample (the class would stay at the size that killed it).
def test_a_memory_kill_raises_the_class_to_twice_the_booking_it_died_at() raises:
    var tables = Tables()
    var killed = JobEnd.memory(Optional[Int32](), output(4 * GIB, 5 * SEC))
    var job = ran(
        tables,
        "killed",
        Optional[String](),
        of_class("build", needs(0, 0)),
        booked(2000, 4 * GIB),
        killed^,
    )
    var jobs = List[JobRecord]()
    jobs.append(job^)
    var sizes = taught(jobs, booked(2000, 4 * GIB))
    var next = queued("next", of_class("build", needs(0, 0)))
    _books(sizes, next, 2000, 8 * GIB)


# Asserts that a class whose runs would need the host's whole bookable memory books all of
# it (and the CPU its runs used, a core), so it waits for an empty host rather than being
# cut. Catches an over-large class booked cold, where it would be killed.
def test_a_class_whose_runs_reach_the_host_books_all_of_its_memory() raises:
    var tables = Tables()
    var end = exited(0, 14 * GIB, 10 * SEC)
    var jobs = runs(tables, "huge", 2, "huge", booked(2000, 16 * GIB), end)
    var sizes = taught(jobs, booked(2000, 16 * GIB))
    var next = queued("next", of_class("huge", needs(0, 0)))
    _books(sizes, next, 1000, 16 * GIB)


def _end_of(prefix: String) -> JobEnd:
    """The end of a run of the kind `prefix`: failed, wall, cancelled or input."""
    if prefix == "failed":
        return exited(1, GIB // 4, 1 * SEC)
    var out = output(GIB // 4, 1 * SEC)
    if prefix == "wall":
        return JobEnd.wall_limit(Optional[Int32](), out^)
    if prefix == "cancelled":
        return JobEnd.cancelled(Optional[Int32](), out^)
    return JobEnd.input_failed(Optional[Int32](), String("input-unreadable"), out^)


# Asserts that runs that failed, were stopped at their wall limit, failed an input or were
# cancelled teach the memory nothing: five of each with a small peak leave the class at the
# cold booking. Catches a failed build's early, low peak lowering its class.
def test_failed_or_cancelled_runs_teach_the_memory_nothing() raises:
    var tables = Tables()
    var next = queued("next", of_class("build", needs(0, 0)))
    var prefixes = List[String]()
    prefixes.append("failed")
    prefixes.append("wall")
    prefixes.append("cancelled")
    prefixes.append("input")
    for prefix in prefixes:
        var jobs = runs(
            tables, prefix, 5, "build", booked(2000, 4 * GIB), _end_of(prefix)
        )
        var sizes = JobSizes.with_cold(MODULE_COLD)
        set_bounds(sizes, Optional[Bounds](bounds()))
        for job in jobs:
            var was_taught = observe(sizes, job, booked(2000, 4 * GIB))
            assert_false(was_taught, String(job.id.as_str()) + " is seen and teaches nothing")
        assert_equal(_memory_of(sizes, next), 4 * GIB, prefix)


def main() raises:
    test_a_job_that_books_nothing_is_booked_the_cold_size_until_its_class_has_runs()
    test_a_dimension_the_job_names_is_kept_and_only_the_other_is_sized()
    test_runs_size_the_class_from_their_peak_and_cpu_and_a_new_class_from_its_clients()
    test_runs_that_differ_only_in_their_arguments_share_one_history()
    test_the_class_is_the_label_else_the_command_under_the_client_and_platform()
    test_a_memory_kill_raises_the_class_to_twice_the_booking_it_died_at()
    test_a_class_whose_runs_reach_the_host_books_all_of_its_memory()
    test_failed_or_cancelled_runs_teach_the_memory_nothing()
    print("test_sizes: PASS")
