//! The keys of the job store's rows. A job id is the key text as it is: its alphabet holds no
//! `/` and nothing that needs escaping.

use js_state::StoreTime;
use js_types::HostId;

use crate::ids::{AllocationId, JobId};
use crate::record::DispatchKind;

/// `job/<id>`: a job's record.
pub const JOB: &str = "job/";

/// `alloc/<id>`: the allocation of the job with that id. It has the job's id, so a job's
/// allocation is one read, not a scan.
pub const ALLOCATION: &str = "alloc/";

/// `mark/<id>`: the mark of the queued whole-host job with that id, found from its job without
/// a scan. No `idx/` space names it.
pub const MARK: &str = "mark/";

/// `taint/<host>`: the taint a host-isolation job's placement put on the host, written in the
/// transaction that places the job and deleted only by [`crate::JobStore::drop_taints`], at
/// the version read. Every placement's transaction checks it absent. No `idx/` space names it.
pub const TAINT: &str = "taint/";

/// `cordon/<host>`: the cordon of a host, a row with a time to live that lapses when the
/// cordon does, written by [`crate::JobStore::cordon_host`] and deleted by
/// [`crate::JobStore::uncordon_host`]. Every placement's transaction checks it absent. No
/// `idx/` space names it.
pub const CORDON: &str = "cordon/";

/// `hostmark/<host>`: the scale-down mark of a host ([`crate::ScaleMark`]), written at the
/// version read by [`crate::JobStore::mark_host`] and deleted at it by
/// [`crate::JobStore::unmark_host`]. Every placement's transaction checks it absent. No `idx/`
/// space names it.
pub const HOSTMARK: &str = "hostmark/";

/// `pool/<pool>`: the admission row of a pool. Its value is empty and means nothing: the hello
/// of a host new to the pool writes it at the version read, beside the host's `node/` row, so
/// two such hellos of one pool are serialized and each counts the other's row
/// ([`crate::JobStore::hello_node_in_pool`]).
pub const POOL: &str = "pool/";

/// `hosts/binding/<host>`: the server's binding of a host, a JSON object it writes and reads
/// itself. The job store reads one only to find whether it holds a taint (its `taint_reason`),
/// in the transaction that places a job on the host.
pub const BINDING: &str = "hosts/binding/";

/// `hostbook/<host>`: the reservation row of a host. Every placement made through
/// [`crate::JobStore::place_claimed`] writes it in the transaction that places the job, at the
/// version that transaction read, so a reader that works from a picture of the host sees it
/// move. Its value is the allocation id of the last placement and means nothing else: the
/// allocation rows decide what is booked. It is deleted with the host's `node/` row when the
/// host is forgotten ([`crate::JobStore::forget_silent_nodes`], [`crate::JobStore::forget_node`],
/// [`crate::JobStore::retire_node`]), so the rows of hosts that come and go do not pile up.
pub const HOSTBOOK: &str = "hostbook/";

/// `periodic/<duty>`: when a periodic duty of the servers next runs, as the microseconds since
/// the Unix epoch of its next run, eight bytes, big-endian. Each server that is due advances the
/// row with a compare-and-set ([`crate::JobStore::claim_duty`]); the one whose advance
/// commits runs the duty for that period.
pub const PERIODIC: &str = "periodic/";

/// `dispatch/<host>/<seq>`: a message to the host's agent ([`crate::DispatchMessage`]), a start
/// or a stop of one allocation. `<seq>` is `<at>-<allocation>-<kind>`: `<at>` the nanoseconds of
/// the store's time the message was queued at as twenty digits, `<allocation>` the allocation id
/// and `<kind>` `start` or `stop`, so the keys of a host sort in the order its messages were
/// queued, and the start of an allocation before its stop. The host's agent takes them in that
/// order ([`crate::JobStore::claim_dispatch`]). No `idx/` space names them.
pub const DISPATCH: &str = "dispatch/";

/// `callback/<id>`: the delivery of the completion callback of the job with that id
/// (`docs/design/job-retry-and-completion-callback.md`, section 5.5), the one row that holds the
/// callback's signing key. Written armed in the transaction that records the job, made due in
/// the one that ends it, and deleted with the job's row at its retention end. Its pending row
/// has one entry under `idx/callback/due/`.
pub const CALLBACK: &str = "callback/";

/// `node/<host>`: a host's presence ([`crate::NodeRecord`]): its session, what its hello
/// announced and what its last applied beat left, written by [`crate::JobStore::hello_node`]
/// and [`crate::JobStore::beat_node`] at the version read and deleted by
/// [`crate::JobStore::forget_node`]. Beside, and not under, the usage rows' `usage/node/`. No
/// `idx/` space names it.
pub const NODE: &str = "node/";

