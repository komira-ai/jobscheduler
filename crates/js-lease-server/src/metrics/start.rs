//! How long each job took to start: `js_job_start_seconds`, by the operating system its host
//! reported (`os`), from the commit of its placement to the commit of the heartbeat that first
//! listed it running ([`crate::per_job`]). Both instants are the store's stamps of those
//! commits (the job's `placed_at` and `started_at`), read on the server's clock alone, so no
//! skew between the server's clock and a host's is in the figure. A job that ran and ended
//! between two heartbeats is never listed running and is not observed.

use std::time::Duration;

use js_types::Os;

use super::render::family;
use super::requests::series;
use super::{Bound, Histogram, Recorder};

/// The name of the family.
const NAME: &str = "js_job_start_seconds";

/// The help text of the family: its definition.
const HELP: &str = "How long each job took to start, by the operating system its host reported (linux, macos, or unknown for a host that reported neither): from the commit of its placement to the commit of the heartbeat that first listed it running, both on the server's clock. A job that ran and ended between two heartbeats is not counted.";

/// The label values of `os`, in the order they are written.
pub(super) const START_OS: [&str; 3] = ["linux", "macos", "unknown"];

/// The buckets of a start: from 50 milliseconds to a minute.
pub(super) const JOB_START: &[Bound] = &[
    Bound {
        upto: Duration::from_millis(50),
        le: "0.05",
    },
    Bound {
        upto: Duration::from_millis(100),
        le: "0.1",
    },
    Bound {
        upto: Duration::from_millis(250),
        le: "0.25",
    },
    Bound {
        upto: Duration::from_millis(500),
        le: "0.5",
    },
    Bound {
        upto: Duration::from_secs(1),
        le: "1",
    },
    Bound {
        upto: Duration::from_millis(2_500),
        le: "2.5",
    },
    Bound {
        upto: Duration::from_secs(5),
        le: "5",
    },
    Bound {
        upto: Duration::from_secs(10),
        le: "10",
    },
    Bound {
        upto: Duration::from_secs(30),
        le: "30",
    },
    Bound {
        upto: Duration::from_secs(60),
        le: "60",
    },
];

/// One histogram for each value of [`START_OS`].
pub(super) fn histograms() -> [Histogram; START_OS.len()] {
    std::array::from_fn(|_| Histogram::new(JOB_START))
}

/// The slot of [`START_OS`] a start on a host that reported `os` is counted in.
pub(super) fn os_slot(os: Option<Os>) -> usize {
    match os {
        Some(Os::Linux) => 0,
        Some(Os::Macos) => 1,
        None => 2,
    }
}

/// Writes the family, every `os` always, with what `recorder` counted.
pub(super) fn write(out: &mut String, recorder: &Recorder) {
    family(out, NAME, "histogram", HELP);
    for (os, histogram) in START_OS.iter().zip(&recorder.job_start) {
        series(out, NAME, ("os", os), histogram);
    }
}
