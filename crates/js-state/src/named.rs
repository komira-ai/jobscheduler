//! What a caller calls the transactions of its store calls: [`named`] runs a call on this thread
//! under a [`TxnName`], and every transaction a store opens on the thread while the name is set
//! carries it. A backend that measures its commits (Postgres, which logs and counts how long
//! each holds its commit head) reports them by that name; the others ignore it.
//!
//! The name is the calling thread's own, as the tally of the Postgres store's checkout waits
//! is: a transaction of another thread at the same time is not given it. A name set inside
//! another is the one a transaction inside it carries, and the outer one is set again once the
//! inner call ends, even when it panicked. A transaction opened under no name carries
//! [`TxnName::UNNAMED`].

use std::cell::Cell;

/// The name of a kind of transaction, as a log line and a metric label say it: one of a small
/// set fixed when the program is built (a `&'static str`), never a key or anything else that
/// grows with the data.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct TxnName(&'static str);

impl TxnName {
    /// The name of a transaction opened under no [`named`] call.
    pub const UNNAMED: TxnName = TxnName("unnamed");

    /// The name `name`.
    #[must_use]
    pub const fn new(name: &'static str) -> TxnName {
        TxnName(name)
    }

    /// The name as text.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        self.0
    }
}

thread_local! {
    /// The name set on this thread, if any.
    static NAME: Cell<Option<TxnName>> = const { Cell::new(None) };
}

/// Sets the name that was set before back when a named call ends, even when it panicked.
struct Restore(Option<TxnName>);

impl Drop for Restore {
    fn drop(&mut self) {
        NAME.with(|name| name.set(self.0));
    }
}

/// Runs `work` on this thread with `name` as the name of every transaction a store opens for it
/// on the thread; what `work` returned.
pub fn named<T>(name: TxnName, work: impl FnOnce() -> T) -> T {
    let _restore = Restore(NAME.with(|set| set.replace(Some(name))));
    work()
}
