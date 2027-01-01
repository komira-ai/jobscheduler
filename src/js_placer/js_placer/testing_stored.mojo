# =============================================================================
# testing_stored.mojo: the helpers of the tests of the learned sizes a server
# keeps in its store and of the teaching of the ended jobs (`sizes_stored`,
# `sizes_teach`): servers over the job tables, the rows of the sizes the store
# holds, the fixtures of rows, and the text of a history the tests compare.
#
# The port of the helpers of crates/js-sched-placer/src/sizes_stored_tests.rs,
# sizes_stored_curves_tests.rs and sizes_teach_tests.rs that more than one test
# file uses (`pub(super)` in Rust), with those of the three files that only one
# test uses where the Mojo tests name them here.
#
# Differences from Rust:
# - A server is a `JobSizes`, not a `SchedPlacer`: `sizes_in` is `placer_in` (the
#   host `a` of 88 cores and 256 GiB is known by `set_bounds`, as the walk of a
#   pass sets it) and `sizes_hostless` is `hostless`.
# - Tuples of the Rust helpers are flat arguments; `CurveRead` and `CurvesRead`
#   are the `(u16, Vec<u64>)` and the pair of `Option`s of `curves_at_0`, and
#   `NextServer` the pair `next_server` answers.
# - `moved_under` and `read_fails_before_next_commit` arm the `TestStore` of the
#   tables (`put_before_commits`, `fail_reads_before_next_commit`) where Rust
#   hooked `Interfere::before_next`.
# - `held_history`, `summaries`, `booked_as` and `teaching_text` are the text of
#   what Rust printed with `{:?}`: each names the fields it compares, and renders
#   the encoded form of a summary and of a class's records (the bytes a server
#   stores) where Rust printed the structs. Two histories are equal as text when
#   they are equal in every field they name.
# - `history` answers the freed runs (`FreedRun`) where Rust answered
#   `(JobRecord, Booked)` pairs.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_true

from js_caps import TextMap
from js_jobs import (
    Booked,
    ClientName,
    EndReason,
    IdSource,
    JobEnd,
    JobRecord,
    JobStore,
    NewJob,
    Output,
)
from js_jobs.store.core import MOST_TABLE_CHANGES
from js_jobs.store.freed import FreedRun
from js_jobs.store.sizes import SizesHead
from js_sizing import (
    Basis,
    Cfg,
    CPU_UNIT,
    Day,
    GIB,
    HeldOut,
    Instance,
    Key,
    MEMORY_SLOTS,
    MEMORY_UNIT,
    PlatformClass,
    Profile,
    SeriesWindow,
    Shape,
    StoredClass,
    StoredMemoryChecks,
    StoredRunCurves,
    StoredTailSpans,
    Summaries,
    Summary,
    encode_summary,
)
from js_state import Cond, ResumeToken, Revision, Store, StoreTime, Txn, Version
from js_types import JobId, Labels, SIZE_CLASS_LABEL, SIZE_FALLBACK_LABEL
from js_jobs._ordered import OrderedMap as JobsMap

from .sizes import JobSizes
from .sizes_base import bounds_of, day_of, key_of
from .sizes_class import ClassProfile, Curves
from .sizes_mean import MeanKeys, mean_keys_of
from .sizes_mean_on import set_bounds, size_of
from .sizes_observe_on import freed, observe
from .sizes_profile_ahead import CurveCache, Resource
from .sizes_profile_ahead_on import ahead_of
from .sizes_profile_curves import stored_curves
from .sizes_profile_on import memory_curve_of
from .sizes_stored import LoadedSizes, SUMMARY, row_name
from .sizes_stored_on import load_sizes
from .sizes_teach import BRIDGE_PAGES, Teaching
from .sizes_teach_on import begin_teaching, read_page, teach
from .testing import Tables, at, host, spec_of
from .testing_curves import queued_of, teach_both
from .testing_sizes import (
    booked,
    capacity,
    exited,
    needs,
    of_class,
    output,
    ran,
    runs,
    sizes_pass,
    submit,
)
from .testing_store import TestStore

