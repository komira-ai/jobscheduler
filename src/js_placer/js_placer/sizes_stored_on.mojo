# =============================================================================
# sizes_stored_on.mojo: the learned sizes a server keeps in its store, as
# functions over `JobSizes` (`docs/design/sizing.md`, "Where the history lives"):
# the write of what changed since the last one after each pass (`take_write`,
# `written`, `unwritten`, `write_sizes`) and the load before the server listens
# (`load_sizes`, `read_rows`, `hold_rows`), with the rows of a head a write found
# moved (`heard`) and the keys a teaching counts changed (`all_changed`).
#
# - Written after each pass that changed them: the rows of the keys and classes a
#   run taught since the last write, deletions for those an eviction dropped, and
#   the head with the live allocations, in one transaction at the head's version.
#   What is written is what the passes size from: while a start's teaching of the
#   ended jobs is under way, its interim history. Nothing is written before the
#   bounds of the hosts are known.
# - Loaded before the server listens: a start takes the head over at the version
#   it read (the server before it, whose next write then finds another version,
#   writes no more), then reads every row and holds what they hold as its
#   history, with the live allocations of the head as those of its last pass. No
#   ended job is read.
# - A store with no head, or one whose head this build cannot read, loads
#   nothing: the start teaches the sizes from the ended jobs as before, and
#   writes what it sizes from, so the next start loads it.
#
# The port of crates/js-sched-placer/src/sizes_stored.rs: the `impl JobSizes`
# block (`take_write`, `written`, `unwritten`, `all_changed`, `heard`, `hold`),
# the free function `changed_rows` and the `impl SchedPlacer` block (`load_sizes`,
# `read_rows`, `write_sizes`). The types and the row names are in `sizes_stored`.
#
# Differences from Rust:
# - Each is a free function whose first argument is the `JobSizes` (`sizes`),
#   or the job store `jobs` for the three that read or write it; the placer's
#   engine lock is not there. `hold` is `hold_rows`.
# - `load_sizes` and `write_sizes` take the job store and the `JobSizes`; none
#   reads a clock but the store's (`jobs.now()`), as Rust's did not read the
#   placer's.
# - `changed_rows` takes a closure for the bytes of a key and one for whether a
#   key is held in Rust; here the two kinds of rows are two functions
#   (`_changed_summaries` over a `Summaries`, `_changed_classes` over the
#   profiles, with a number choosing which of a class's four records it writes),
#   and the rows they add go to a list.
# - `bounds_rows` is `_bounds_rows`, over a `Summaries` and a list of keys.
# - The history a write reads is `held.interim` while a teaching is begun and not
#   taught, else `summaries` (Rust's `JobSizes::sizing`): `take_write` and
#   `all_changed` branch on `sizes.held` where they read it.
# - A write that fails or conflicts says so through `sizes.log` (Rust's tracing
#   subscriber), at the target `js_placer::sizes`.
# - `write_sizes` takes a store that fails as a `JobStoreError` it catches and
#   logs; it raises nothing.
# =============================================================================

from js_jobs import Booked, IdSource, JobStore, JobStoreError, StoredHead
from js_jobs._ordered import OrderedMap as JobsMap
from js_jobs._ordered import map_eq
from js_jobs.store.sizes import SizesChange, SizesHead, SizesOutcome, SizesWrite
from js_sched.ordered import set_insert, set_remove
from js_sizing import Key, Summaries, encode_bounds, encode_summary
from js_state import ResumeToken, Store, StoreTime, Version
from js_types import JobId

from .log import LogField, LogLevel
from .sizes import JobSizes
from .sizes_profile import Profiles
from .sizes_profile_curves import stored_curves
from .sizes_stored import (
    BOUNDS,
    CLASS,
    MEMORY_CHECKS,
    RUN_CURVES,
    SUMMARY,
    TAIL_SPANS,
    TAKE_TRIES,
    LoadedSizes,
    Rows,
    Stored,
    Taken,
    Writer,
    row_name,
)

