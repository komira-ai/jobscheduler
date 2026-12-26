//! How the client cases (tests/bin/client_cases.rs) hold the output of the `js` under test
//! against the reference's, the Rust `js`'s: line by line, with the
//! times of a run left out and one documented allowance for the refusal codes.
//!
//! A line that parses as a JSON object or array has the value of every key ending in `Ms` (proto3
//! JSON's name of a `*_ms` time) replaced by `<ms>`, and is compared as a value, so the order of
//! its keys does not matter. Any other line `path: value` whose path ends in `_ms` becomes
//! `path: <ms>`; the rest compare as they are.
//!
//! The allowance (`src/js_client/README.md`, "Where it differs"): komira's gRPC client gives a
//! failure as text without the status's details, so the Mojo `js` cannot print the refusal code
//! the Rust `js` reads from them. On standard error, the Rust line `js: <kind>: <code>: <rest>`
//! (kind `refused` or `rejected`, code of `[a-z0-9-]+`) matches `js: <kind>: <rest>`, and the
//! Rust JSON line `{"error": kind, "message": "<code>: <rest>"}` matches the same with message
//! `<rest>`.

use serde_json::Value;

/// What a program did with a case.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outcome {
    /// The exit status, or -1 for a program a signal ended.
    pub code: i32,
    /// What it wrote on standard output.
    pub stdout: String,
    /// What it wrote on standard error.
    pub stderr: String,
}

/// What the comparison of one case found.
pub enum Verdict {
    /// Same exit status, same output.
    Same,
    /// The same, except that the program under test left out a refusal code the reference prints.
    SameButCode,
    /// The differences, each saying what differs and both values.
    Differs(Vec<String>),
}

impl Verdict {
    /// The word the report uses.
    pub fn word(&self) -> &'static str {
        match self {
            Verdict::Same => "same",
            Verdict::SameButCode => "same but the refusal code",
            Verdict::Differs(_) => "DIFFERS",
        }
    }
}

/// A line of output, normalised.
#[derive(PartialEq)]
enum Line {
    Json(Value),
    Text(String),
}

/// Replaces the value of every key that ends in `Ms`, at any depth, by the string `<ms>`.
fn blank_times(value: &mut Value) {
    match value {
        Value::Object(map) => {
            for (key, inner) in map.iter_mut() {
                if key.ends_with("Ms") {
                    *inner = Value::String("<ms>".to_owned());
                } else {
                    blank_times(inner);
                }
            }
        }
        Value::Array(items) => items.iter_mut().for_each(blank_times),
        _ => {}
    }
}

fn normal(line: &str) -> Line {
    if let Ok(mut value) = serde_json::from_str::<Value>(line.trim())
        && (value.is_object() || value.is_array())
    {
        blank_times(&mut value);
        return Line::Json(value);
    }
    match line.split_once(": ") {
        Some((path, _)) if path.ends_with("_ms") => Line::Text(format!("{path}: <ms>")),
        _ => Line::Text(line.to_owned()),
    }
}

/// The refusal code and the rest of `text`, which reads `<code>: <rest>` with a code of
/// `[a-z0-9-]+`.
fn split_code(text: &str) -> Option<(&str, &str)> {
    let (code, rest) = text.split_once(": ")?;
    let word = !code.is_empty()
        && code
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-');
    word.then_some((code, rest))
}

/// Whether the candidate's text line is the reference's `js: <kind>: <code>: <rest>` without the
/// code.
fn text_allowed(reference: &str, candidate: &str) -> bool {
    let Some(tail) = reference.strip_prefix("js: ") else {
        return false;
    };
    let Some((kind, after)) = tail.split_once(": ") else {
        return false;
    };
    let Some((_, rest)) = split_code(after) else {
        return false;
    };
    matches!(kind, "refused" | "rejected") && candidate == format!("js: {kind}: {rest}")
}

/// Whether the candidate's JSON line is the reference's error line with its message's code left
/// out.
fn json_allowed(reference: &Value, candidate: &Value) -> bool {
    let kind = reference.get("error").and_then(Value::as_str);
    let message = reference.get("message").and_then(Value::as_str);
    let (Some(kind), Some(message)) = (kind, message) else {
        return false;
    };
    let Some((_, rest)) = split_code(message) else {
        return false;
    };
    let mut without = reference.clone();
    without["message"] = Value::String(rest.to_owned());
    matches!(kind, "refused" | "rejected") && without == *candidate
}

/// Compares two streams. `Ok(true)` when the allowance was used, `Ok(false)` when they are the
/// same, and the first difference as an error.
fn same_stream(reference: &str, candidate: &str, allowance: bool) -> Result<bool, String> {
    let (want, got): (Vec<&str>, Vec<&str>) =
        (reference.lines().collect(), candidate.lines().collect());
    if want.len() != got.len() {
        return Err(format!("{} lines against {}", want.len(), got.len()));
    }
    let mut used = false;
    for (r, c) in want.iter().zip(&got) {
        let (nr, nc) = (normal(r), normal(c));
        if nr == nc {
            continue;
        }
        let allowed = allowance
            && match (&nr, &nc) {
                (Line::Json(a), Line::Json(b)) => json_allowed(a, b),
                (Line::Text(a), Line::Text(b)) => text_allowed(a, b),
                _ => false,
            };
        if !allowed {
            return Err(format!("the line {r:?} against {c:?}"));
        }
        used = true;
    }
    Ok(used)
}

/// The verdict on `candidate` held against `reference`.
pub fn compare(reference: &Outcome, candidate: &Outcome) -> Verdict {
    let mut problems = Vec::new();
    if reference.code != candidate.code {
        problems.push(format!(
            "exit status: reference {}, under test {}",
            reference.code, candidate.code
        ));
    }
    if let Err(why) = same_stream(&reference.stdout, &candidate.stdout, false) {
        problems.push(format!(
            "stdout ({why}): reference {:?}, under test {:?}",
            reference.stdout, candidate.stdout
        ));
    }
    let code_left_out = match same_stream(&reference.stderr, &candidate.stderr, true) {
        Ok(used) => used,
        Err(why) => {
            problems.push(format!(
                "stderr ({why}): reference {:?}, under test {:?}",
                reference.stderr, candidate.stderr
            ));
            false
        }
    };
    match (problems.is_empty(), code_left_out) {
        (false, _) => Verdict::Differs(problems),
        (true, true) => Verdict::SameButCode,
        (true, false) => Verdict::Same,
    }
}

#[cfg(test)]
#[path = "compare_tests.rs"]
mod tests;