# The farm time of the servers: after every run the tests record.
comptime NOW_MS: UInt64 = 5_000_000

# The head's key, as the job store names it.
comptime HEAD: String = "sizes/head"

# Nanoseconds in a second.
comptime _SECOND_NS: UInt64 = 1_000_000_000


def row_key(name: String) -> String:
    """The key of the row named `name`, as the job store names it."""
    return "sizes/row/" + name


def secs(n: UInt64) -> StoreTime:
    """The store's time `n` seconds after its origin."""
    return StoreTime(n * _SECOND_NS)


def sizes_hostless(curves: Curves) -> JobSizes:
    """Sizes in mode `curves` that know no host."""
    return JobSizes.new().with_curves(curves)


def sizes_in(curves: Curves) -> JobSizes:
    """Sizes in mode `curves` over the host `a` of 88 cores and 256 GiB."""
    var sizes = sizes_hostless(curves)
    set_bounds(sizes, bounds_of([capacity(88_000, 256 * GIB)]))
    return sizes^


def start(mut sizes: JobSizes, tables: Tables) raises -> Optional[Teaching]:
    """`start` over the job tables of `tables`."""
    var loaded = load_sizes(tables.jobs, sizes)
    if loaded:
        return Optional[Teaching]()
    return Optional[Teaching](
        begin_teaching(tables.jobs, sizes, at(NOW_MS), BRIDGE_PAGES)
    )


def put(tables: Tables, key: String, var value: List[UInt8]) raises:
    """Writes `value` under `key` straight to the store under the job tables,
    as another server's write would."""
    var txn = Txn().put(key, value^, Cond.any())
    _ = tables.store[].inner()[].txn(txn^)


def row_names(tables: Tables) raises -> List[String]:
    """The names of the rows of the sizes the store holds (the first page)."""
    var page = tables.jobs.sizes_rows(Optional[ResumeToken]())
    var out = List[String]()
    for i in range(len(page.rows)):
        out.append(page.rows[i].name.copy())
    return out^


def head_of(tables: Tables) raises -> Tuple[StoreTime, Version]:
    """The head the store holds: its writer and its version."""
    var stored = tables.jobs.sizes_head()
    assert_true(
        Bool(stored) and Bool(stored.value().head),
        "testing_stored: the store holds no readable head",
    )
    return Tuple(stored.value().head.value().writer, stored.value().version)


def writer_secs(tables: Tables) raises -> UInt64:
    """The whole seconds of the start of the server that wrote the head the
    store holds: the store's clock moves a few milliseconds at each commit, so a
    start is stamped just after the second it was set to."""
    return head_of(tables)[0].ns // _SECOND_NS


def moved_under(store: ArcPointer[TestStore], left: Int):
    """Before each of the next `left` commits, another server, one that started
    at 1 s, writes the head again."""
    if left != 0:
        var head = SizesHead(secs(1), JobsMap[JobId, Booked]())
        store[].put_before_commits(HEAD, head.encode(), left)


def read_fails_before_next_commit(store: ArcPointer[TestStore], reads: Int):
    """Before the next commit, the store fails every read after the first
    `reads` of them, until it is armed again."""
    store[].fail_reads_before_next_commit(reads)


def summary_row(name: String) -> Tuple[Key, List[UInt8]]:
    """A summary's row: the key of the class `name` and the stored form of a
    summary of it."""
    var key = Key(
        Instance("kbf"),
        PlatformClass(name),
        Basis.Cgroup,
        Shape(7),
        Optional[Cfg](),
    )
    return Tuple(key^, encode_summary(Summary(Basis.Cgroup, Day(3))))


def class_row() -> List[UInt8]:
    """A class's row that learned no run."""
    return StoredClass(
        Profile(CPU_UNIT),
        SeriesWindow(),
        Profile(MEMORY_UNIT),
        HeldOut(),
        9,
    ).encode()


