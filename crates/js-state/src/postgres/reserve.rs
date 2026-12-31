//! The reserve of a pool: [`RESERVED`] sessions beyond the pool's limit that only a call made
//! inside [`on_reserve`] takes. A call outside it waits once the pool's limit of sessions is on
//! loan, whoever holds them; a call inside it waits only once the limit and the reserve are,
//! so work that must not wait behind the rest of a process's store work (a server's answer
//! to a host's own call) gets a session while every other one is in use.
//!
//! The mark is the calling thread's own, as the tally of [`super::checkout_waits`] is: a
//! checkout another thread makes at the same time is not marked. Marks nest: the mark that was
//! set before [`on_reserve`] is set again when it returns, also when its work panicked. A store
//! with no pool (SQLite, the fake) has nothing to reserve and ignores the mark.

use std::cell::Cell;

/// How many sessions a pool holds beyond its limit for the calls made inside [`on_reserve`]:
/// one for each thread of the job server's host lane, and one for the scaler's cordon, which
/// holds the lane's gate off the lane.
pub const RESERVED: usize = 3;

thread_local! {
    /// Whether this thread's checkouts may take the reserve.
    static MARKED: Cell<bool> = const { Cell::new(false) };
}

/// Puts the mark that was set before back when [`on_reserve`] ends, even when its work
/// panicked.
struct Restore(bool);

impl Drop for Restore {
    fn drop(&mut self) {
        MARKED.with(|marked| marked.set(self.0));
    }
}

/// Runs `work` with this thread's checkouts of a pool allowed the pool's reserve, and returns
/// what it returned.
pub fn on_reserve<T>(work: impl FnOnce() -> T) -> T {
    let _restore = Restore(MARKED.with(|marked| marked.replace(true)));
    work()
}

/// Whether a checkout made now on this thread may take the reserve.
pub(super) fn marked() -> bool {
    MARKED.with(Cell::get)
}

#[cfg(test)]
mod tests {
    use super::{marked, on_reserve};

    // Catches a mark that is not set inside the call, one that stays set after it, and one
    // that a nested call clears before its outer call ends, or that a panic leaves set.
    #[test]
    fn the_mark_holds_inside_the_call_and_nests() {
        assert!(!marked());
        let inside = on_reserve(|| {
            let nested = on_reserve(marked);
            (nested, marked())
        });
        assert_eq!(inside, (true, true));
        assert!(!marked());
        let panicked = std::panic::catch_unwind(|| on_reserve(|| panic!("the work fails")));
        assert!(panicked.is_err());
        assert!(!marked(), "a panic leaves no mark");
    }
}
