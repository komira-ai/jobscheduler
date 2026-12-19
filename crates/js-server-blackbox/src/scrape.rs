//! What the driver reads of the server's `/metrics` (Prometheus text): one sample's value, and
//! the per-host family of the largest total of each curve host's CPU sum.

use std::collections::BTreeMap;

/// The family of the largest total of each curve host's CPU sum.
pub const BOOKED_PEAK: &str = "js_host_cpu_booked_peak_millicores";

/// The family of the classes with a profile, by how they are booked.
pub const CURVE_CLASSES: &str = "js_curve_classes";

/// The family of the jobs that have not ended, by state.
pub const JOBS: &str = "js_jobs";

/// One sample: its labels and its value.
#[derive(Debug, Clone, PartialEq)]
pub struct Sample {
    /// Its labels, by name.
    pub labels: BTreeMap<String, String>,
    /// Its value.
    pub value: f64,
}

/// The samples of the family `name` in `text`, in order. A line that is not a sample of it
/// (another family, a comment, a line that does not read) is passed over.
#[must_use]
pub fn samples(text: &str, name: &str) -> Vec<Sample> {
    text.lines()
        .filter_map(|line| sample_of(line, name))
        .collect()
}

/// The value of the sample of `name` whose labels include every pair of `labels`.
#[must_use]
pub fn value(text: &str, name: &str, labels: &[(&str, &str)]) -> Option<f64> {
    samples(text, name)
        .into_iter()
        .find(|sample| {
            labels
                .iter()
                .all(|(k, v)| sample.labels.get(*k).map(String::as_str) == Some(*v))
        })
        .map(|sample| sample.value)
}

/// Whether `text` declares the family `name` (its `# TYPE` line).
#[must_use]
pub fn declares(text: &str, name: &str) -> bool {
    text.lines().any(|line| {
        line.strip_prefix("# TYPE ")
            .and_then(|rest| rest.split_whitespace().next())
            == Some(name)
    })
}

/// The server's own CPU curve bookings held to `limit`: every curve host's largest CPU sum total
/// ([`BOOKED_PEAK`]) is at most `limit` thousandths of a core. The server holds the sum to the
/// host's cores; the bound the test passes is its cores times the slack, which stays looser
/// because a reading's lag can carry the sum briefly over the cores until the correction lands.
///
/// # Errors
///
/// One line naming the first host booked past it, or saying the server books no CPU curve (it
/// does not write the family).
pub fn booked_peaks_within(text: &str, limit: u64) -> Result<(), String> {
    if !declares(text, BOOKED_PEAK) {
        return Err(format!(
            "the server writes no {BOOKED_PEAK}: it books no CPU curve under --placement-curves on"
        ));
    }
    let over = samples(text, BOOKED_PEAK)
        .into_iter()
        .find(|sample| sample.value > limit as f64);
    match over {
        Some(sample) => Err(format!(
            "the server's CPU sum of {} reached {} millicores, above its cores times the slack ({limit})",
            sample.labels.get("host").map_or("a host", String::as_str),
            sample.value
        )),
        None => Ok(()),
    }
}

/// The sample `line` holds, if it is one of `name`'s.
fn sample_of(line: &str, name: &str) -> Option<Sample> {
    let rest = line.strip_prefix(name)?;
    let (labels, value) = match rest.strip_prefix('{') {
        Some(inner) => {
            let (labels, value) = inner.split_once('}')?;
            (labels_of(labels)?, value)
        }
        None if rest.starts_with(' ') => (BTreeMap::new(), rest),
        None => return None,
    };
    let value = value.split_whitespace().next()?.parse().ok()?;
    Some(Sample { labels, value })
}

/// The labels `text` lists (`a="x",b="y"`): none with a value that is not quoted.
fn labels_of(text: &str) -> Option<BTreeMap<String, String>> {
    text.split(',')
        .filter(|pair| !pair.is_empty())
        .map(|pair| {
            let (key, quoted) = pair.split_once('=')?;
            let value = quoted.strip_prefix('"')?.strip_suffix('"')?;
            Some((key.trim().to_owned(), value.to_owned()))
        })
        .collect()
}
