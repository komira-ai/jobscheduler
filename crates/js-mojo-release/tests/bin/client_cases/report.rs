//! The report of a run: every case with both programs' outcome as it was, and the verdict, and
//! the list of what fails the run.

use std::fmt::Write as _;
use std::path::Path;

use crate::cases::{Case, Outcome, expectation_problems};
use js_mojo_release::compare::{Verdict, compare};

/// Judges the run and renders its report. Returns the report's text and the problems that fail
/// the run: a reference that is not as the cases expect, and every difference of the program
/// under test.
pub fn judge(cases: &[Case], reference: &[Outcome], tested: &[Outcome]) -> (String, Vec<String>) {
    let mut text = String::new();
    let mut problems = Vec::new();
    for ((case, reference), tested) in cases.iter().zip(reference).zip(tested) {
        problems.extend(expectation_problems(case, reference));
        let verdict = compare(reference, tested);
        if let Verdict::Differs(differences) = &verdict {
            problems.extend(differences.iter().map(|d| format!("{}: {d}", case.id)));
        }
        let _ = writeln!(text, "case {}", case.id);
        let _ = writeln!(text, "argv: {}", case.argv.join(" "));
        for (name, outcome) in [("reference", reference), ("under test", tested)] {
            let _ = writeln!(text, "{name}: exit {}", outcome.code);
            let _ = writeln!(text, "{name} stdout:\n{}", outcome.stdout);
            let _ = writeln!(text, "{name} stderr:\n{}", outcome.stderr);
        }
        let _ = writeln!(text, "verdict: {}\n", verdict.word());
    }
    (text, problems)
}

/// Writes `text` to `path`, making its directory.
pub fn write(path: &Path, text: &str) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("cannot make {}: {e}", parent.display()))?;
    }
    std::fs::write(path, text).map_err(|e| format!("cannot write {}: {e}", path.display()))
}