def memory_checks() -> StoredMemoryChecks:
    """What a class's memory checks row holds: two runs of its whole-series
    window and two of its held-out window, one of each a miss."""
    var checks = StoredMemoryChecks()
    checks.series.push(True)
    checks.series.push(False)
    checks.scored.push(False, True)
    checks.scored.push(True, False)
    return checks^


def key_of_class(class_: String) raises -> Key:
    """The key of the class `class_`, as a job of it is keyed."""
    var tables = Tables()
    return key_of(queued_of(tables, "probe", class_))


def _held(sizes: JobSizes, key: Key) raises -> ClassProfile:
    """The profiles of the class `key` of `sizes`; raises when it is not held."""
    assert_true(
        Bool(sizes.profiles), "testing_stored: the sizes keep no profiles"
    )
    var class_ = sizes.profiles.value().get(key)
    assert_true(Bool(class_), "testing_stored: the class is not held")
    return class_.take()


def memory_of(sizes: JobSizes, key: Key) raises -> StoredMemoryChecks:
    """What `sizes` holds of the memory checks of the class `key`."""
    return _held(sizes, key).stored_memory()


def spans_of(sizes: JobSizes, key: Key) raises -> Tuple[StoredTailSpans, Int]:
    """What `sizes` holds of the spans of the class `key`, and how many memory
    runs its profile keeps."""
    var class_ = _held(sizes, key)
    return Tuple(class_.stored_spans(), class_.stored().memory.runs())


def curves_of(sizes: JobSizes, key: Key) raises -> StoredRunCurves:
    """What `sizes` holds of the series of the class `key`."""
    return stored_curves(_held(sizes, key))


@fieldwise_init
struct CurveRead(Copyable, Equatable, Movable):
    """A curve as the tests read it: its period in seconds and its points."""

    var period_secs: UInt16
    """The period, in seconds."""
    var values: List[UInt64]
    """The points."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.period_secs == other.period_secs
            and self.values == other.values
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct CurvesRead(Copyable, Equatable, Movable):
    """The CPU and memory curves a class books a new job by."""

    var cpu: Optional[CurveRead]
    """The CPU curve: its period and its points in millicores."""
    var memory: Optional[CurveRead]
    """The memory curve: its period and its points in MiB."""

    def __eq__(self, other: Self) -> Bool:
        return _same_read(self.cpu, other.cpu) and _same_read(
            self.memory, other.memory
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def _same_read(a: Optional[CurveRead], b: Optional[CurveRead]) -> Bool:
    """Whether `a` and `b` are both none or the same curve."""
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


def _read_of(
    sizes: JobSizes, keys: MeanKeys, resource: Resource, mib: Bool
) -> Optional[CurveRead]:
    """The curve the class of `keys` has for `resource` at age 0 and `NOW_MS`,
    in seconds and millicores or MiB; none when it has none."""
    var cache = CurveCache()
    var ahead = ahead_of(sizes, keys, resource, 0, at(NOW_MS), cache)
    if not ahead or not ahead.value().curve:
        return Optional[CurveRead]()
    var curve = ahead.value().curve.value().copy()
    var shift: UInt64 = 20 if mib else 0
    var values = List[UInt64]()
    var points = curve.values()
    for i in range(len(points)):
        values.append(points[i] >> shift)
    return Optional[CurveRead](
        CurveRead(UInt16(curve.period_ms() // 1_000), values^)
    )


def curves_at_0(sizes: JobSizes, key: Key) -> CurvesRead:
    """What `sizes` holds of the curves of the class `key`: its CPU period and
    points in millicores, and its memory period and points in MiB, as a new job
    of it is charged."""
    var keys = MeanKeys(
        key.copy(),
        Optional[Key](),
        Optional[Key](),
        Optional[Key](),
        key.copy(),
        String(),
    )
    return CurvesRead(
        _read_of(sizes, keys, Resource.Cpu, False),
        _read_of(sizes, keys, Resource.Memory, True),
    )


def first_server(
    mut tables: Tables, class_: String, count: Int
) raises -> JobSizes:
    """A first server over a store with nothing: it teaches `class_` `count`
    runs of 20 s that used a core and 1 GiB, and its pass writes the rows."""
    var first = sizes_in(Curves.On)
    var teaching = start(first, tables)
    assert_true(Bool(teaching), "testing_stored: the store held sizes")
    _ = teach(first, teaching.take(), at(NOW_MS))
    _ = sizes_pass(tables, first, at(NOW_MS))
    teach_both(first, tables, class_, count, 16, 1024, 20)
    _ = sizes_pass(tables, first, at(NOW_MS))
    return first^


struct NextServer(Movable):
    """A server that loaded the sizes the store holds, and what it loaded."""

    var sizes: JobSizes
    """The server's sizes."""
    var loaded: LoadedSizes
    """What `load_sizes` answered."""

    def __init__(out self, var sizes: JobSizes, loaded: LoadedSizes):
        """A server of `sizes` that loaded `loaded`."""
        self.sizes = sizes^
        self.loaded = loaded


