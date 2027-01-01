//! The names the server opens its store transactions under ([`js_state::named()`]): what a slow
//! hold of a Postgres store's commit head logs, and the `txn` label of
//! `js_store_head_hold_seconds`. One name for each kind of work that writes the store, set on the
//! thread that makes the store calls (inside the closure the pool for blocking calls runs); a
//! transaction of work not named here is `unnamed`.

use js_state::TxnName;

/// The settlement of a host the operator says is gone ([`crate::job_loss::settle_absent`]).
pub(crate) const ABSENT_SETTLE: TxnName = TxnName::new("absent-settle");
/// A pass of a completion callback deliverer: its claims and its answers.
pub(crate) const CALLBACKS: TxnName = TxnName::new("callbacks");
/// A job's cancel.
pub(crate) const CANCEL: TxnName = TxnName::new("cancel");
/// A cordon of a host, or its lift.
pub(crate) const CORDON: TxnName = TxnName::new("cordon");
/// The acknowledgements of a dispatch poll.
pub(crate) const DISPATCH_ACK: TxnName = TxnName::new("dispatch-ack");
/// A dispatch poll's claim of its host's due messages, the first or a held one.
pub(crate) const DISPATCH_CLAIM: TxnName = TxnName::new("dispatch-claim");
/// The claim of a period's duty (the job pass's, the feed trim's).
pub(crate) const DUTY_CLAIM: TxnName = TxnName::new("duty-claim");
/// The trim of the job store's change feed.
pub(crate) const FEED_TRIM: TxnName = TxnName::new("feed-trim");
/// The forgetting of silent hosts' node rows, after a job pass.
pub(crate) const FORGET_SILENT: TxnName = TxnName::new("forget-silent");
/// A heartbeat's job listing: what it ends, frees, advances and answers.
pub(crate) const HEARTBEAT_LISTING: TxnName = TxnName::new("heartbeat-listing");
/// A heartbeat's write of its host's node row.
pub(crate) const HEARTBEAT_ROW: TxnName = TxnName::new("heartbeat-row");
/// A hello's write of its host's node row.
pub(crate) const HELLO_ROW: TxnName = TxnName::new("hello-row");
/// The trim of the usage history, after a job pass.
pub(crate) const HISTORY_TRIM: TxnName = TxnName::new("history-trim");
/// A write of the host bindings, their taints included.
pub(crate) const HOST_BINDINGS: TxnName = TxnName::new("host-bindings");
/// The job pass: expiries, deletes and losses.
pub(crate) const JOB_PASS: TxnName = TxnName::new("job-pass");
/// The end of an orphan a host reported.
pub(crate) const ORPHAN_END: TxnName = TxnName::new("orphan-end");
/// A pass over the queued jobs, the tick's or a poke's.
pub(crate) const PLACEMENT: TxnName = TxnName::new("placement");
/// The retirement of a host: its node row and what it held.
pub(crate) const RETIRE: TxnName = TxnName::new("retire");
/// The scaler's tick or a provider's notice: its records, marks and cordons.
pub(crate) const SCALER: TxnName = TxnName::new("scaler");
/// A submit's insert of its job.
pub(crate) const SUBMIT: TxnName = TxnName::new("submit");
/// The drop of the taints a placement's host jobs left.
pub(crate) const TAINTS: TxnName = TxnName::new("taints");
/// The usage hub's flush and prune.
pub(crate) const USAGE: TxnName = TxnName::new("usage");
