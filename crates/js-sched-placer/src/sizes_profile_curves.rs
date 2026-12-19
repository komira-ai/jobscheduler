//! The series a class keeps beside its profiles ([`RunCurves`], one for each resource), as a
//! server stores and loads them (`sizes_stored`).

use std::collections::BTreeMap;
use std::collections::BTreeSet;

use js_sizing::{Key, StoredRunCurves, TailSpans};

use super::{ClassProfile, Profiles};

/// What a load made of the series a server kept ([`Profiles::settle_curves`]).
#[derive(Debug, Default, PartialEq, Eq)]
pub(in crate::sizes) struct Settled {
    /// The classes that had a series row (some of them are also in `converted`: a row that held
    /// fewer runs than the class's profiles keep, or runs they no longer keep).
    pub(in crate::sizes) kept: BTreeSet<Key>,
    /// The classes whose series were made from their profiles (they had no row, or the row held
    /// fewer than their profiles keep), which a write stores.
    pub(in crate::sizes) converted: BTreeSet<Key>,
    /// The rows of keys that are no class's.
    pub(in crate::sizes) orphans: BTreeSet<Key>,
}

impl ClassProfile {
    /// The series of what the class's runs recorded, as a server keeps them beside the class's
    /// [`js_sizing::StoredClass`] (a row of its own, `sizes_stored`).
    pub(in crate::sizes) fn stored_curves(&self) -> StoredRunCurves {
        StoredRunCurves {
            cpu: self.cpu_curves.clone(),
            memory: self.memory_curves.clone(),
        }
    }

    /// Gives the class the series a server kept for it as `stored` (none: it kept none), each
    /// completed from the class's profile ([`js_sizing::RunCurves::completed`]): a run the profile keeps that
    /// the series do not hold is converted from the profile's record of it, and a series of a run
    /// the profile no longer keeps is dropped. Answers whether the class's series are not as
    /// `stored` held them, so that a write stores them.
    pub(super) fn complete_curves(&mut self, stored: Option<StoredRunCurves>) -> bool {
        let had = stored.is_some();
        let stored = stored.unwrap_or_default();
        let cpu = stored.cpu.completed(&self.cpu, &TailSpans::default());
        let memory = stored.memory.completed(&self.memory, &self.memory_spans);
        let same = (cpu == stored.cpu) & (memory == stored.memory);
        self.cpu_curves = cpu;
        self.memory_curves = memory;
        !(had & same)
    }
}

impl Profiles {
    /// Gives every class its series, once every row is read: the series of its row in `rows`
    /// ([`ClassProfile::complete_curves`]), counting its bytes again. A class with no row has its
    /// series converted from its profiles.
    pub(in crate::sizes) fn settle_curves(
        &mut self,
        mut rows: BTreeMap<Key, StoredRunCurves>,
    ) -> Settled {
        let mut settled = Settled::default();
        let keys: Vec<Key> = self.keys().cloned().collect();
        for key in keys {
            let Some(mut class) = self.classes.take(&key) else {
                continue;
            };
            let stored = rows.remove(&key);
            let had = stored.is_some();
            if class.complete_curves(stored) {
                settled.converted.insert(key.clone());
            }
            if had {
                settled.kept.insert(key.clone());
            }
            self.classes.put(key, class);
        }
        settled.orphans = rows.into_keys().collect();
        settled
    }
}