/// `attempt/<id>/<n>`: the row of attempt `<n>` of the job `<id>`, an attempt that ran
/// ([`crate::AttemptRow`]): `<n>` as ten digits, so a job's rows sort by number, and a job id
/// holds no `/`, so one job's rows are a prefix no other job's share. Written in the commit
/// that ends or retries the attempt, read by [`crate::JobStore::attempt_row`], and deleted by
/// the retention sweep before the job's row ([`crate::JobStore::tick`]), which also deletes
/// the rows whose job's row is gone. No `idx/` space names them.
pub const ATTEMPT: &str = "attempt/";

/// `sizes/`: the learned job sizes a server keeps (`store::sizes`): its head and its rows. None of
/// them is a job table, and no `idx/` space names them.
pub(crate) const SIZES: &str = "sizes/";

/// `sizes/head`: the head of the learned sizes ([`crate::SizesHead`]): the server that writes
/// them and the job allocations live at its last pass.
pub(crate) const SIZES_HEAD: &str = "sizes/head";

/// `sizes/row/<name>`: one row of the learned sizes, named and encoded by the placer.
pub(crate) const SIZES_ROW: &str = "sizes/row/";

/// `meta/cordons/restored`: empty, written once by the first server that carried the cordons an
/// earlier release kept only in its host bindings into the cordon table
/// ([`crate::JobStore::restore_cordons`]); with it, no later start writes a cordon back.
pub const CORDONS_RESTORED: &str = "meta/cordons/restored";

/// `meta/jobs/schema`: the schema version of the job, allocation and mark rows, four bytes,
/// big-endian, written once by the first store to open.
pub const SCHEMA: &str = "meta/jobs/schema";

/// `meta/jobs/indexes`: the index layout ([`index_layout`]) the last full index backfill made
/// the `idx/` spaces agree with, as text, written after that backfill. A job store's open runs
/// the full backfill only when this row does not hold its own build's layout (a store no build
/// of that layout has opened), so an open does not read every row of the tables.
pub(crate) const INDEXED: &str = "meta/jobs/indexes";

/// `meta/jobs/digested`: empty, written by the first boot raise that read every ended job and
/// replaced the files' contents an ended row still held by their digests
/// ([`crate::JobStore::raise_at_boot`]); with it, a boot reads the ended jobs whose retention end
/// it raises and no others.
pub(crate) const DIGESTED: &str = "meta/jobs/digested";

/// The version of [`index_layout`]: raised by a build that changes which entries a job or
/// allocation row calls for without adding a space.
const INDEX_LAYOUT_VERSION: u32 = 1;

/// The spaces the full backfill makes agree with the tables, in key order.
const BACKFILLED: [&str; 7] = [
    FREED,
    ON_HOST,
    UNREAD_ALLOCATION,
    ACTIVE,
    DUE,
    QUEUED,
    UNREAD_JOB,
];

/// The layout of the index spaces this build backfills: [`INDEX_LAYOUT_VERSION`], then each
/// space's prefix, one to a line. A build that adds a space, or changes what an entry is, has
/// another, so its first open over a store runs the full backfill, as does the open of any
/// build whose layout differs from the one the store's [`INDEXED`] row names (an older build
/// opened after a later one).
pub(crate) fn index_layout() -> String {
    let spaces = BACKFILLED.iter().map(|space| format!("\n{space}"));
    format!("{INDEX_LAYOUT_VERSION}{}", spaces.collect::<String>())
}

/// The key of the job `id`.
#[must_use]
pub fn job(id: &JobId) -> String {
    format!("{JOB}{id}")
}

/// The key of the allocation of the job `id`.
#[must_use]
pub fn allocation(id: &JobId) -> String {
    format!("{ALLOCATION}{id}")
}

/// The key of the mark of the job `id`.
#[must_use]
pub fn mark(id: &JobId) -> String {
    format!("{MARK}{id}")
}

/// The key of the row of attempt `number` of the job `id`.
pub(crate) fn attempt(id: &JobId, number: u32) -> String {
    format!("{ATTEMPT}{id}/{number:010}")
}

/// The prefix of every attempt row of the job `id`.
pub(crate) fn attempt_prefix(id: &JobId) -> String {
    format!("{ATTEMPT}{id}/")
}

/// The job whose attempt row `key` is; `None` for a key that is not one (outside
/// [`ATTEMPT`], with no number, or naming no job id).
pub(crate) fn attempt_job(key: &str) -> Option<JobId> {
    let (id, _) = key.strip_prefix(ATTEMPT)?.split_once('/')?;
    JobId::parse(id).ok()
}

