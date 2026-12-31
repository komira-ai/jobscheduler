# =============================================================================
# keys.mojo: the keys of the job store's rows. A job id is the key text as it
# is: its alphabet holds no `/` and nothing that needs escaping.
#
# The port of crates/js-jobs/src/keys.rs.
#
# Differences from the Rust code:
#   - `pub(crate)` items (the `idx/` spaces, `sizes/`, `attempt`, `dispatch`,
#     `stamp`, `unread`, `indexed_row`, `index_layout`) are public, for the
#     store and the suite.
#   - A key function takes the id by reference as Rust does and returns the key
#     as a `String`; `at` of `StoreTime` is nanoseconds, so `stamp` is the
#     nanoseconds as twenty digits (a `UInt64` has at most twenty, so no time
#     saturates).
#   - `BACKFILLED` is the function `backfilled()` (a `comptime` list of text is
#     not relied on).
#   - `indexed_row` and `unread` take the entry as text and read its bytes: the
#     twenty stamp digits are ASCII, so a multi-byte character straddling the
#     twentieth byte makes no stamp, as Rust's `split_at_checked` makes none.
# =============================================================================

from js_state import StoreTime
from js_types import HostId, JobId

from .ids import AllocationId
from .states import DispatchKind

# `job/<id>`: a job's record.
comptime JOB: StaticString = "job/"

# `alloc/<id>`: the allocation of the job with that id. It has the job's id, so
# a job's allocation is one read, not a scan.
comptime ALLOCATION: StaticString = "alloc/"

# `mark/<id>`: the mark of the queued whole-host job with that id, found from
# its job without a scan. No `idx/` space names it.
comptime MARK: StaticString = "mark/"

# `taint/<host>`: the taint a host-isolation job's placement put on the host,
# written in the transaction that places the job and deleted only by
# `drop_taints`, at the version read. Every placement's transaction checks it
# absent. No `idx/` space names it.
comptime TAINT: StaticString = "taint/"

# `cordon/<host>`: the cordon of a host, a row with a time to live that lapses
# when the cordon does. Every placement's transaction checks it absent. No
# `idx/` space names it.
comptime CORDON: StaticString = "cordon/"

# `hostmark/<host>`: the scale-down mark of a host (`ScaleMark`), written at the
# version read by `mark_host` and deleted at it by `unmark_host`. Every
# placement's transaction checks it absent. No `idx/` space names it.
comptime HOSTMARK: StaticString = "hostmark/"

# `pool/<pool>`: the admission row of a pool. Its value is empty and means
# nothing: the hello of a host new to the pool writes it at the version read,
# beside the host's `node/` row, so two such hellos of one pool are serialized
# and each counts the other's row.
comptime POOL: StaticString = "pool/"

# `hosts/binding/<host>`: the server's binding of a host, a JSON object it
# writes and reads itself. The job store reads one only to find whether it
# holds a taint (its `taint_reason`), in the transaction that places a job on
# the host.
comptime BINDING: StaticString = "hosts/binding/"

# `hostbook/<host>`: the reservation row of a host. Every placement made through
# `place_claimed` writes it in the transaction that places the job, at the
# version that transaction read, so a reader that works from a picture of the
# host sees it move. Its value is the allocation id of the last placement and
# means nothing else. It is deleted with the host's `node/` row when the host is
# forgotten.
comptime HOSTBOOK: StaticString = "hostbook/"

# `periodic/<duty>`: when a periodic duty of the servers next runs, as the
# microseconds since the Unix epoch of its next run, eight bytes, big-endian.
# Each server that is due advances the row with a compare-and-set.
comptime PERIODIC: StaticString = "periodic/"

# `dispatch/<host>/<queued at>-<allocation>-<start|stop>`: the messages for a
# host's agent, in the order it takes them.
comptime DISPATCH: StaticString = "dispatch/"

# `callback/<id>`: the delivery of the completion callback of the job with that
# id.
comptime CALLBACK: StaticString = "callback/"

# `node/<host>`: the record of a host's agent.
comptime NODE: StaticString = "node/"

# `attempt/<id>/<number>`: one ended attempt of the job with that id.
comptime ATTEMPT: StaticString = "attempt/"

