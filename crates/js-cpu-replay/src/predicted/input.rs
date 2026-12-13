//! The records of `predicted`: their lines, their predictions and their series.

use std::collections::BTreeSet;

use js_types::{
    CpuBasis, CpuPrediction, CurveChecks, CurveMode, HostProjection, MemoryBasis, MemoryPrediction,
    Prediction, Slots,
};
use serde_json::Value;

use super::PredictedError;

/// The most points a series may have.
const MAX_POINTS: usize = 128;

/// A value that holds no field, for a missing object.
static NOTHING: Value = Value::Null;

/// One attempt of a job.
#[derive(Debug, Clone)]
pub struct Run {
    /// The job's id.
    pub job: String,
    /// The attempt, 1 when the record leaves it out.
    pub attempt: u64,
    /// The host it ran on.
    pub host: String,
    /// The job's class name.
    pub class: String,
    /// When the attempt started, in milliseconds since the epoch.
    pub started_ms: Option<u64>,
    /// What was predicted at its placement, when the record holds a readable one.
    pub prediction: Option<Prediction>,
    /// Its CPU in millicores for each second of its run, when it has a usable series.
    pub cpu: Option<Vec<u64>>,
    /// Its memory in MiB for each second of its run, when it has a usable series.
    pub memory: Option<Vec<u64>>,
    /// How the attempt ended (`endState`), empty when the record leaves it out.
    pub end_state: String,
    /// How the attempt ended as its result says (`endedReason`), empty when the record leaves it
    /// out.
    pub ended_reason: String,
    /// Whether its memory series says it is partial.
    pub memory_partial: bool,
}

/// The records of a file.
#[derive(Debug, Clone, Default)]
pub struct Input {
    /// The records read, repeated ones included.
    pub records: usize,
    /// The records that repeated the job and attempt of an earlier one.
    pub duplicates: usize,
    /// The records whose prediction does not read.
    pub unreadable: usize,
    /// The first record of each job and attempt, in file order.
    pub runs: Vec<Run>,
}

/// The number of a JSON number or of a string of one, as proto3 JSON writes a 64-bit number.
fn as_number(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| value.as_str().and_then(|text| text.parse().ok()))
}

/// The number at `key` of `value`.
pub(crate) fn number(value: &Value, key: &str) -> Option<u64> {
    value.get(key).and_then(as_number)
}

/// The text at `key` of `value`, empty when it is missing.
pub(crate) fn text<'a>(value: &'a Value, key: &str) -> &'a str {
    value.get(key).and_then(Value::as_str).unwrap_or_default()
}

/// The per-second values of the series at `key` of `value`, each point scaled by `num / den`,
/// when the series is usable: not partial, a granularity that is a power of two, at most 128
/// points and at least one second.
pub(crate) fn series(value: &Value, key: &str, (num, den): (u64, u64)) -> Option<Vec<u64>> {
    let series = value.get(key)?;
    let points: Vec<u64> =
        series
            .get("points")
            .and_then(Value::as_array)
            .map_or_else(Vec::new, |points| {
                points
                    .iter()
                    .map(|point| as_number(point).unwrap_or(0))
                    .collect()
            });
    let granularity = number(series, "granularitySecs").unwrap_or(0);
    let partial = series
        .get("partial")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let well_formed = !partial && granularity.is_power_of_two() && points.len() <= MAX_POINTS;
    let seconds = if well_formed {
        number(series, "runUsec").unwrap_or(0).div_ceil(1_000_000)
    } else {
        0
    };
    let used: Vec<u64> = (0..seconds)
        .map_while(|second| points.get(usize::try_from(second / granularity).unwrap_or(usize::MAX)))
        .map(|point| point.saturating_mul(num) / den)
        .collect();
    (!used.is_empty()).then_some(used)
}

/// The slots at `key` of `value`: exactly 65 numbers.
fn slots(value: &Value, key: &str) -> Option<Slots> {
    Slots::new(
        value
            .get(key)
            .and_then(Value::as_array)
            .map_or_else(Vec::new, |values| {
                values
                    .iter()
                    .map(|slot| as_number(slot).unwrap_or(0))
                    .collect()
            }),
    )
}

/// The checks a curve's class failed, as the names in `failedChecks` give.
fn checks(value: &Value) -> CurveChecks {
    let failed: Vec<&str> = value
        .get("failedChecks")
        .and_then(Value::as_array)
        .map_or_else(Vec::new, |names| {
            names.iter().filter_map(Value::as_str).collect()
        });
    CurveChecks {
        scored: !failed.contains(&"scored"),
        shaped: !failed.contains(&"shaped"),
        calibrated: !failed.contains(&"calibrated"),
        usable: !failed.contains(&"usable"),
    }
}