# The target of the lines of this module.
comptime _TARGET: String = "js_placer::sizes"

# Which record of a class a row of `_changed_classes` holds.
comptime _PROFILES: Int = 0
comptime _MEMORY: Int = 1
comptime _SPANS: Int = 2
comptime _CURVES: Int = 3


def _class_bytes(
    profiles: Optional[Profiles], key: Key, which: Int
) -> Optional[List[UInt8]]:
    """The bytes of the record `which` of the class `key` of `profiles`; `None`
    when the class is not held."""
    if not profiles:
        return None
    var found = profiles.value().get(key)
    if not found:
        return None
    var class_ = found.take()
    if which == _PROFILES:
        return Optional[List[UInt8]](class_.stored().encode())
    if which == _MEMORY:
        return Optional[List[UInt8]](class_.stored_memory().encode())
    if which == _SPANS:
        return Optional[List[UInt8]](class_.stored_spans().encode())
    return Optional[List[UInt8]](stored_curves(class_).encode())


def _put_row(
    kind: String,
    key: Key,
    var bytes: Optional[List[UInt8]],
    mut stored: List[Key],
    mut rows: List[SizesChange],
):
    """Adds to `rows` the row of `key` of `kind`, holding `bytes` (deleted when
    `None`), and counts it in `stored`."""
    if bytes:
        _ = set_insert(stored, key.copy())
    else:
        _ = set_remove(stored, key)
    rows.append(SizesChange(row_name(kind, key), bytes^))


def _delete_gone(
    kind: String,
    gone: List[Key],
    mut stored: List[Key],
    mut wrote: List[Key],
    mut rows: List[SizesChange],
):
    """Adds to `rows` a deletion for each key of `gone`, an eviction's, and
    counts it gone from `stored` and written in `wrote`."""
    for i in range(len(gone)):
        _ = set_remove(stored, gone[i])
        rows.append(SizesChange(row_name(kind, gone[i]), Optional[List[UInt8]]()))
        _ = set_insert(wrote, gone[i].copy())


def _changed_summaries(
    changed: List[Key],
    mut stored: List[Key],
    sizing: Summaries,
    mut rows: List[SizesChange],
) -> List[Key]:
    """`changed_rows` of the summaries: adds to `rows` the row of each key of
    `changed` (`None` for a key `sizing` no longer holds, whose row is deleted)
    and a deletion for each key of `stored` an eviction dropped (when `stored`,
    once changed, holds more than the keys of `sizing`), and counts them in
    `stored`; answers the keys it wrote, to count changed again if the write does
    not commit."""
    var wrote = changed.copy()
    for i in range(len(wrote)):
        var bytes = Optional[List[UInt8]]()
        var summary = sizing.get(wrote[i])
        if summary:
            bytes = Optional[List[UInt8]](encode_summary(summary.value()))
        _put_row(SUMMARY, wrote[i], bytes^, stored, rows)
    if len(stored) > len(sizing):
        var gone = List[Key]()
        for i in range(len(stored)):
            if not sizing.get(stored[i]):
                gone.append(stored[i].copy())
        _delete_gone(SUMMARY, gone, stored, wrote, rows)
    return wrote^


def _bounds_rows(
    changed: List[Key],
    mut stored: List[Key],
    sizing: Summaries,
    mut rows: List[SizesChange],
) -> List[Key]:
    """Adds to `rows` the lower bounds row of each key of `changed` whose summary
    in `sizing` has a bound, and a deletion for each key of `stored` (the keys
    whose bounds have a row) whose summary is gone or has none, and counts them
    in `stored`; answers the keys whose row it deletes, to count stored again if
    the write does not commit. A key with neither a bound nor a row writes
    nothing: most keys have no bound, and a summary's write deletes no row it
    never had."""
    for i in range(len(changed)):
        var summary = sizing.get(changed[i])
        if not summary:
            continue
        var bytes = encode_bounds(summary.value())
        if bytes:
            _ = set_insert(stored, changed[i].copy())
            rows.append(SizesChange(row_name(BOUNDS, changed[i]), bytes^))
    var gone = List[Key]()
    for i in range(len(stored)):
        var summary = sizing.get(stored[i])
        if not summary or not summary.value().memory_lower_bound():
            gone.append(stored[i].copy())
    for i in range(len(gone)):
        _ = set_remove(stored, gone[i])
        rows.append(SizesChange(row_name(BOUNDS, gone[i]), Optional[List[UInt8]]()))
    return gone^


