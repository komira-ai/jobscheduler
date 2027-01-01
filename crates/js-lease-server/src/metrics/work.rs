//! The families of the server's own work, read when a scrape is answered and written after
//! those of [`super::render`]: the tasks it ran on the runtime's pool for blocking calls, the
//! queue statuses its passes wrote one commit each and, over a Postgres store, the statements
//! the store sent, the threads it started for its calls and how long its transactions held its
//! commit head, by the name the server opened each under ([`crate::store::names`]). A rate of
//! each, per second or per tick, is what the server costs its host and its store.

use std::fmt::Write as _;
use std::sync::atomic::Ordering;

use js_state::postgres::HeadHolds;

use super::Recorder;
use super::render::{counter, family, label, seconds};
use crate::api::Shared;
use crate::store::{ServerStore, StoreTally};

/// What the server has counted of its own work since it started.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Work {
    /// The tasks run on the runtime's pool for blocking calls ([`crate::util::blocking`]).
    pub(crate) blocking_tasks: u64,
    /// The queue statuses of unplaced jobs the passes wrote ([`Recorder`]).
    pub(crate) queue_status_writes: u64,
    /// What a Postgres store counted; `None` for SQLite or no store.
    pub(crate) store: Option<StoreTally>,
    /// How long a Postgres store's transactions held its commit head, by name; none for SQLite.
    pub(crate) holds: Vec<HeadHolds>,
}

impl Work {
    /// What the server of `shared`, whose events `recorder` counts, has counted so far.
    pub(crate) fn now(shared: &Shared, recorder: &Recorder) -> Work {
        Work {
            blocking_tasks: crate::util::blocking_tasks(),
            queue_status_writes: recorder.queue_status_writes.load(Ordering::Relaxed),
            store: shared.server_store().and_then(ServerStore::tally),
            holds: shared
                .server_store()
                .map_or_else(Vec::new, ServerStore::head_holds),
        }
    }
}

/// Writes the families of `work` to `out`: the blocking tasks and the queue status writes
/// always, the store's three only over a Postgres store.
pub(crate) fn write(out: &mut String, work: &Work) {
    let help = "Tasks the server ran on the runtime's pool for blocking calls: its store calls, file writes and syncs, each a hand-off to a thread of that pool and back.";
    counter(out, "js_blocking_tasks_total", help, work.blocking_tasks);
    let help = "Queue statuses of jobs a pass did not place that the pass wrote, each a read and a transaction of its own: a job's status changed (it waits for another reason, or the detail of its wait changed). A rate near the rate of passes times the queued jobs means every pass rewrites every queued job.";
    counter(
        out,
        "js_queue_status_writes_total",
        help,
        work.queue_status_writes,
    );
    if let Some(store) = work.store {
        let help = "Messages carrying statements the server's Postgres store sent, each a round trip: a read is one, a transaction one for each of its statements.";
        counter(out, "js_store_statements_total", help, store.statements);
        let help = "Threads the server's Postgres store started to make a call away from the runtime; none while every call is made on the runtime's pool for blocking calls. A rise means each call starts and ends a thread.";
        counter(out, "js_store_call_threads_total", help, store.threads);
        head_holds(out, &work.holds);
    }
}