/// The host projection at `value`: `Some(None)` when it is missing, `None` when it does not
/// read.
fn projection(value: Option<&Value>) -> Option<Option<HostProjection>> {
    let Some(value) = value else {
        return Some(None);
    };
    Some(Some(HostProjection {
        charged: slots(value, "charged")?,
        residual: number(value, "residual").unwrap_or(0),
        limit: number(value, "limit").unwrap_or(0),
    }))
}

/// The prediction at `value`, when every part of it reads: a known basis, curves and charges of
/// 65 slots.
pub(crate) fn prediction(value: &Value) -> Option<Prediction> {
    let cpu = value.get("cpu").unwrap_or(&NOTHING);
    let memory = value.get("memory").unwrap_or(&NOTHING);
    let cpu_basis = match text(cpu, "basis") {
        "PREDICTION_BASIS_CURVE" => CpuBasis::Curve(slots(cpu, "curveMillis")?),
        "PREDICTION_BASIS_NAMED" => CpuBasis::Named,
        "PREDICTION_BASIS_NO_PROFILE" => CpuBasis::NoProfile,
        "PREDICTION_BASIS_GATED" => CpuBasis::Gated(checks(cpu)),
        _ => return None,
    };
    let memory_basis = match text(memory, "basis") {
        "PREDICTION_BASIS_CURVE" => MemoryBasis::Curve(slots(memory, "curveMib")?),
        "PREDICTION_BASIS_NAMED" => MemoryBasis::Named,
        "PREDICTION_BASIS_NO_PROFILE" => MemoryBasis::NoProfile,
        "PREDICTION_BASIS_UNSCORED" => MemoryBasis::Unscored,
        "PREDICTION_BASIS_HELD_OUT" => MemoryBasis::HeldOut,
        _ => return None,
    };
    let mode = if text(value, "mode") == "PREDICTION_MODE_ON" {
        CurveMode::On
    } else {
        CurveMode::Shadow
    };
    Some(Prediction {
        at_ms: number(value, "atMs").unwrap_or(0),
        mode,
        cpu: CpuPrediction {
            flat_millis: number(cpu, "flatMillis").unwrap_or(0),
            basis: cpu_basis,
            booked_by_curve: cpu
                .get("judgedByCurve")
                .and_then(Value::as_bool)
                .unwrap_or(false),
            kind_curve: slots(cpu, "kindCurveMillis"),
        },
        memory: MemoryPrediction {
            flat_mib: number(memory, "flatMib").unwrap_or(0),
            basis: memory_basis,
        },
        host_cpu: projection(value.get("hostCpu"))?,
        host_memory: projection(value.get("hostMemory"))?,
    })
}

impl Input {
    /// Adds the record `value`, unless its job and attempt were seen.
    fn add(&mut self, seen: &mut BTreeSet<(String, u64)>, value: &Value) {
        self.records += 1;
        let job = text(value, "jobId").to_owned();
        let attempt = number(value, "attempt").unwrap_or(1);
        if !seen.insert((job.clone(), attempt)) {
            self.duplicates += 1;
            return;
        }
        let given = value.get("prediction");
        let read = given.and_then(prediction);
        self.unreadable += usize::from(given.is_some() && read.is_none());
        self.runs.push(Run {
            job,
            attempt,
            host: text(value, "hostId").to_owned(),
            class: text(value, "className").to_owned(),
            started_ms: number(value, "startedAtMs"),
            prediction: read,
            cpu: series(value, "cpuSeries", (1000, 16)),
            memory: series(value, "memorySeries", (1, 1)),
            end_state: text(value, "endState").to_owned(),
            ended_reason: text(value, "endedReason").to_owned(),
            memory_partial: value
                .get("memorySeries")
                .and_then(|memory| memory.get("partial"))
                .and_then(Value::as_bool)
                == Some(true),
        });
    }
}

/// Reads the records of `text`: each line is one `GetUsage` page (`{"records": [...]}`) or one
/// usage record; blank lines are skipped. A job and attempt seen twice counts once, the first.
///
/// # Errors
/// A line that is not a JSON object, with its number.
pub fn parse(text: &str) -> Result<Input, PredictedError> {
    let mut input = Input::default();
    let mut seen = BTreeSet::new();
    for (index, line) in text.lines().enumerate() {
        if line.trim().is_empty() {
            continue;
        }
        let value = serde_json::from_str::<Value>(line)
            .ok()
            .filter(Value::is_object)
            .ok_or(PredictedError::Line { line: index + 1 })?;
        let page = value.get("records").and_then(Value::as_array);
        let records = page.map_or_else(|| std::slice::from_ref(&value), |page| page.as_slice());
        for record in records {
            input.add(&mut seen, record);
        }
    }
    Ok(input)
}