def next_server(mut tables: Tables, at_ms: UInt64) raises -> NextServer:
    """A next server over the store, started at `at_ms` of the store's clock:
    it loads the sizes."""
    tables.set_ms(at_ms)
    var next = sizes_in(Curves.On)
    var loaded = load_sizes(tables.jobs, next)
    assert_true(Bool(loaded), "testing_stored: the next server loaded nothing")
    return NextServer(next^, loaded.value())


def held_rows(sizes: JobSizes) -> List[String]:
    """The names of the summary rows `sizes` holds, in name order."""
    var out = List[String]()
    var keys = sizes.summaries.keys()
    for i in range(len(keys)):
        out.append(row_name(SUMMARY, keys[i]))
    return _sorted(out^)


def _sorted(var names: List[String]) -> List[String]:
    """`names` in ascending order (insertion sort)."""
    for i in range(1, len(names)):
        var at_ = i
        while at_ > 0 and names[at_] < names[at_ - 1]:
            var held = names[at_]
            names[at_] = names[at_ - 1]
            names[at_ - 1] = held^
            at_ -= 1
    return names^


def _hex(bytes: List[UInt8]) -> String:
    """`bytes` as lowercase hex."""
    var out = String()
    for i in range(len(bytes)):
        var hi = Int(bytes[i] >> 4)
        var lo = Int(bytes[i] & 15)
        out += chr(hi + 48 if hi < 10 else hi + 87)
        out += chr(lo + 48 if lo < 10 else lo + 87)
    return out^


def summaries_of(imm summaries: Summaries) -> List[List[UInt8]]:
    """Every key `summaries` holds with the stored form of its summary, in key
    order: what a history holds of its summaries, without the counts of how runs
    were treated, which start at zero in a server's process."""
    var out = List[List[UInt8]]()
    var keys = summaries.keys()
    for i in range(len(keys)):
        var row = keys[i].encode()
        var found = summaries.get(keys[i])
        if found:
            row.extend(encode_summary(found.value()))
        out.append(row^)
    return out^


def _summaries_text(imm summaries: Summaries) -> String:
    """`summaries_of` as text."""
    var rows = summaries_of(summaries)
    var out = String("[")
    for i in range(len(rows)):
        out += _hex(rows[i]) + ";"
    return out + "]"


def _booked_text(booked: Booked) -> String:
    """What `booked` books, as text."""
    return (
        String("Booked(")
        + String(booked._tag)
        + " "
        + String(booked.cpu_millis)
        + " "
        + String(booked.memory_bytes)
        + " "
        + String(booked.disk_bytes)
        + " "
        + String(booked.accelerators)
        + " "
        + String(booked.open_files)
        + ")"
    )


def _live_text(sizes: JobSizes) -> String:
    """The allocations live at the last pass of `sizes`, with what each
    booked, as text."""
    var out = String("{")
    for i in range(len(sizes.live)):
        out += (
            sizes.live.key_at(i).as_str()
            + ": "
            + _booked_text(sizes.live.value_at(i))
            + ", "
        )
    return out + "}"


