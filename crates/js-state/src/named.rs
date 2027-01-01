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

/// The name a transaction opened on this thread now carries.
// Only the Postgres backend reads it.
#[cfg(any(test, feature = "postgres"))]
pub(crate) fn current() -> TxnName {
    NAME.with(Cell::get).unwrap_or(TxnName::UNNAMED)
}

#[cfg(test)]
mod tests {
    use super::{TxnName, current, named};

    const OUTER: TxnName = TxnName::new("outer");
    const INNER: TxnName = TxnName::new("inner");

    // Catches a name that outlives its call, and one an inner call leaves in place of the outer.
    #[test]
    fn a_name_is_set_for_its_call_alone_and_an_inner_one_gives_way_to_the_outer_again() {
        assert_eq!(current(), TxnName::UNNAMED);
        let seen = named(OUTER, || {
            let before = current();
            let inner = named(INNER, current);
            (before, inner, current())
        });
        assert_eq!(seen, (OUTER, INNER, OUTER));
        assert_eq!(current(), TxnName::UNNAMED);
        assert_eq!(OUTER.as_str(), "outer");
        assert_eq!(TxnName::UNNAMED.as_str(), "unnamed");
    }

    // Catches a name shared between threads: a transaction of another thread is not given it.
    #[test]
    fn a_name_is_not_seen_on_another_thread() {
        let there = named(OUTER, || {
            std::thread::scope(|scope| scope.spawn(current).join())
        });
        assert_eq!(there.ok(), Some(TxnName::UNNAMED));
    }

    // Catches a name left set after its call panicked, which every later transaction of the
    // thread would then carry.
    #[test]
    fn a_name_whose_call_panicked_is_unset() {
        let panicked = std::panic::catch_unwind(|| named(OUTER, || panic!("the call fails")));
        assert!(panicked.is_err());
        assert_eq!(current(), TxnName::UNNAMED);
    }
}
