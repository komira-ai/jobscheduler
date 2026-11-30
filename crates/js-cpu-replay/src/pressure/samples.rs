//! The series of `pressure`: its header and its rows.

use super::PressureError;

/// The column of a row's time.
const TIME: &str = "time_utc";

/// The column of a row's host.
const HOST: &str = "host";

/// The columns of a row's numbers, in the order of [`Sample`]'s fields.
const NUMBERS: [&str; 6] = [
    "cpu_psi_some_avg10",
    "cpu_psi_some_avg60",
    "load1",
    "cores",
    "cpu_measured_millicores",
    "cpu_capacity_millicores",
];

/// One row of the series: a host at one sample, each reading `None` where its cell is empty
/// or its column is missing.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Sample {
    /// When it was taken, in milliseconds since the Unix epoch.
    pub(super) at_ms: u64,
    /// When it was taken, as the row wrote it.
    pub(super) time: String,
    /// The host.
    pub(super) host: String,
    /// `some avg10` of the host's CPU pressure, in percent.
    pub(super) avg10: Option<f64>,
    /// `some avg60` of the host's CPU pressure, in percent.
    pub(super) avg60: Option<f64>,
    /// The host's `load1`.
    pub(super) load1: Option<f64>,
    /// The host's cores.
    pub(super) cores: Option<f64>,
    /// The CPU the job service measured on the host, in millicores.
    pub(super) measured: Option<f64>,
    /// The CPU the job service books on the host, in millicores.
    pub(super) capacity: Option<f64>,
}

/// Reads the series `text`: its first line that is not blank is the header, every later one
/// that is not blank a row.
///
/// # Errors
/// A header without a `time_utc` or a `host` column, or the first cell that does not read: a
/// time that is not `YYYY-MM-DDTHH:MM:SS[.fraction]Z` from 1970 on, an empty host, or a number
/// that is not finite or is below 0.
pub(super) fn parse(text: &str) -> Result<Vec<Sample>, PressureError> {
    let mut lines = text
        .lines()
        .enumerate()
        .filter(|(_, line)| !line.trim().is_empty());
    let header: Vec<&str> = lines.next().map_or_else(Vec::new, |(_, line)| {
        line.split('\t').map(str::trim).collect()
    });
    let at = |name: &str| header.iter().position(|column| *column == name);
    let time = at(TIME).ok_or(PressureError::Header(TIME))?;
    let host = at(HOST).ok_or(PressureError::Header(HOST))?;
    let numbers = NUMBERS.map(at);
    lines
        .map(|(index, line)| row(index + 1, line, (time, host), &numbers))
        .collect()
}

/// The row `text` of line `line`, its time and host in the columns `columns` and its numbers
/// in `numbers`.
fn row(
    line: usize,
    text: &str,
    (time, host): (usize, usize),
    numbers: &[Option<usize>; 6],
) -> Result<Sample, PressureError> {
    let cells: Vec<&str> = text.split('\t').map(str::trim).collect();
    let cell = |at: usize| cells.get(at).copied().filter(|cell| !cell.is_empty());
    let failed = |column, value: Option<&str>| PressureError::Cell {
        line,
        column,
        value: value.unwrap_or_default().to_owned(),
    };
    let stamp = cell(time);
    let at_ms = stamp
        .and_then(epoch_ms)
        .ok_or_else(|| failed(TIME, stamp))?;
    let name = cell(host).ok_or_else(|| failed(HOST, None))?;
    let mut values = [None; 6];
    for ((value, column), at) in values.iter_mut().zip(NUMBERS).zip(numbers) {
        let Some(given) = at.and_then(cell) else {
            continue;
        };
        let read = given.parse::<f64>().ok();
        let read = read.filter(|number| number.is_finite() && *number >= 0.0);
        *value = Some(read.ok_or_else(|| failed(column, Some(given)))?);
    }
    let [avg10, avg60, load1, cores, measured, capacity] = values;
    Ok(Sample {
        at_ms,
        time: stamp.unwrap_or_default().to_owned(),
        host: name.to_owned(),
        avg10,
        avg60,
        load1,
        cores,
        measured,
        capacity,
    })
}

/// Whether `text` is one or more ASCII digits.
fn all_digits(text: &str) -> bool {
    !text.is_empty() && text.bytes().all(|byte| byte.is_ascii_digit())
}

/// Milliseconds since the Unix epoch of `text`: `YYYY-MM-DDTHH:MM:SS`, then optionally `.` and
/// the digits of a fraction of a second (those past the third are dropped), then `Z`; a date
/// from 1970 on.
pub(super) fn epoch_ms(text: &str) -> Option<u64> {
    let clock = text.get(..19).filter(|clock| clock.is_ascii())?;
    let fraction = text.get(19..)?.strip_suffix('Z')?;
    let millis = match fraction.strip_prefix('.') {
        None if fraction.is_empty() => "000".to_owned(),
        Some(shown) if all_digits(shown) => format!("{:0<3}", &shown[..shown.len().min(3)]),
        _ => return None,
    };
    let shape = clock.char_indices().all(|(at, glyph)| match at {
        4 | 7 => glyph == '-',
        10 => glyph == 'T',
        13 | 16 => glyph == ':',
        _ => glyph.is_ascii_digit(),
    });
    let field = |from: usize, to: usize| clock[from..to].parse::<u64>().unwrap_or(0);
    let (year, month, day) = (field(0, 4), field(5, 7), field(8, 10));
    let (hour, minute, second) = (field(11, 13), field(14, 16), field(17, 19));
    let valid = shape
        && year >= 1970
        && (1..=12).contains(&month)
        && (1..=days_in(year, month)).contains(&day)
        && hour < 24
        && minute < 60
        && second < 60;
    let days = valid.then(|| days_since_epoch(year, month, day))?;
    let seconds = ((days * 24 + hour) * 60 + minute) * 60 + second;
    Some(seconds * 1000 + millis.parse::<u64>().unwrap_or(0))
}

/// The days of `month` of `year`.
fn days_in(year: u64, month: u64) -> u64 {
    let leap = year.is_multiple_of(4) && (!year.is_multiple_of(100) || year.is_multiple_of(400));
    match month {
        2 => 28 + u64::from(leap),
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

/// The days from 1970-01-01 to `year`-`month`-`day`, a valid date from 1970 on (the civil
/// calendar's day count, years taken from March so the leap day ends one).
fn days_since_epoch(year: u64, month: u64, day: u64) -> u64 {
    let year = if month <= 2 { year - 1 } else { year };
    let era = year / 400;
    let of_era = year % 400;
    let shifted = (month + 9) % 12;
    let of_year = (153 * shifted + 2) / 5 + day - 1;
    let of_cycle = of_era * 365 + of_era / 4 - of_era / 100 + of_year;
    era * 146_097 + of_cycle - 719_468
}