/// `js_store_head_hold_seconds`: a histogram of each name's holds of the commit head.
fn head_holds(out: &mut String, holds: &[HeadHolds]) {
    let name = "js_store_head_hold_seconds";
    let help = "How long each transaction of the server's Postgres store that took the commit head held it, from the lock's grant to the end of its commit or rollback, by the name the server opened it under (txn; unnamed for work the server does not name). Every writer queues on that lock, so a long hold makes every other writer wait; a hold over a second is also logged.";
    family(out, name, "histogram", help);
    for held in holds {
        let txn = label(held.name.as_str());
        for (bound, seen) in &held.buckets {
            let le = seconds(*bound);
            let _ = writeln!(out, "{name}_bucket{{txn=\"{txn}\",le=\"{le}\"}} {seen}");
        }
        let (count, sum) = (held.count, seconds(held.sum));
        let _ = writeln!(out, "{name}_bucket{{txn=\"{txn}\",le=\"+Inf\"}} {count}");
        let _ = writeln!(out, "{name}_sum{{txn=\"{txn}\"}} {sum}");
        let _ = writeln!(out, "{name}_count{{txn=\"{txn}\"}} {count}");
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use js_state::postgres::HOLD_BOUNDS;

    use super::*;

    /// Asserts the whole text of the work families over a Postgres store and over none: the
    /// blocking tasks and the queue status writes always, the store's statements, threads and
    /// head holds only with the store's tally, each name's holds as one series of the histogram.
    /// It catches a family missing, renamed or out of order, a count read from the wrong
    /// field, store families written for a store that counts nothing, and a hold series with a
    /// bucket, its count or its sum missing or under the wrong name.
    #[test]
    fn the_work_is_written_with_the_store_families_only_over_postgres() {
        let tasks = "# HELP js_blocking_tasks_total Tasks the server ran on the runtime's pool for blocking calls: its store calls, file writes and syncs, each a hand-off to a thread of that pool and back.\n# TYPE js_blocking_tasks_total counter\njs_blocking_tasks_total 7\n# HELP js_queue_status_writes_total Queue statuses of jobs a pass did not place that the pass wrote, each a read and a transaction of its own: a job's status changed (it waits for another reason, or the detail of its wait changed). A rate near the rate of passes times the queued jobs means every pass rewrites every queued job.\n# TYPE js_queue_status_writes_total counter\njs_queue_status_writes_total 5\n";
        let mut alone = String::new();
        let none = Work {
            blocking_tasks: 7,
            queue_status_writes: 5,
            store: None,
            holds: Vec::new(),
        };
        write(&mut alone, &none);
        assert_eq!(alone, tasks);
        let mut over = String::new();
        let store = Some(StoreTally {
            statements: 41,
            threads: 3,
        });
        // Holds of 1.5 s each: at or below the bounds from 2.5 s up.
        let held = |name: &'static str, count: u64| HeadHolds {
            name: js_state::TxnName::new(name),
            buckets: HOLD_BOUNDS
                .map(|le| (le, count * u64::from(le.as_secs() >= 2)))
                .to_vec(),
            count,
            sum: Duration::from_millis(1_500 * count),
        };
        let holds = vec![held("dispatch-claim", 1), held("unnamed", 2)];
        write(
            &mut over,
            &Work {
                store,
                holds,
                ..none
            },
        );
        let statements = "# HELP js_store_statements_total Messages carrying statements the server's Postgres store sent, each a round trip: a read is one, a transaction one for each of its statements.\n# TYPE js_store_statements_total counter\njs_store_statements_total 41\n";
        let threads = "# HELP js_store_call_threads_total Threads the server's Postgres store started to make a call away from the runtime; none while every call is made on the runtime's pool for blocking calls. A rise means each call starts and ends a thread.\n# TYPE js_store_call_threads_total counter\njs_store_call_threads_total 3\n";
        let series = |txn: &str, above: u64, count: u64, sum: &str| {
            let bounds = [
                "0.005", "0.01", "0.025", "0.05", "0.1", "0.25", "0.5", "1", "2.5", "5", "10",
            ];
            let mut text = String::new();
            for (n, le) in bounds.iter().enumerate() {
                let seen = if n >= 8 { above } else { 0 };
                text.push_str(&format!(
                    "js_store_head_hold_seconds_bucket{{txn=\"{txn}\",le=\"{le}\"}} {seen}\n"
                ));
            }
            text.push_str(&format!(
                "js_store_head_hold_seconds_bucket{{txn=\"{txn}\",le=\"+Inf\"}} {count}\n"
            ));
            text.push_str(&format!(
                "js_store_head_hold_seconds_sum{{txn=\"{txn}\"}} {sum}\n"
            ));
            text.push_str(&format!(
                "js_store_head_hold_seconds_count{{txn=\"{txn}\"}} {count}\n"
            ));
            text
        };
        let holds = format!(
            "# HELP js_store_head_hold_seconds How long each transaction of the server's Postgres store that took the commit head held it, from the lock's grant to the end of its commit or rollback, by the name the server opened it under (txn; unnamed for work the server does not name). Every writer queues on that lock, so a long hold makes every other writer wait; a hold over a second is also logged.\n# TYPE js_store_head_hold_seconds histogram\n{}{}",
            series("dispatch-claim", 1, 1, "1.5"),
            series("unnamed", 2, 2, "3"),
        );
        assert_eq!(over, format!("{tasks}{statements}{threads}{holds}"));
    }
}
