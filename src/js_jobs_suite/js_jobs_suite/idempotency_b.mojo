# =============================================================================
# idempotency_b.mojo: recording jobs, the second part: minted ids neither
# repeat nor give up early.
#
# The port of crates/js-jobs/src/suite/idempotency.rs from
# `minted_ids_do_not_repeat_across_instances` on: three checks, the id source
# `Counted` (with its `Script` and `Draw`), `unnamed` and `HEX_DIGITS`. The
# first seven checks are in idempotency_a.mojo.
#
# Differences from the Rust code:
# - A check is `def <name>[B: Backend](backend: B) raises`; a failed assertion
#   raises an `Error` whose text starts with the check's name.
# - `Counted` is a struct over an `ArcPointer` to its script, its cursor and its
#   count under a `SpinMutex` (Rust: `Arc<Script>` and an `AtomicUsize`); a draw
#   is a `Draw` of the 16 bytes or of a `MintError`, where Rust writes
#   `Result<[u8; 16], MintError>`, and ids are `List[UInt8]` of 16 bytes.
# - `MintError { code: NonZeroU32::MIN }` is `MintError(code=1)`.
# - The set of minted ids is an `OrderedSet[String]`.
# - The racing insert of the minting budget check is the hook
#   `Hook.insert_queued`, which opens the second writer when it runs.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from js_jobs import MINT_TRIES, MintError, RandomIds, ScriptedIds
from js_jobs._ordered import OrderedSet
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.error import JobStoreError
from js_jobs.ids import IdSource
from js_jobs.keys import job as job_key
from js_jobs.record_rows import JobRecord
from js_jobs.store.jobs import NewJob
from js_state_conformance import Backend
from js_types import JobId

from .common_whole import injected
from .fixtures import full_spec, whole_host_spec
from .harness import rig
from .hooks import Hook
from .host_support import expect_refused
from .idempotency_a import insert_ok, insert_refusal
from .say import check, expect_eq

# The digits of a minted id.
comptime HEX_DIGITS: StaticString = "0123456789abcdef"


struct Draw(Copyable, Movable):
    """One answer of an id source: 16 bytes, or a failure."""

    # The bytes drawn, when the source did not fail.
    var bits: List[UInt8]
    # The failure, when it did.
    var failure: Optional[MintError]

    def __init__(out self, var bits: List[UInt8]):
        """A draw of `bits`."""
        self.bits = bits^
        self.failure = Optional[MintError]()

    def __init__(out self, failure: MintError):
        """A draw that fails with `failure`."""
        self.bits = List[UInt8]()
        self.failure = Optional[MintError](failure)


struct _Script(Movable):
    """What a `Counted` answers and how often it was asked, under a lock."""

    var mutex: SpinMutex
    var answers: List[Draw]
    var drawn: Int

    def __init__(out self, var answers: List[Draw]):
        self.mutex = SpinMutex()
        self.answers = answers^
        self.drawn = 0


struct Counted(Copyable, IdSource, Movable):
    """A source that answers its script in order (its last answer again once
    the script ends) and counts its draws; its copies share the count."""

    var _cell: ArcPointer[_Script]

    def __init__(out self, var answers: List[Draw]):
        """A source that answers `answers` in order."""
        self._cell = ArcPointer[_Script](_Script(answers^))

    def draws(self) -> Int:
        """How often the source was asked."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var n = cell.drawn
        cell.mutex.unlock()
        return n

    def mint(self) raises MintError -> List[UInt8]:
        """The next answer of the script."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var n = cell.drawn
        cell.drawn += 1
        var pick = n
        if pick > len(cell.answers) - 1:
            pick = len(cell.answers) - 1
        var failure = cell.answers[pick].failure.copy()
        var bits = cell.answers[pick].bits.copy()
        cell.mutex.unlock()
        if failure is not None:
            raise failure.value()
        return bits^


def _bits(fill: UInt8) -> List[UInt8]:
    """The 16 bytes `[fill; 16]`."""
    return List[UInt8](length=16, fill=fill)