# `sizes/`: the learned sizes; a job table, and no `idx/` space names them.
comptime SIZES: StaticString = "sizes/"

# `sizes/head`: the head of the learned sizes: the server that writes them and
# the job allocations live at its last pass.
comptime SIZES_HEAD: StaticString = "sizes/head"

# `sizes/row/<name>`: one row of the learned sizes, named and encoded by the
# placer.
comptime SIZES_ROW: StaticString = "sizes/row/"

# `meta/cordons/restored`: empty, written once by the first server that carried
# the cordons an earlier release kept only in its host bindings into the cordon
# table; with it, no later start writes a cordon back.
comptime CORDONS_RESTORED: StaticString = "meta/cordons/restored"

# `meta/jobs/schema`: the schema version of the job, allocation and mark rows,
# four bytes, big-endian, written once by the first store to open.
comptime SCHEMA: StaticString = "meta/jobs/schema"

# `meta/jobs/indexes`: the index layout (the version of the layout and the
# prefix of each index space, one to a line) of the build whose pass over the
# tables last ended, as text. A tick runs the pass only on a store whose row
# does not hold its own build's layout.
comptime INDEXED: StaticString = "meta/jobs/indexes"

# The version of `index_layout`: raised by a build that changes which entries a
# job or allocation row calls for without adding a space.
comptime INDEX_LAYOUT_VERSION: UInt32 = 1

# `idx/`: the secondary key spaces. Each entry is a key with an empty value,
# written in the transaction that writes the row it points at. A key under
# `idx/` that none of the spaces below names (a later build's) is left as it is.
comptime INDEX: StaticString = "idx/"

# `idx/job/active/<id>`: a job that has not ended (queued, placed, starting or
# running).
comptime ACTIVE: StaticString = "idx/job/active/"

# `idx/job/queued/<id>`: a queued job, also under `ACTIVE`: what the placement
# engine reads on each pass.
comptime QUEUED: StaticString = "idx/job/queued/"

# `idx/job/due/<end>/<id>`: an ended job, `<end>` the nanoseconds of its
# retention end on the store's clock as twenty digits, so the keys sort by
# retention end and then by job id.
comptime DUE: StaticString = "idx/job/due/"

# `idx/job/unread/<id>`: a job row this build cannot read (a later build's, or
# one that does not parse), found by the backfill.
comptime UNREAD_JOB: StaticString = "idx/job/unread/"

# `idx/alloc/host/<host>/<id>`: a live (booked or releasing) allocation, by
# host and then job id. A host id holds no `/`.
comptime ON_HOST: StaticString = "idx/alloc/host/"

# `idx/alloc/freed/<at>/<id>`: a freed allocation, `<at>` the nanoseconds of its
# free as twenty digits, so the keys sort by the free and then by job id.
comptime FREED: StaticString = "idx/alloc/freed/"

# `idx/alloc/unread/<id>`: an allocation row this build cannot read, as
# `UNREAD_JOB`.
comptime UNREAD_ALLOCATION: StaticString = "idx/alloc/unread/"

# `idx/callback/due/<at>/<id>`: a callback row that is due, `<at>` the
# nanoseconds of its next try as twenty digits.
comptime CALLBACK_DUE: StaticString = "idx/callback/due/"

# The digits of a stamp: the most a `UInt64` of nanoseconds has.
comptime STAMP_DIGITS: Int = 20


def backfilled() -> List[String]:
    """The spaces the full backfill makes agree with the tables, in key order."""
    return [
        String(FREED),
        String(ON_HOST),
        String(UNREAD_ALLOCATION),
        String(ACTIVE),
        String(DUE),
        String(QUEUED),
        String(UNREAD_JOB),
    ]


def index_layout() -> String:
    """The layout of the index spaces this build backfills:
    `INDEX_LAYOUT_VERSION`, then each space's prefix, one to a line. A build
    that adds a space, or changes what an entry is, has another, so its ticks
    over a store pass over the tables once."""
    var out = String(INDEX_LAYOUT_VERSION)
    var spaces = backfilled()
    for i in range(len(spaces)):
        out += "\n"
        out += spaces[i]
    return out^


def job(id: JobId) -> String:
    """The key of the record of the job `id`."""
    return String(JOB) + id.as_str()


