//! The id of a job: the client's (1 to 100 bytes of letters, digits, `.`, `_` and `-`) or 128
//! bits the job store mints, written as 32 lowercase hex digits, which is itself a valid job
//! id. It lives here, below every crate that names a job, so the pure cores (the retry
//! decision among them) take the same id the store keys a job's rows by.

use std::fmt;

/// The longest job id, in bytes. It leaves room for a 64-hex-digit key, a separator and a
/// platform suffix of up to 35 bytes, and a container named `js-<16 hex digits>-<run id>`
/// (the run id is the job id) stays within the 128 bytes a container name may be here.
pub const MAX_JOB_ID_LEN: usize = 100;

/// The id of a job: 1 to 100 bytes of ASCII letters, digits, `.`, `_` and `-`. It is the
/// key of the job's row and of its allocation's row as it is, so it never needs escaping.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct JobId(String);

/// Why a text is not a job id. Its text never holds the offered text.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum JobIdFault {
    /// The text is empty.
    #[error("is empty")]
    Empty,
    /// Every byte is in the alphabet, and there are more than [`MAX_JOB_ID_LEN`] of them.
    #[error("is {len} bytes, more than {MAX_JOB_ID_LEN}")]
    TooLong {
        /// The length of the text, in bytes.
        len: usize,
    },
    /// The byte at this offset (counted from 0, in bytes) is outside the alphabet; it is the
    /// first such byte, and it is reported before the length is judged, so the id of a
    /// non-ASCII character is refused at the first byte of the character.
    #[error("has a byte other than a letter, a digit, '.', '_' or '-' at offset {at}")]
    Byte {
        /// The offset of the first byte outside the alphabet.
        at: usize,
    },
}

/// Text that is not a job id.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("job id {value:?} {fault}")]
pub struct JobIdError {
    /// The text refused.
    pub value: String,
    /// What is wrong with it, and where.
    pub fault: JobIdFault,
}

impl JobId {
    /// The job id `text`.
    ///
    /// # Errors
    /// [`JobIdError`] when `text` is empty, holds a byte outside the id alphabet (a non-ASCII
    /// character is such a byte; the first one is named by its offset, before the length is
    /// judged), or is longer than [`MAX_JOB_ID_LEN`] bytes.
    pub fn parse(text: &str) -> Result<JobId, JobIdError> {
        match fault_of(text) {
            None => Ok(JobId(text.to_owned())),
            Some(fault) => Err(JobIdError {
                value: text.to_owned(),
                fault,
            }),
        }
    }

    /// The id minted from `bits`: 32 lowercase hex digits.
    #[must_use]
    pub fn minted(bits: [u8; 16]) -> JobId {
        JobId(hex(bits))
    }

    /// The id as text.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for JobId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// What is wrong with `text` as a job id, if anything: the offset of its first byte outside
/// the alphabet, else that it is empty or too long.
fn fault_of(text: &str) -> Option<JobIdFault> {
    if let Some(at) = text.bytes().position(|byte| !is_id_byte(byte)) {
        return Some(JobIdFault::Byte { at });
    }
    match text.len() {
        0 => Some(JobIdFault::Empty),
        1..=MAX_JOB_ID_LEN => None,
        len => Some(JobIdFault::TooLong { len }),
    }
}

/// Whether `byte` is in the job id alphabet.
fn is_id_byte(byte: u8) -> bool {
    matches!(byte, b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' | b'.' | b'_' | b'-')
}

/// `bits` as 32 lowercase hex digits.
fn hex(bits: [u8; 16]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(32);
    for byte in bits {
        out.push(char::from(DIGITS[usize::from(byte >> 4)]));
        out.push(char::from(DIGITS[usize::from(byte & 0x0f)]));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    const ALLOWED: &[u8] = b"abcxyzABCXYZ0189._-";

    // Catches a length bound off by one at either end, and an alphabet that admits a
    // separator, a space or a byte of a multi-byte character.
    #[test]
    fn job_id_grammar_is_enforced() {
        let one = "a".to_owned();
        let longest: String = ALLOWED
            .iter()
            .cycle()
            .take(MAX_JOB_ID_LEN)
            .map(|b| char::from(*b))
            .collect();
        for good in [one.as_str(), longest.as_str(), "Job.1_a-Z"] {
            assert_eq!(
                JobId::parse(good).map(|id| id.to_string()),
                Ok(good.to_owned())
            );
        }
        let key_id = format!("{}-linux-x86_64", "0123456789abcdef".repeat(4));
        assert_eq!(
            JobId::parse(&key_id).map(|id| id.to_string()),
            Ok(key_id.clone())
        );
        assert_eq!(MAX_JOB_ID_LEN, 100);
        assert_eq!(longest.len(), 100);
    }

    // Catches an empty id let through, a length refusal that reports another length than
    // the text's, and an id one byte over the longest accepted.
    #[test]
    fn an_empty_or_over_long_id_is_refused_with_its_fault() {
        let over = "a".repeat(MAX_JOB_ID_LEN + 1);
        let far_over = "b".repeat(5000);
        for (bad, fault) in [
            ("", JobIdFault::Empty),
            (over.as_str(), JobIdFault::TooLong { len: 101 }),
            (far_over.as_str(), JobIdFault::TooLong { len: 5000 }),
        ] {
            assert_eq!(
                JobId::parse(bad),
                Err(JobIdError {
                    value: bad.to_owned(),
                    fault,
                }),
                "{} bytes must be refused",
                bad.len()
            );
        }
    }

    // Catches a bad byte reported at the wrong offset (the first bad byte is the one named,
    // counted in bytes), one that a length refusal hides, and an alphabet that admits a
    // separator, a space or a byte of a multi-byte character.
    #[test]
    fn a_bad_byte_is_refused_with_its_offset() {
        let long_with_bad = format!("{}/{}", "a".repeat(120), "c".repeat(10));
        for (bad, at) in [
            ("a/b", 1),
            ("a b", 1),
            ("/", 0),
            ("ab/c", 2),
            ("ab/c d", 2),
            ("caf\u{e9}", 3),
            ("\u{e9}", 0),
            (long_with_bad.as_str(), 120),
        ] {
            assert_eq!(
                JobId::parse(bad),
                Err(JobIdError {
                    value: bad.to_owned(),
                    fault: JobIdFault::Byte { at },
                }),
                "{bad:?} must be refused"
            );
        }
    }

    // Catches a fault text that repeats the offered text (the id is the caller's, and a
    // refusal never echoes it) or states the old bounds.
    #[test]
    fn the_fault_texts_never_hold_the_value() {
        assert_eq!(JobIdFault::Empty.to_string(), "is empty");
        assert_eq!(
            JobIdFault::TooLong { len: 101 }.to_string(),
            "is 101 bytes, more than 100"
        );
        assert_eq!(
            JobIdFault::Byte { at: 4 }.to_string(),
            "has a byte other than a letter, a digit, '.', '_' or '-' at offset 4"
        );
        let said = JobId::parse("a b").unwrap_err().to_string();
        assert_eq!(
            said,
            "job id \"a b\" has a byte other than a letter, a digit, '.', '_' or '-' at offset 1"
        );
    }

    // Catches minted text that is not 32 lowercase hex digits in byte order, or that is
    // not itself a job id.
    #[test]
    fn minted_ids_are_32_lowercase_hex_digits() {
        let bits = [
            0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54,
            0x32, 0x10,
        ];
        let id = JobId::minted(bits);
        assert_eq!(id.as_str(), "0123456789abcdeffedcba9876543210");
        assert_eq!(JobId::parse(id.as_str()), Ok(id));
    }
}