def _class_text(sizes: JobSizes, key: Key) -> String:
    """What `sizes` holds of the class `key`, as the encoded forms of its
    records."""
    if not sizes.profiles:
        return "None"
    var found = sizes.profiles.value().get(key)
    if not found:
        return "None"
    var class_ = found.take()
    return (
        "Some("
        + _hex(class_.stored().encode())
        + " "
        + _hex(class_.stored_memory().encode())
        + " "
        + _hex(class_.stored_spans().encode())
        + " "
        + _hex(stored_curves(class_).encode())
        + ")"
    )


def _profiles_text(sizes: JobSizes) -> String:
    """Every class of the profiles of `sizes`, as text."""
    if not sizes.profiles:
        return "None"
    var keys = sizes.profiles.value().keys()
    var out = String("[")
    for i in range(len(keys)):
        out += _hex(keys[i].encode()) + "=" + _class_text(sizes, keys[i]) + ";"
    return out + "]"


def booked_as(sizes: JobSizes, job: JobRecord) raises -> String:
    """What `sizes` books for `job` at `NOW_MS` and holds of its class, as
    text: its CPU, its memory and what sized them, its CPU curve and memory
    curve, its class's profiles, and the summaries and live allocations of its
    history. A CPU curve reads `Some(JobCurve(..))`."""
    var bounds = sizes.bounds.value().copy()
    var sized = size_of(sizes, job, day_of(at(NOW_MS)), bounds)
    var key = key_of(job)
    var keys = mean_keys_of(job)
    var cache = CurveCache()
    var ahead = ahead_of(sizes, keys, Resource.Cpu, 0, at(NOW_MS), cache)
    var curve = String("None")
    if ahead and ahead.value().curve:
        var found = ahead.value().curve.value().copy()
        var values = found.values()
        curve = (
            "Some(JobCurve("
            + String(found.period_ms())
            + " "
            + String(found.into_first_ms())
            + " "
            + _numbers(values)
            + "))"
        )
    var memory_curve = String("None")
    var held = memory_curve_of(sizes, key, sized.memory, at(NOW_MS))
    if held:
        var slots = List[UInt64]()
        for slot in range(MEMORY_SLOTS):
            slots.append(held.value().booking(slot))
        memory_curve = "Some(MemoryCurve(" + _numbers(slots) + "))"
    return (
        String(sized.cpu)
        + " "
        + String(sized.memory)
        + " "
        + sized.from_.name()
        + " "
        + curve
        + " "
        + memory_curve
        + " "
        + _class_text(sizes, key)
        + " "
        + _summaries_text(sizes.summaries)
        + " "
        + _live_text(sizes)
    )


def _numbers(values: List[UInt64]) -> String:
    """`values` as text."""
    var out = String("[")
    for i in range(len(values)):
        out += String(values[i]) + ","
    return out + "]"


def _keys_text(keys: List[Key]) -> String:
    """`keys` as text."""
    var out = String("[")
    for i in range(len(keys)):
        out += _hex(keys[i].encode()) + ","
    return out + "]"


def _held_text(sizes: JobSizes) -> String:
    """What a teaching begun and not taught holds of `sizes`, as text."""
    if not sizes.held:
        return "None"
    var out = String("Some(runs=")
    ref held = sizes.held.value()
    for i in range(len(held.runs)):
        out += held.runs[i].job.id.as_str() + "," + _booked_text(held.runs[i].booked) + ";"
    out += " named="
    for i in range(len(held.named)):
        out += held.named[i].as_str() + ","
    out += " interim=" + _summaries_text(held.interim)
    out += " pending="
    for i in range(len(held.pending)):
        out += _hex(held.pending[i].key.encode()) + ","
    return out + ")"