def _changed_classes(
    kind: String,
    which: Int,
    changed: List[Key],
    mut stored: List[Key],
    held: Int,
    profiles: Optional[Profiles],
    mut rows: List[SizesChange],
) -> List[Key]:
    """`changed_rows` of the records of the classes of `profiles`: the same as
    `_changed_summaries`, over the record `which` of each class, with `held` the
    number of classes held."""
    var wrote = changed.copy()
    for i in range(len(wrote)):
        _put_row(kind, wrote[i], _class_bytes(profiles, wrote[i], which), stored, rows)
    if len(stored) > held:
        var gone = List[Key]()
        for i in range(len(stored)):
            if not _class_bytes(profiles, stored[i], _PROFILES):
                gone.append(stored[i].copy())
        _delete_gone(kind, gone, stored, wrote, rows)
    return wrote^


def take_write(mut sizes: JobSizes) -> Optional[Taken]:
    """The write of what changed since the last one, when this server writes its
    sizes and the bounds of the hosts are known: the rows of the keys and
    classes that changed (deleted when they are no longer held), deletions for
    those an eviction dropped and for the rows a load could not read, and the
    head with the live allocations; `None` when nothing changed. What it writes
    is counted stored at once; a write that does not commit counts it changed
    again (`unwritten`). The bounds are known once a walk knew a host, and from
    then on no run waits for them (`set_bounds`)."""
    if not sizes.stored.writer:
        return None
    var writer = sizes.stored.writer.value().copy()
    # With bounds known no run waits for them: `set_bounds` taught every one.
    if not sizes.bounds:
        return None
    var stored = Stored()
    swap(stored, sizes.stored)
    var summaries = List[Key]()
    swap(summaries, stored.changed_summaries)
    var classes = List[Key]()
    swap(classes, stored.changed_classes)
    # The rows a load could not read are deleted first, so a row of the same
    # name this write puts is kept.
    var unread = List[String]()
    swap(unread, stored.unread)
    var rows = List[SizesChange]()
    for i in range(len(unread)):
        rows.append(SizesChange(unread[i].copy(), Optional[List[UInt8]]()))
    var wrote_summaries: List[Key]
    var gone_bounds: List[Key]
    if sizes.held:
        gone_bounds = _bounds_rows(
            summaries, stored.bounds, sizes.held.value().interim, rows
        )
        wrote_summaries = _changed_summaries(
            summaries, stored.summaries, sizes.held.value().interim, rows
        )
    else:
        gone_bounds = _bounds_rows(summaries, stored.bounds, sizes.summaries, rows)
        wrote_summaries = _changed_summaries(
            summaries, stored.summaries, sizes.summaries, rows
        )
    var held_classes = 0
    if sizes.profiles:
        held_classes = sizes.profiles.value().len()
    var memory = _changed_classes(
        MEMORY_CHECKS, _MEMORY, classes, stored.memory, held_classes, sizes.profiles, rows
    )
    var spans = _changed_classes(
        TAIL_SPANS, _SPANS, classes, stored.spans, held_classes, sizes.profiles, rows
    )
    var converted = List[Key]()
    swap(converted, stored.changed_curves)
    for i in range(len(classes)):
        _ = set_insert(converted, classes[i].copy())
    var curves = _changed_classes(
        RUN_CURVES, _CURVES, converted, stored.curves, held_classes, sizes.profiles, rows
    )
    var wrote_classes = _changed_classes(
        CLASS, _PROFILES, classes, stored.classes, held_classes, sizes.profiles, rows
    )
    for i in range(len(memory)):
        _ = set_insert(wrote_classes, memory[i].copy())
    for i in range(len(spans)):
        _ = set_insert(wrote_classes, spans[i].copy())
    for i in range(len(curves)):
        _ = set_insert(wrote_classes, curves[i].copy())
    var unchanged = False
    if stored.live:
        unchanged = map_eq(stored.live.value(), sizes.live)
    swap(stored, sizes.stored)
    if len(rows) == 0 and unchanged:
        return None
    var head = SizesHead(writer.started, sizes.live.copy())
    return Optional[Taken](
        Taken(
            writer.started,
            SizesWrite(rows^, head^, writer.after.copy()),
            wrote_summaries^,
            gone_bounds^,
            wrote_classes^,
            unread^,
        )
    )


