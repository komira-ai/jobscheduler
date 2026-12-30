//! The learned sizes a start loads, held to the budget of the placer that loads them: a start
//! whose budget holds fewer classes than the store keeps evicts the classes whose last run ended
//! earliest as it loads them, and its first write deletes their rows.

use std::collections::BTreeMap;

use js_jobs::SizesHead;
use js_sizing::{CPU_UNIT, HeldOut, MEMORY_UNIT, Profile, SeriesWindow, StoredClass};

use super::super::tests::pass;
use super::super::{Curves, ProfileBudget};
use super::tests::{HEAD, placer_in, put, row_key, row_names, secs, summary_row};
use super::{CLASS, row_name};
use crate::engine::rig::Tables;
use crate::place::SchedPlacer;

/// A class's row that learned no run, whose last run ended at `ended_ms`.
fn class_ended(ended_ms: u64) -> Vec<u8> {
    StoredClass {
        cpu: Profile::new(CPU_UNIT),
        series: SeriesWindow::default(),
        memory: Profile::new(MEMORY_UNIT),
        held_out: HeldOut::default(),
        last_ended_ms: ended_ms,
    }
    .encode()
}

/// The bytes the profiles of `placer` hold, its budget, and how many classes it evicted.
fn memory(placer: &SchedPlacer) -> (u64, Option<u64>, u64) {
    let memory = placer.telemetry().profiles.expect("kept");
    (memory.held_bytes, memory.budget_bytes, memory.evicted)
}

/// Asserts that a start loads the classes the store keeps into a placer with no budget whole, and
/// into one whose budget holds three of the four only the three whose last runs ended latest, the
/// earliest evicted and counted as it loads, with the budget reported; and that the first pass of
/// that start deletes the evicted class's row while the others stay. Catches loaded profiles that
/// replace the placer's with no budget (the start then holds whatever the store keeps), an
/// eviction of another class than the earliest, and an evicted class whose row stays in the store
/// for every later start to load again.
#[test]
fn a_start_holds_the_classes_it_loads_to_its_budget_and_deletes_the_rows_it_evicted() {
    let tables = Tables::new();
    let head = SizesHead {
        writer: secs(1),
        live: BTreeMap::new(),
    };
    put(&tables, HEAD, head.encode());
    let keys: Vec<_> = ["c1", "c2", "c3", "c4"]
        .iter()
        .map(|name| summary_row(name).0)
        .collect();
    for (at, key) in keys.iter().enumerate() {
        put(
            &tables,
            &row_key(&row_name(CLASS, key)),
            class_ended(at as u64 + 1),
        );
    }
    tables.set_ms(10_000);
    let whole = placer_in(Curves::On);
    assert_eq!(whole.load_sizes(&tables.jobs).unwrap().unwrap().classes, 4);
    let (four, budget, evicted) = memory(&whole);
    assert_eq!((budget, evicted), (None, 0));
    let one = four / 4;

    let held =
        placer_in(Curves::On).with_profile_budget(ProfileBudget::of_memory_limit(3 * one * 4, 90));
    assert_eq!(held.load_sizes(&tables.jobs).unwrap().unwrap().classes, 4);
    assert_eq!(memory(&held), (3 * one, Some(3 * one), 1));
    pass(&held, &tables);
    let classes: Vec<String> = row_names(&tables)
        .into_iter()
        .filter(|name| name.starts_with(CLASS))
        .collect();
    let kept: Vec<String> = keys[1..].iter().map(|key| row_name(CLASS, key)).collect();
    assert_eq!(classes, kept);
}