def held_history(sizes: JobSizes) -> String:
    """The history of `sizes` in full, as text: every field of its sizes but the
    fit, its last, which counts the runs freed while serving and so differs, by
    design, between a start that taught the ended jobs and one whose passes
    freed them."""
    var bounds = String("None")
    if sizes.bounds:
        bounds = (
            "Some("
            + String(sizes.bounds.value().default_memory)
            + " "
            + String(sizes.bounds.value().host_memory)
            + " "
            + String(sizes.bounds.value().node_cpu_millis)
            + ")"
        )
    var pending = String("[")
    for i in range(len(sizes.pending)):
        pending += _hex(sizes.pending[i].key.encode()) + ","
    pending += "]"
    var stored = (
        "writer="
        + String(Bool(sizes.stored.writer))
        + " summaries="
        + _keys_text(sizes.stored.summaries)
        + " classes="
        + _keys_text(sizes.stored.classes)
        + " changed_summaries="
        + _keys_text(sizes.stored.changed_summaries)
        + " changed_classes="
        + _keys_text(sizes.stored.changed_classes)
        + " changed_curves="
        + String(len(sizes.stored.changed_curves))
        + " unread="
        + String(len(sizes.stored.unread))
    )
    return (
        "summaries="
        + _summaries_text(sizes.summaries)
        + " live="
        + _live_text(sizes)
        + " bounds="
        + bounds
        + " pending="
        + pending
        + " held="
        + _held_text(sizes)
        + " profiles="
        + _profiles_text(sizes)
        + " stored={"
        + stored
        + "}"
    )


def summaries(sizes: JobSizes) -> String:
    """The summaries of the history of `sizes`, as text."""
    return _summaries_text(sizes.summaries)


def teaching_text(teaching: Teaching) -> String:
    """What `teaching` holds, as text: every field, none of which grows with
    the jobs it read."""
    return (
        "Teaching(history="
        + _summaries_text(teaching.history.summaries)
        + " pending="
        + String(len(teaching.history.pending))
        + " ended_jobs="
        + String(teaching.ended_jobs)
        + " ended_taught="
        + String(teaching.ended_taught)
        + " resume="
        + String(Bool(teaching.resume))
        + " read="
        + String(teaching.read)
        + " pages="
        + String(teaching.pages())
        + " bridged="
        + String(teaching.bridged())
        + ")"
    )


# How many cancelled jobs `cancelled` records between two trims of the feed.
comptime _TRIM_EVERY: Int = 256


def _trim_feed(tables: Tables, floor: Revision) raises -> Revision:
    """Trims the store's change feed to its newest `MOST_TABLE_CHANGES + 1`
    rows, on the fake under the wrapper (so the trim is no read the tests count
    and no read a failure hook sees); `floor` is where the last trim cut, and
    the answer is where this one did. The job tables read the feed only to skip
    a read of the tables, and give that up for a reading more than
    `MOST_TABLE_CHANGES` rows back, so a reader that would need a row this cuts
    reads the tables in full either way: the trim changes no answer. It keeps
    the cost of a commit, which copies the feed, from growing with every job
    recorded."""
    var fake = tables.store[].inner()
    var page = fake[].changes(floor, Int(Int32.MAX))
    var keep = MOST_TABLE_CHANGES + 1
    var rows = len(page.rows)
    var cut = floor
    if rows > keep:
        cut = page.rows[rows - keep - 1].revision
        _ = fake[].trim_feed(cut)
    return cut


def cancelled(mut tables: Tables, n: Int) raises:
    """`n` jobs that were placed and cancelled before they ran, freed: ended
    jobs that teach nothing, and that the read pages through. The feed is
    trimmed every `_TRIM_EVERY` jobs (`_trim_feed`)."""
    var floor = Revision.ZERO
    for at_ in range(n):
        if at_ > 0 and at_ % _TRIM_EVERY == 0:
            floor = _trim_feed(tables, floor)
        var digits = String(at_)
        while digits.byte_length() < 4:
            var joined = "0" + digits
            digits = joined^
        var id = JobId.parse("zz-" + digits)
        _ = tables.jobs.insert_queued(
            NewJob(
                id=Optional[JobId](id.copy()),
                spec=spec_of(needs(1, 1), 600),
                priority=0,
                client=Optional[ClientName](),
            )
        )
        _ = tables.jobs.place(id, host("a"), booked(1, 1))
        _ = tables.jobs.end_and_free(
            id,
            JobEnd.cancelled(Optional[Int32](), Output()),
            EndReason.Cancelled,
        )