def written(mut sizes: JobSizes, taken: Taken, version: Version):
    """Counts `taken` written, its head at `version`."""
    sizes.stored.writer = Optional[Writer](
        Writer(taken.started, Optional[Version](version))
    )
    sizes.stored.live = Optional[JobsMap[JobId, Booked]](
        taken.write.head.live.copy()
    )


def unwritten(mut sizes: JobSizes, taken: Taken):
    """Counts what `taken` would have written changed again, so the next write
    writes it."""
    for i in range(len(taken.summaries)):
        _ = set_insert(sizes.stored.changed_summaries, taken.summaries[i].copy())
    for i in range(len(taken.classes)):
        _ = set_insert(sizes.stored.changed_classes, taken.classes[i].copy())
    for i in range(len(taken.bounds)):
        _ = set_insert(sizes.stored.bounds, taken.bounds[i].copy())
    for i in range(len(taken.unread)):
        _ = set_insert(sizes.stored.unread, taken.unread[i].copy())


def all_changed(mut sizes: JobSizes):
    """Counts every key and class the passes size from changed: what a teaching
    does when the history it taught takes the place of the one the passes sized
    from, and what a write does after another server's write, to write over its
    rows."""
    var keys: List[Key]
    if sizes.held:
        keys = sizes.held.value().interim.keys()
    else:
        keys = sizes.summaries.keys()
    for i in range(len(keys)):
        sizes.stored.summary_changed(keys[i])
    if sizes.profiles:
        var classes = sizes.profiles.value().keys()
        for i in range(len(classes)):
            sizes.stored.class_changed(classes[i])


def heard(
    mut sizes: JobSizes,
    started: StoreTime,
    stored: Optional[StoredHead],
    var rows: Rows,
):
    """Takes the head the store holds after a write of this server, which
    started at `started`, did not commit, and the rows it holds (`rows`): a head
    written by a server that started after this one means this one writes no
    more; any other is the head the next write commits against, and the next
    write writes every row over the ones the store holds and deletes those this
    history does not hold."""
    var later = False
    if stored and stored.value().head:
        later = stored.value().head.value().writer > started
    if later:
        _stop_writing(sizes)
        return
    _take_head(sizes, started, stored, rows^)


def _stop_writing(mut sizes: JobSizes):
    """Forgets everything stored, so this server writes no more."""
    var fresh = Stored()
    swap(sizes.stored, fresh)
    sizes.log.say(
        LogLevel.Info,
        _TARGET,
        "another server took the stored job sizes over: this server writes them no more",
        List[LogField](),
    )