def allocation(id: JobId) -> String:
    """The key of the allocation of the job `id`."""
    return String(ALLOCATION) + id.as_str()


def mark(id: JobId) -> String:
    """The key of the mark of the queued whole-host job `id`."""
    return String(MARK) + id.as_str()


def attempt(id: JobId, number: UInt32) -> String:
    """The key of attempt `number` of the job `id`: the number as ten digits, so
    the attempts of a job sort in order."""
    var digits = String(number)
    var out = String(ATTEMPT) + id.as_str() + "/"
    for _ in range(10 - digits.byte_length()):
        out += "0"
    out += digits
    return out^


def attempt_prefix(id: JobId) -> String:
    """The prefix of every attempt key of the job `id`."""
    return String(ATTEMPT) + id.as_str() + "/"


def attempt_job(key: String) -> Optional[JobId]:
    """The job an attempt key is of, nothing for a key that is not one (no
    `attempt/` prefix, no `/` after the id, or an id that is not a job id)."""
    var rest = _strip(key, ATTEMPT)
    if not rest:
        return Optional[JobId]()
    var text = rest.value()
    var slash = text.find("/").or_else(-1)
    if slash < 0:
        return Optional[JobId]()
    try:
        return Optional[JobId](JobId.parse(String(text[byte=0:slash])))
    except:
        return Optional[JobId]()


def taint(host: HostId) -> String:
    """The key of the taint row of `host`."""
    return String(TAINT) + host.as_str()


def cordon(host: HostId) -> String:
    """The key of the cordon row of `host`."""
    return String(CORDON) + host.as_str()


def hostmark(host: HostId) -> String:
    """The key of the scale-down mark of `host`."""
    return String(HOSTMARK) + host.as_str()


def pool(pool: String) -> String:
    """The key of the admission row of the pool `pool`."""
    return String(POOL) + pool


def binding(host: HostId) -> String:
    """The key of the server's binding of `host`."""
    return String(BINDING) + host.as_str()


def callback(id: JobId) -> String:
    """The key of the callback row of the job `id`."""
    return String(CALLBACK) + id.as_str()


def node(host: HostId) -> String:
    """The key of the record of the agent of `host`."""
    return String(NODE) + host.as_str()


def duty(duty: String) -> String:
    """The key of the row of the periodic duty `duty`."""
    return String(PERIODIC) + duty


def hostbook(host: HostId) -> String:
    """The key of the reservation row of `host`."""
    return String(HOSTBOOK) + host.as_str()


def dispatch_prefix(host: HostId) -> String:
    """The prefix of every dispatch message of `host`."""
    return String(DISPATCH) + host.as_str() + "/"


def dispatch(
    host: HostId, at: StoreTime, allocation: AllocationId, kind: DispatchKind
) -> String:
    """The key of the dispatch message of `kind` for the allocation
    `allocation` on `host`, queued at `at`: a start sorts before the stop of the
    same allocation."""
    var word = String("start")
    if kind == DispatchKind.Stop:
        word = String("stop")
    return (
        String(DISPATCH)
        + host.as_str()
        + "/"
        + stamp(at)
        + "-"
        + String(allocation)
        + "-"
        + word
    )


def stamp(time: StoreTime) -> String:
    """A time as the nanoseconds since the clock's origin in `STAMP_DIGITS`
    digits, so the stamps sort as the times do."""
    var digits = String(time.ns)
    var out = String("")
    for _ in range(STAMP_DIGITS - digits.byte_length()):
        out += "0"
    out += digits
    return out^


def active(id: JobId) -> String:
    """The `idx/job/active/` entry of the job `id`."""
    return String(ACTIVE) + id.as_str()


def queued(id: JobId) -> String:
    """The `idx/job/queued/` entry of the job `id`."""
    return String(QUEUED) + id.as_str()


def due(end: StoreTime, id: JobId) -> String:
    """The `idx/job/due/` entry of the job `id` whose retention ends at `end`."""
    return String(DUE) + stamp(end) + "/" + id.as_str()


def due_below(at: StoreTime) -> String:
    """The key below every `due` entry of `at` and above those before it (no
    trailing `/`, so it sorts before every entry of that stamp)."""
    return String(DUE) + stamp(at)