def history(mut tables: Tables, fillers: Int) raises -> List[FreedRun]:
    """Ended runs, in the order they ended, each with what it booked: successes
    of `build` (2 GiB peaks), successes of `link` and then a memory kill of it
    (`a-oom`, which raises its floor and sorts before them by its id), a failure
    of `test`, and a success of the client `ci` whose class names the fallback
    class `kind`; then `fillers` cancelled jobs. The ids' order is not the order
    the jobs ended in."""
    var ended = List[FreedRun]()
    var build = exited(0, 2 * GIB, 30 * _SECOND_NS)
    var built = runs(tables, "build", 4, "build", booked(2000, 4 * GIB), build)
    for i in range(len(built)):
        ended.append(FreedRun(built[i].copy(), booked(2000, 4 * GIB)))
    var link = exited(0, 5 * GIB, 20 * _SECOND_NS)
    var linked = runs(tables, "link", 2, "link", booked(2000, 6 * GIB), link)
    for i in range(len(linked)):
        ended.append(FreedRun(linked[i].copy(), booked(2000, 6 * GIB)))
    var killed = JobEnd.memory(
        Optional[Int32](Int32(137)), output(6 * GIB, 10 * _SECOND_NS)
    )
    var oom = ran(
        tables,
        "a-oom",
        Optional[String](),
        of_class("link", needs(0, 0)),
        booked(2000, 6 * GIB),
        killed,
    )
    ended.append(FreedRun(oom^, booked(2000, 6 * GIB)))
    var failed = exited(1, GIB, 5 * _SECOND_NS)
    var test = ran(
        tables,
        "failed",
        Optional[String](),
        of_class("test", needs(0, 0)),
        booked(2000, 4 * GIB),
        failed,
    )
    ended.append(FreedRun(test^, booked(2000, 4 * GIB)))
    var spec = of_class("target", needs(0, 0))
    var labels = TextMap()
    _ = labels.insert(String(SIZE_CLASS_LABEL), "target")
    _ = labels.insert(String(SIZE_FALLBACK_LABEL), "kind")
    spec.labels = Labels.from_caller(labels)
    var end = exited(0, 3 * GIB, 40 * _SECOND_NS)
    var ci = ran(
        tables,
        "ci-0",
        Optional[String]("ci"),
        spec,
        booked(2000, 4 * GIB),
        end,
    )
    ended.append(FreedRun(ci^, booked(2000, 4 * GIB)))
    cancelled(tables, fillers)
    return ended^


def taught_first(
    mut sizes: JobSizes, tables: Tables, ended: List[FreedRun]
) raises -> Int:
    """What a server that read every ended job before its first pass did at its
    start, written out apart from the code under test: `ended` taught in the
    order the jobs ended, and the live allocations of `tables` taken as those of
    the last pass. Answers how many taught a sample."""
    var live = tables.jobs.live_allocations()
    var taught = 0
    for i in range(len(ended)):
        if observe(sizes, ended[i].job, ended[i].booked):
            taught += 1
    _ = freed(sizes, live)
    return taught


def live(mut tables: Tables, id: String, class_: String) raises:
    """Records `id` of `class_` and places it on `a` booked as two cores and
    4 GiB: a job whose allocation is live."""
    submit(tables, id, class_)
    _ = tables.jobs.place(JobId.parse(id), host("a"), booked(2000, 4 * GIB))


def read_through[
    S: Store, I: IdSource
](
    mut teaching: Teaching, jobs: JobStore[S, I], mut sizes: JobSizes
) raises -> Int:
    """Reads `teaching` through: every page, and the number of pages."""
    while read_page(teaching, jobs, sizes):
        pass
    return teaching.pages()
