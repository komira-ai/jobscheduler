//! A job whose class has no CPU curve, under `--placement-kind-curves shadow`: it books flat,
//! however shaped its kind is (`on`, the default, books the kind's curve: `sizes_kind_tests`).
//! On the rig of the curve room's tests.

use std::collections::BTreeMap;

use js_types::Resources;

use super::tests::{MIB, NOW_MS, bursts, mode, walk};
use crate::curves::CurveSettings;
use crate::engine::rig::{Tables, host};
use crate::sizes::curve_rig::queued_falling_back;
use crate::sizes::{Curves, KindCurves};

/// Asserts that a job that names its CPU books it flat (no curve, even of a class that passes its
/// checks), and that, under `--placement-kind-curves shadow`, a job whose own class is cold books
/// flat though the class it falls back to is shaped. Catches a curve applied to a named CPU and a
/// curve read from a fallback class under `shadow` (`on`, the default, books the kind's curve:
/// `sizes_kind_tests`).
#[test]
fn only_a_job_that_leaves_its_cpu_at_0_books_the_curve_of_its_own_class() {
    let tables = Tables::new();
    let shadow = CurveSettings {
        kinds: KindCurves::Shadow,
        ..CurveSettings::default()
    };
    let mut engine = bursts(mode(Curves::On), shadow, &["a"], &tables);
    let named = js_jobs::Needs::Shape(Resources::new(1_000, MIB, 0, None).unwrap());
    let named = tables.submit_with("named", named, 600);
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&named), (&["a"], NOW_MS));
    assert_eq!(
        placed,
        BTreeMap::from([(named.id, host("a"))]),
        "a named CPU books flat"
    );

    let falling = queued_falling_back(&tables, "falls-back", ("cold", "early"));
    let (placed, _) = walk(
        &mut engine,
        std::slice::from_ref(&falling),
        (&["a"], NOW_MS),
    );
    assert_eq!(
        placed.get(&falling.id),
        Some(&host("a")),
        "its own class is cold: flat"
    );
}