def callback_due(at: StoreTime, id: JobId) -> String:
    """The `idx/callback/due/` entry of the callback of the job `id`, due at
    `at`."""
    return String(CALLBACK_DUE) + stamp(at) + "/" + id.as_str()


def callback_due_below(at: StoreTime) -> String:
    """The key below every `callback_due` entry of `at`."""
    return String(CALLBACK_DUE) + stamp(at)


def on_host(host: HostId, id: JobId) -> String:
    """The `idx/alloc/host/` entry of the allocation of the job `id` on
    `host`."""
    return String(ON_HOST) + host.as_str() + "/" + id.as_str()


def on_host_prefix(host: HostId) -> String:
    """The prefix of every `on_host` entry of `host`."""
    return String(ON_HOST) + host.as_str() + "/"


def freed(at: StoreTime, id: JobId) -> String:
    """The `idx/alloc/freed/` entry of the allocation of the job `id` freed at
    `at`."""
    return String(FREED) + stamp(at) + "/" + id.as_str()


def freed_below(at: StoreTime) -> String:
    """The key below every `freed` entry of `at`."""
    return String(FREED) + stamp(at)


def unread(key: String) -> Optional[String]:
    """The entry of the unread space that a row `key` (a `job/` or `alloc/` row)
    belongs under, nothing for a key of another table."""
    var job_rest = _strip(key, JOB)
    if job_rest:
        return Optional[String](String(UNREAD_JOB) + job_rest.value())
    var allocation_rest = _strip(key, ALLOCATION)
    if allocation_rest:
        return Optional[String](String(UNREAD_ALLOCATION) + allocation_rest.value())
    return Optional[String]()


def indexed_row(entry: String) -> Optional[String]:
    """The row an index `entry` points at (`job/<id>` or `alloc/<id>`), nothing
    for a key of no space this build names, an entry with no id, and a stamp
    that is not `STAMP_DIGITS` digits before a `/`."""
    var table = String("")
    var id = Optional[String]()
    var active_rest = _strip(entry, ACTIVE)
    var queued_rest = _strip(entry, QUEUED)
    var due_rest = _strip(entry, DUE)
    var unread_job_rest = _strip(entry, UNREAD_JOB)
    var on_host_rest = _strip(entry, ON_HOST)
    var freed_rest = _strip(entry, FREED)
    var unread_allocation_rest = _strip(entry, UNREAD_ALLOCATION)
    if active_rest:
        table = String(JOB)
        id = active_rest^
    elif queued_rest:
        table = String(JOB)
        id = queued_rest^
    elif due_rest:
        table = String(JOB)
        id = _stamped(due_rest.value())
    elif unread_job_rest:
        table = String(JOB)
        id = unread_job_rest^
    elif on_host_rest:
        table = String(ALLOCATION)
        var text = on_host_rest.value()
        var slash = text.find("/").or_else(-1)
        if slash >= 0:
            id = Optional[String](String(text[byte = slash + 1 :]))
    elif freed_rest:
        table = String(ALLOCATION)
        id = _stamped(freed_rest.value())
    elif unread_allocation_rest:
        table = String(ALLOCATION)
        id = unread_allocation_rest^
    else:
        return Optional[String]()
    if not id or id.value().byte_length() == 0:
        return Optional[String]()
    return Optional[String](table + id.value())


def _strip(text: String, prefix: String) -> Optional[String]:
    """What follows `prefix` in `text`, nothing when `text` does not start with
    it."""
    if not text.startswith(prefix):
        return Optional[String]()
    return Optional[String](String(text[byte = prefix.byte_length() :]))


def _stamped(rest: String) -> Optional[String]:
    """The id of `<stamp>/<id>`: the first `STAMP_DIGITS` bytes are ASCII digits
    and the next is `/`; nothing otherwise."""
    var bytes = rest.as_bytes()
    if len(bytes) <= STAMP_DIGITS:
        return Optional[String]()
    for i in range(STAMP_DIGITS):
        if bytes[i] < 0x30 or bytes[i] > 0x39:
            return Optional[String]()
    if bytes[STAMP_DIGITS] != 0x2F:
        return Optional[String]()
    return Optional[String](String(rest[byte = STAMP_DIGITS + 1 :]))