/// The key of the taint of `host`.
#[must_use]
pub fn taint(host: &HostId) -> String {
    format!("{TAINT}{host}")
}

/// The key of the cordon of `host`.
#[must_use]
pub fn cordon(host: &HostId) -> String {
    format!("{CORDON}{host}")
}

/// The key of the scale-down mark of `host`.
#[must_use]
pub fn hostmark(host: &HostId) -> String {
    format!("{HOSTMARK}{host}")
}

/// The key of the admission row of the pool `pool`.
#[must_use]
pub fn pool(pool: &str) -> String {
    format!("{POOL}{pool}")
}

/// The key of the server's binding of `host`.
#[must_use]
pub fn binding(host: &HostId) -> String {
    format!("{BINDING}{host}")
}

/// The key of the callback delivery of the job `id`.
#[must_use]
pub fn callback(id: &JobId) -> String {
    format!("{CALLBACK}{id}")
}

/// The key of the presence row of `host`.
#[must_use]
pub fn node(host: &HostId) -> String {
    format!("{NODE}{host}")
}

/// The key of the row of the periodic duty `duty`.
#[must_use]
pub fn duty(duty: &str) -> String {
    format!("{PERIODIC}{duty}")
}

/// The key of the reservation row of `host`.
#[must_use]
pub fn hostbook(host: &HostId) -> String {
    format!("{HOSTBOOK}{host}")
}

/// The prefix of every dispatch message of `host`.
#[must_use]
pub fn dispatch_prefix(host: &HostId) -> String {
    format!("{DISPATCH}{host}/")
}

/// The key of the dispatch message of `kind` for the allocation `allocation` on `host`, queued
/// at `at`.
pub(crate) fn dispatch(
    host: &HostId,
    at: StoreTime,
    allocation: AllocationId,
    kind: DispatchKind,
) -> String {
    let word = match kind {
        DispatchKind::Start => "start",
        DispatchKind::Stop => "stop",
    };
    format!("{DISPATCH}{host}/{}-{allocation}-{word}", stamp(at))
}

/// `idx/`: the secondary key spaces. Each entry is a key with an empty value, written in the
/// transaction that writes the row it points at, so it never disagrees with a row the job store
/// wrote. A key under `idx/` that none of the spaces below names (a later build's) is left as
/// it is.
pub(crate) const INDEX: &str = "idx/";

/// `idx/job/active/<id>`: a job that has not ended (queued, placed, starting or running).
pub(crate) const ACTIVE: &str = "idx/job/active/";

/// `idx/job/queued/<id>`: a queued job, also under [`ACTIVE`]: what the placement engine reads
/// on each pass ([`crate::JobStore::queued`]). A store an earlier build wrote has none of these
/// entries until a build that names them opens it ([`crate::JobStore::backfill_indexes`]).
pub(crate) const QUEUED: &str = "idx/job/queued/";

/// `idx/job/due/<end>/<id>`: an ended job, `<end>` the nanoseconds of its retention end on the
/// store's clock as twenty digits (zero for an ended row an earlier build wrote without one),
/// so the keys sort by retention end and then by job id.
pub(crate) const DUE: &str = "idx/job/due/";

/// `idx/job/unread/<id>`: a job row this build cannot read (a later build's, or one that does
/// not parse), found by the backfill. Every indexed read of the job table reads these rows too,
/// so it treats them as a scan of the table would.
pub(crate) const UNREAD_JOB: &str = "idx/job/unread/";

/// `idx/alloc/host/<host>/<id>`: a live (booked or releasing) allocation, by host and then job
/// id. A host id holds no `/`.
pub(crate) const ON_HOST: &str = "idx/alloc/host/";

/// `idx/alloc/freed/<at>/<id>`: a freed allocation, `<at>` the nanoseconds of its free as
/// twenty digits, so the keys sort by the free and then by job id.
pub(crate) const FREED: &str = "idx/alloc/freed/";

/// `idx/alloc/unread/<id>`: an allocation row this build cannot read, as [`UNREAD_JOB`].
pub(crate) const UNREAD_ALLOCATION: &str = "idx/alloc/unread/";

/// `idx/callback/due/<at>/<id>`: a pending callback, `<at>` the nanoseconds of the instant a
/// claim may next take it (the end of the claim that holds it, else its next try) as twenty
/// digits, so the keys sort by that instant and then by job id. Its entries move only with the
/// writes of their rows, and the backfill leaves them as they are; a claim that meets an entry
/// its row no longer calls for deletes it.
pub(crate) const CALLBACK_DUE: &str = "idx/callback/due/";