def _take_head(
    mut sizes: JobSizes,
    started: StoreTime,
    stored: Optional[StoredHead],
    var rows: Rows,
):
    """Takes `stored` as the head the next write commits against."""
    var after = Optional[Version]()
    if stored:
        after = Optional[Version](stored.value().version)
    sizes.stored.writer = Optional[Writer](Writer(started, after))
    for i in range(len(rows.summary_keys)):
        _ = set_insert(sizes.stored.summaries, rows.summary_keys[i].copy())
    for i in range(len(rows.bounds_keys)):
        _ = set_insert(sizes.stored.bounds, rows.bounds_keys[i].copy())
    for i in range(len(rows.class_keys)):
        _ = set_insert(sizes.stored.classes, rows.class_keys[i].copy())
    for i in range(len(rows.memory_keys)):
        _ = set_insert(sizes.stored.memory, rows.memory_keys[i].copy())
    for i in range(len(rows.spans_keys)):
        _ = set_insert(sizes.stored.spans, rows.spans_keys[i].copy())
    for i in range(len(rows.curve_keys)):
        _ = set_insert(sizes.stored.curves, rows.curve_keys[i].copy())
    for i in range(len(rows.unread)):
        _ = set_insert(sizes.stored.unread, rows.unread[i].copy())
    sizes.stored.live = Optional[JobsMap[JobId, Booked]]()
    all_changed(sizes)


def hold_rows(
    mut sizes: JobSizes,
    var rows: Rows,
    var live: JobsMap[JobId, Booked],
    writer: Optional[Writer],
):
    """Holds what `rows` and `live` (the head's) hold as this history, which
    writes from now on as `writer` says."""
    swap(sizes.summaries, rows.summaries)
    var keeps_profiles = Bool(sizes.profiles)
    if keeps_profiles:
        # The loaded profiles are held to the budget of those they replace,
        # say to their log and count what goes on their counters.
        var profiles = Profiles()
        swap(profiles, rows.profiles)
        if sizes.profiles:
            profiles.carry_from(sizes.profiles.value())
        sizes.profiles = Optional[Profiles](profiles^)
    sizes.live = live.copy()
    var stored = Stored()
    stored.writer = writer.copy()
    stored.summaries = rows.summary_keys.copy()
    stored.bounds = rows.bounds_keys.copy()
    stored.classes = rows.class_keys.copy()
    stored.memory = rows.memory_keys.copy()
    stored.spans = rows.spans_keys.copy()
    stored.curves = rows.curve_keys.copy()
    # The series a load made from the profiles are stored by the first write; a
    # server that keeps no profiles has none to store (a row it deletes was
    # read).
    if keeps_profiles:
        stored.changed_curves = rows.converted.copy()
    stored.unread = rows.unread.copy()
    stored.live = Optional[JobsMap[JobId, Booked]](live^)
    sizes.stored = stored^


def read_rows[
    S: Store, I: IdSource
](jobs: JobStore[S, I]) raises JobStoreError -> Rows:
    """Every row of the learned sizes `jobs` holds, read a page at a time."""
    var rows = Rows()
    var resume = Optional[ResumeToken]()
    var more = True
    while more:
        var page = jobs.sizes_rows(resume)
        for i in range(len(page.rows)):
            rows.take(page.rows[i].name, page.rows[i].bytes)
        resume = page.resume.copy()
        more = Bool(resume)
    rows.settle()
    return rows^