def unnamed() -> NewJob:
    """A job with no id."""
    return NewJob(id=None, spec=full_spec(), priority=0, client=None)


def _lowercase_hex(text: String) -> Bool:
    var digits_text = String(HEX_DIGITS)
    var digits = digits_text.as_bytes()
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var found = False
        for j in range(len(digits)):
            if bytes[i] == digits[j]:
                found = True
        if not found:
            return False
    return True


def minted_ids_do_not_repeat_across_instances[B: Backend](backend: B) raises:
    """Two job stores minting ids over one store, 2000 jobs each: 4000 distinct
    ids of 32 lowercase hex digits, and 4000 rows. Catches a minted id that
    repeats across instances, one that is not 32 lowercase hex digits, and an
    insert that overwrites a minted id's row."""
    var name = String("minted_ids_do_not_repeat_across_instances")
    var r = rig(backend)
    var second = r.minting(RandomIds())
    var ids = OrderedSet[String]()
    for _ in range(2000):
        var inserted = insert_ok(
            r.jobs, unnamed(), name, "a job without an id"
        )
        var text = inserted.record.id.as_str()
        check(
            text.byte_length() == 32,
            name,
            String(text) + " is not 32 digits long",
        )
        check(_lowercase_hex(text), name, text + " is not lowercase hex")
        _ = ids.insert(text^)
    for _ in range(2000):
        var inserted = insert_ok(
            second, unnamed(), name, "a job without an id"
        )
        var text = inserted.record.id.as_str()
        check(
            text.byte_length() == 32,
            name,
            String(text) + " is not 32 digits long",
        )
        check(_lowercase_hex(text), name, text + " is not lowercase hex")
        _ = ids.insert(text^)
    expect_eq(len(ids), 4000, name, "a minted id repeated")
    expect_eq(r.job_rows(), 4000, name, "not one row per job")


def a_minted_id_collision_is_retried[B: Backend](backend: B) raises:
    """A minted id that is taken is minted again; a source that only gives
    taken ids is given up on after `MINT_TRIES`, having written nothing. Catches
    a collision answered as a conflict or as a failure, a source that is never
    given up on, and a give-up that writes."""
    var name = String("a_minted_id_collision_is_retried")
    var r = rig(backend)
    var taken = _bits(0xAA)
    var free = _bits(0xBB)
    _ = r.queue(JobId.minted(taken).as_str())

    var rest = List[List[UInt8]]()
    rest.append(free.copy())
    var jobs = r.minting(ScriptedIds(taken.copy(), rest^))
    var inserted = insert_ok(
        jobs, unnamed(), name, "a taken id is minted again"
    )
    check(
        inserted.record.id == JobId.minted(free),
        name,
        "the job did not get the second id",
    )

    var stuck = r.minting(ScriptedIds(taken.copy(), List[List[UInt8]]()))
    var rows = r.job_rows()
    expect_refused(
        insert_refusal(stuck, unnamed()),
        JobStoreError.id_space_exhausted(MINT_TRIES),
        name,
        "a source of taken ids was not given up on",
    )
    expect_eq(r.job_rows(), rows, name, "giving up wrote a row")