/// The width of a time in an index key: the digits of `u64::MAX`.
const STAMP_DIGITS: usize = 20;

/// `time` as an index key's stamp: its nanoseconds, saturating at `u64::MAX`, as
/// [`STAMP_DIGITS`] digits, so stamps sort as the times do.
pub(crate) fn stamp(time: StoreTime) -> String {
    let nanos = u64::try_from(time.as_duration().as_nanos()).unwrap_or(u64::MAX);
    format!("{nanos:0width$}", width = STAMP_DIGITS)
}

/// The active entry of the job `id`.
pub(crate) fn active(id: &JobId) -> String {
    format!("{ACTIVE}{id}")
}

/// The queued entry of the job `id`.
pub(crate) fn queued(id: &JobId) -> String {
    format!("{QUEUED}{id}")
}

/// The due entry of the job `id`, whose retention ends at `end`.
pub(crate) fn due(end: StoreTime, id: &JobId) -> String {
    format!("{DUE}{}/{id}", stamp(end))
}

/// The first due entry of a job whose retention ends at `at`: a scan of [`DUE`] up to it,
/// excluded, reads exactly the entries that end before `at`.
pub(crate) fn due_below(at: StoreTime) -> String {
    format!("{DUE}{}", stamp(at))
}

/// The due entry of the callback of the job `id`, claimable from `at`.
pub(crate) fn callback_due(at: StoreTime, id: &JobId) -> String {
    format!("{CALLBACK_DUE}{}/{id}", stamp(at))
}

/// The first due entry of a callback claimable from `at`, as [`due_below`].
pub(crate) fn callback_due_below(at: StoreTime) -> String {
    format!("{CALLBACK_DUE}{}", stamp(at))
}

/// The on-host entry of the allocation of the job `id`, on `host`.
pub(crate) fn on_host(host: &HostId, id: &JobId) -> String {
    format!("{ON_HOST}{host}/{id}")
}

/// The prefix of every on-host entry of `host`.
pub(crate) fn on_host_prefix(host: &HostId) -> String {
    format!("{ON_HOST}{host}/")
}

/// The freed entry of the allocation of the job `id`, freed at `at`.
pub(crate) fn freed(at: StoreTime, id: &JobId) -> String {
    format!("{FREED}{}/{id}", stamp(at))
}

/// The first freed entry of an allocation freed at `at`, as [`due_below`].
pub(crate) fn freed_below(at: StoreTime) -> String {
    format!("{FREED}{}", stamp(at))
}

/// The unread entry of the row `key`, `None` for a key outside the job and allocation tables.
pub(crate) fn unread(key: &str) -> Option<String> {
    if let Some(rest) = key.strip_prefix(JOB) {
        Some(format!("{UNREAD_JOB}{rest}"))
    } else {
        key.strip_prefix(ALLOCATION)
            .map(|rest| format!("{UNREAD_ALLOCATION}{rest}"))
    }
}