def load_sizes[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], mut sizes: JobSizes
) raises JobStoreError -> Optional[LoadedSizes]:
    """Loads the learned sizes `jobs` holds as `sizes`' history, before the
    server listens: takes the head over at the version read (again, at most
    `TAKE_TRIES` times, when another server wrote it in between), then reads
    every row. Answers what it loaded; `None` when the store holds no head, or
    one this build cannot read, and the server teaches its sizes from the ended
    jobs instead (`sizes` writes what it sizes from, taking such a head over). A
    head a server that started later wrote is loaded and not taken over, and
    `sizes` writes nothing. Raises the `JobStoreError` of a read or of the
    take-over: nothing is loaded, and `sizes` writes nothing."""
    var started = jobs.now()
    var head = jobs.sizes_head()
    var writer = Optional[Writer]()
    for _ in range(TAKE_TRIES):
        if not head:
            writer = Optional[Writer](Writer(started, Optional[Version]()))
            break
        var later = False
        if head.value().head:
            later = head.value().head.value().writer > started
        if later:
            break
        var live = JobsMap[JobId, Booked]()
        if head.value().head:
            live = head.value().head.value().live.copy()
        var take = SizesWrite(
            List[SizesChange](),
            SizesHead(started, live^),
            Optional[Version](head.value().version),
        )
        var outcome = jobs.write_sizes(take)
        if outcome.is_ok():
            writer = Optional[Writer](
                Writer(started, Optional[Version](outcome.version))
            )
            break
        head = jobs.sizes_head()
    var rows = read_rows(jobs)
    var read = Optional[SizesHead]()
    if head and head.value().head:
        read = head.value().head.copy()
    if not read:
        # No head this build reads: the rows are another build's, deleted by the
        # first write.
        sizes.stored.writer = writer.copy()
        sizes.stored.unread = rows.unread.copy()
        for i in range(len(rows.summary_keys)):
            _ = set_insert(sizes.stored.unread, row_name(SUMMARY, rows.summary_keys[i]))
        for i in range(len(rows.bounds_keys)):
            _ = set_insert(sizes.stored.unread, row_name(BOUNDS, rows.bounds_keys[i]))
        for i in range(len(rows.class_keys)):
            _ = set_insert(sizes.stored.unread, row_name(CLASS, rows.class_keys[i]))
        for i in range(len(rows.memory_keys)):
            _ = set_insert(
                sizes.stored.unread, row_name(MEMORY_CHECKS, rows.memory_keys[i])
            )
        for i in range(len(rows.spans_keys)):
            _ = set_insert(sizes.stored.unread, row_name(TAIL_SPANS, rows.spans_keys[i]))
        for i in range(len(rows.curve_keys)):
            _ = set_insert(sizes.stored.unread, row_name(RUN_CURVES, rows.curve_keys[i]))
        return None
    var loaded = LoadedSizes(
        len(rows.summary_keys),
        len(rows.class_keys),
        len(rows.unread),
        len(read.value().live),
        Bool(writer),
    )
    hold_rows(sizes, rows^, read.value().live.copy(), writer)
    return Optional[LoadedSizes](loaded)


def write_sizes[
    S: Store, I: IdSource
](jobs: JobStore[S, I], mut sizes: JobSizes):
    """Writes what changed in the sizes since the last write to `jobs`, after a
    pass. A write that does not commit writes nothing, and the next one writes
    it; one that finds the head written by a server that started later ends this
    server's writes. Neither, nor a store that fails, changes the pass: the
    write is logged and let go."""
    var taken = take_write(sizes)
    if not taken:
        return
    var attempt = taken.take()
    var outcome = Optional[SizesOutcome]()
    var failure = Optional[JobStoreError]()
    try:
        outcome = Optional[SizesOutcome](jobs.write_sizes(attempt.write))
    except e:
        failure = Optional[JobStoreError](e^)
    if outcome:
        if outcome.value().is_ok():
            written(sizes, attempt, outcome.value().version)
            return
        var head = Optional[StoredHead]()
        var rows = Rows()
        var unread_again = Optional[JobStoreError]()
        try:
            head = jobs.sizes_head()
            rows = read_rows(jobs)
        except e:
            unread_again = Optional[JobStoreError](e^)
        unwritten(sizes, attempt)
        if unread_again:
            var fields = List[LogField]()
            fields.append(LogField("error", String(unread_again.value())))
            sizes.log.say(
                LogLevel.Warn,
                _TARGET,
                "the stored job sizes were not read again",
                fields,
            )
        else:
            heard(sizes, attempt.started, head, rows^)
        return
    var fields = List[LogField]()
    fields.append(LogField("error", String(failure.value())))
    sizes.log.say(
        LogLevel.Warn,
        _TARGET,
        "the job sizes were not written to the store; the next pass writes them",
        fields,
    )
    unwritten(sizes, attempt)