def minting_stops_at_its_budget[B: Backend](backend: B) raises:
    """The minting budget, draw by draw: a free id on the last allowed draw is
    taken, eight taken draws give up before a ninth, a source or store failure
    after a collision is that failure, an id another writer takes between the
    draw and the commit is drawn past, and a taken id whose row this build
    cannot read stays taken. Nothing is written on a failure. Catches a budget
    off by one either way, a failure after a collision that is hidden or
    retried, a raced id that is overwritten, and an unreadable row taken for a
    free id."""
    var name = String("minting_stops_at_its_budget")
    var r = rig(backend)
    var taken = List[List[UInt8]]()
    for n in range(1, 9):
        taken.append(_bits(UInt8(n)))
        _ = r.queue(JobId.minted(taken[n - 1]).as_str())

    var last = _bits(0xF0)
    var answers = List[Draw]()
    for i in range(7):
        answers.append(Draw(taken[i].copy()))
    answers.append(Draw(last.copy()))
    var source = Counted(answers^)
    var inserted = insert_ok(
        r.minting(source.copy()),
        unnamed(),
        name,
        "a free id on the last draw",
    )
    check(
        inserted.record.id == JobId.minted(last)
        and source.draws() == MINT_TRIES,
        name,
        "the last allowed draw was not taken",
    )

    answers = List[Draw]()
    for i in range(8):
        answers.append(Draw(taken[i].copy()))
    answers.append(Draw(_bits(0xF1)))
    source = Counted(answers^)
    var jobs = r.minting(source.copy())
    var before = r.snapshot()
    expect_refused(
        insert_refusal(jobs, unnamed()),
        JobStoreError.id_space_exhausted(MINT_TRIES),
        name,
        "eight taken draws were not given up on",
    )
    expect_eq(source.draws(), MINT_TRIES, name, "a draw past the budget")
    check(r.snapshot() == before, name, "giving up wrote")

    var failure = MintError(code=1)
    answers = List[Draw]()
    answers.append(Draw(taken[0].copy()))
    answers.append(Draw(failure))
    source = Counted(answers^)
    jobs = r.minting(source.copy())
    before = r.snapshot()
    expect_refused(
        insert_refusal(jobs, unnamed()),
        JobStoreError.mint(failure),
        name,
        "a source failure after a collision",
    )
    check(
        source.draws() == 2 and r.snapshot() == before,
        name,
        "a source failure after a collision wrote",
    )

    answers = List[Draw]()
    answers.append(Draw(taken[0].copy()))
    answers.append(Draw(_bits(0xF2)))
    source = Counted(answers^)
    jobs = r.minting(source.copy())
    before = r.snapshot()
    r.store[].fail_after(1)
    expect_refused(
        insert_refusal(jobs, unnamed()),
        injected(),
        name,
        "a store failure after a collision",
    )
    check(
        source.draws() == 2 and r.snapshot() == before,
        name,
        "a store failure after a collision wrote",
    )

    var raced = _bits(0xF3)
    var after = _bits(0xF4)
    answers = List[Draw]()
    answers.append(Draw(raced.copy()))
    answers.append(Draw(after.copy()))
    source = Counted(answers^)
    jobs = r.minting(source.copy())
    r.store[].before_next(
        Hook.insert_queued(
            NewJob(
                id=Optional[JobId](JobId.minted(raced)),
                spec=whole_host_spec(),
                priority=0,
                client=None,
            )
        )
    )
    inserted = insert_ok(
        jobs, unnamed(), name, "an id taken in the race is drawn past"
    )
    check(
        inserted.record.id == JobId.minted(after) and source.draws() == 2,
        name,
        "the id the other writer took was not drawn past",
    )
    var theirs: Optional[JobRecord]
    try:
        theirs = r.jobs.get_job(JobId.minted(raced))
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        theirs is not None and theirs.value().spec == whole_host_spec(),
        name,
        "the other writer's job was written over",
    )

    var unreadable = _bits(0xF5)
    var key = job_key(JobId.minted(unreadable))
    var later = List[UInt8]()
    later.append(LATER_FORMAT)
    r.put_raw(key, later.copy())
    answers = List[Draw]()
    answers.append(Draw(unreadable.copy()))
    answers.append(Draw(_bits(0xF6)))
    source = Counted(answers^)
    inserted = insert_ok(
        r.minting(source.copy()),
        unnamed(),
        name,
        "an unreadable taken id is drawn past",
    )
    check(
        inserted.record.id == JobId.minted(_bits(0xF6)),
        name,
        "the unreadable row's id was used",
    )
    var row = r.raw(key)
    check(
        row is not None and row.value().value == later,
        name,
        "the unreadable row was written over",
    )