/// The row an index entry points at: `job/<id>` or `alloc/<id>`. `None` for a key no space of
/// this build names, which is left as it is.
pub(crate) fn indexed_row(entry: &str) -> Option<String> {
    let stamped = |rest: &str| {
        let (stamp, id) = rest.split_at_checked(STAMP_DIGITS)?;
        let id = id.strip_prefix('/')?;
        stamp
            .bytes()
            .all(|byte| byte.is_ascii_digit())
            .then(|| id.to_owned())
    };
    let (table, id) = if let Some(id) = entry.strip_prefix(ACTIVE) {
        (JOB, Some(id.to_owned()))
    } else if let Some(id) = entry.strip_prefix(QUEUED) {
        (JOB, Some(id.to_owned()))
    } else if let Some(rest) = entry.strip_prefix(DUE) {
        (JOB, stamped(rest))
    } else if let Some(id) = entry.strip_prefix(UNREAD_JOB) {
        (JOB, Some(id.to_owned()))
    } else if let Some(rest) = entry.strip_prefix(ON_HOST) {
        (
            ALLOCATION,
            rest.split_once('/').map(|(_, id)| id.to_owned()),
        )
    } else if let Some(rest) = entry.strip_prefix(FREED) {
        (ALLOCATION, stamped(rest))
    } else if let Some(id) = entry.strip_prefix(UNREAD_ALLOCATION) {
        (ALLOCATION, Some(id.to_owned()))
    } else {
        return None;
    };
    id.filter(|id| !id.is_empty())
        .map(|id| format!("{table}{id}"))
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use js_state::StoreTime;
    use js_types::HostId;

    use super::*;

    fn id(text: &str) -> JobId {
        JobId::parse(text).expect("a valid job id")
    }

    // Catches an entry mapped back to the wrong row, a stamp that is not fixed-width (which
    // would sort 10 before 9), and a key of an unnamed space or a malformed stamp taken as
    // one of this build's entries.
    #[test]
    fn every_entry_names_its_row_and_nothing_else_is_taken_for_one() {
        let at = StoreTime::from_duration(Duration::from_nanos(9));
        let host = HostId::new("host-a").expect("a host");
        let job = id("j-1");
        for (entry, row) in [
            (active(&job), "job/j-1"),
            (queued(&job), "job/j-1"),
            (due(at, &job), "job/j-1"),
            (unread("job/j-1").expect("a job key"), "job/j-1"),
            (on_host(&host, &job), "alloc/j-1"),
            (freed(at, &job), "alloc/j-1"),
            (unread("alloc/j-1").expect("an allocation key"), "alloc/j-1"),
        ] {
            assert_eq!(indexed_row(&entry).as_deref(), Some(row), "{entry}");
        }
        assert_eq!(due(at, &job), "idx/job/due/00000000000000000009/j-1");
        assert_eq!(queued(&job), "idx/job/queued/j-1");
        assert!(stamp(at) < stamp(StoreTime::from_duration(Duration::from_nanos(10))));
        assert!(due(at, &job) < due_below(at.saturating_add(Duration::from_nanos(1))));
        assert!(due_below(at) < due(at, &job));
        assert!(freed_below(at) < freed(at, &job));
        assert_eq!(on_host_prefix(&host), "idx/alloc/host/host-a/");
        assert_eq!(
            stamp(StoreTime::from_duration(Duration::from_secs(u64::MAX))),
            u64::MAX.to_string()
        );
        for other in [
            "idx/later/x",
            "idx/job/active/",
            "idx/job/queued/",
            "idx/job/due/123/j-1",
            "idx/job/due/0000000000000000000x/j-1",
            "idx/job/due/00000000000000000009j-1",
            "idx/alloc/host/host-a",
            "job/j-1",
            "mark/j-1",
            "taint/host-a",
            "cordon/host-a",
            "node/host-a",
        ] {
            assert_eq!(indexed_row(other), None, "{other}");
        }
        assert_eq!(unread("meta/jobs/schema"), None);
        assert_eq!(mark(&job), "mark/j-1");
        assert_eq!(taint(&host), "taint/host-a");
        assert_eq!(indexed_row(&taint(&host)), None);
        assert_eq!(
            unread(&taint(&host)),
            None,
            "a taint row has no unread entry"
        );
        assert_eq!(unread(&mark(&job)), None, "a mark row has no unread entry");
        assert_eq!(cordon(&host), "cordon/host-a");
        assert_eq!(indexed_row(&cordon(&host)), None);
        assert_eq!(
            unread(&cordon(&host)),
            None,
            "a cordon row has no unread entry"
        );
        assert_eq!(node(&host), "node/host-a");
        assert_eq!(unread(&node(&host)), None, "a node row has no unread entry");
    }

    // Catches dispatch keys that do not sort in the order a host's agent must take them: by the
    // time they were queued (fixed-width, so 10 after 9), then a start before the stop of the
    // same allocation; and a key that strays out of its host's prefix or into an index space.
    #[test]
    fn dispatch_keys_sort_by_queue_time_then_start_before_stop() {
        let host = HostId::new("host-a").expect("a host");
        let one = AllocationId::from_bits([1; 16]);
        let nine = StoreTime::from_duration(Duration::from_nanos(9));
        let ten = StoreTime::from_duration(Duration::from_nanos(10));
        let start = dispatch(&host, nine, one, DispatchKind::Start);
        assert_eq!(
            start,
            format!("dispatch/host-a/00000000000000000009-{one}-start")
        );
        let stop = dispatch(&host, nine, one, DispatchKind::Stop);
        assert!(start < stop, "a start sorts before its stop");
        assert!(
            stop < dispatch(
                &host,
                ten,
                AllocationId::from_bits([0; 16]),
                DispatchKind::Start
            )
        );
        assert_eq!(dispatch_prefix(&host), "dispatch/host-a/");
        assert!(start.starts_with(&dispatch_prefix(&host)));
        assert_eq!(indexed_row(&start), None);
        assert_eq!(unread(&start), None, "a dispatch row has no unread entry");
    }
}
