//! The flat figure of the mean charge (`docs/design/memory-host-charge.md`, section 3.4), which
//! step A records beside today's charge: the plain mean of a class's last 32 memory samples.

use js_sizing::{Day, Key};

use super::JobSizes;

impl JobSizes {
    /// The plain mean of the last 32 memory samples of `key`'s class on `day`, in bytes
    /// ([`js_sizing::Summaries::mean_memory`]): the first fresh level, the class's own, then its
    /// L2; `None` when neither holds a memory sample. It books nothing.
    pub(crate) fn mean_memory_of(&self, key: &Key, day: Day) -> Option<u64> {
        self.sizing().mean_memory(key, day)
    }
}
