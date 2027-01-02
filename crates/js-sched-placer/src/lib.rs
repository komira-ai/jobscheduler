//! The placer a registry takes at construction: the server's side of placing
//! work with `js-sched`, moved out of `js-lease-server` into a runtime-layer crate of its
//! own, which the server uses.
//!
//! [`map`] holds the pure conversions between the registry's vocabulary and the
//! scheduler's; it is `js_sched::map`, re-exported, and admission asks a host through it too.
//! [`place`] is the placer, [`place::SchedPlacer`]: it keeps one scheduler for the life of the
//! server, [`engine`], which follows the registry's hosts through the
//! registry's events and places the queued jobs ([`engine::jobs`]), those that need the whole
//! host included ([`engine::whole_jobs`]: it queues, marks and commits them from the job
//! tables).
//!
//! [`telemetry`] is what `/metrics` reads of the placement at each scrape.
//!
//! With the `test-support` feature, the placer and the engine also answer what a test reads
//! of them: what the scheduler books and charges on a host, and the scheduler itself.

/// Runs `$body` and, with the `test-support` feature, counts one run of phase `$phase` and adds the
/// time it took to its time, in this thread's [`pass_work::PassWork`]. The form with `;` after the
/// phase is for a body that gives nothing back.
macro_rules! timed {
    ($phase:expr; $body:expr) => {{
        #[cfg(any(test, feature = "test-support"))]
        let since = crate::pass_work::started();
        $body;
        #[cfg(any(test, feature = "test-support"))]
        crate::pass_work::timed($phase, since);
    }};
    ($phase:expr, $body:expr) => {{
        #[cfg(any(test, feature = "test-support"))]
        let since = crate::pass_work::started();
        let out = $body;
        #[cfg(any(test, feature = "test-support"))]
        crate::pass_work::timed($phase, since);
        out
    }};
}

/// With the `test-support` feature, binds `$since` to now, the start of a phase of a pass that
/// [`ended!`] ends; nothing without it.
macro_rules! begun {
    ($since:ident) => {
        #[cfg(any(test, feature = "test-support"))]
        let $since = crate::pass_work::started();
    };
}

/// With the `test-support` feature, counts one run of phase `$phase`, begun at `$since`
/// ([`begun!`]), and adds the time since then to its time, in this thread's
/// [`pass_work::PassWork`]; nothing without it.
macro_rules! ended {
    ($phase:expr, $since:ident) => {{
        #[cfg(any(test, feature = "test-support"))]
        crate::pass_work::timed($phase, $since);
    }};
}

/// With the `test-support` feature, adds `$n` to the count of `$what` in this thread's
/// [`pass_work::PassWork`]; nothing without it.
macro_rules! counted {
    ($what:expr, $n:expr) => {{
        #[cfg(any(test, feature = "test-support"))]
        crate::pass_work::count($what, $n);
    }};
}

pub mod curves;
pub mod engine;
pub use js_sched::map;
#[cfg(any(test, feature = "test-support"))]
pub mod pass_work;
pub mod place;
pub mod room;
pub mod sizes;
pub mod telemetry;
